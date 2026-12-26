"""Predict where to search for a tracked object after a gap.

Use normalized image coordinates and a consistent frame rate for training
and inference. The learned framing bias can fail when a camera pans away.
Compare with the last observation on noisy inputs before using a forecast.
"""

import numpy as np


_HORIZONS = (6, 15, 30)
_SAMPLES_PER_CLIP = 128
_MAX_ROWS = 65536


def _features(history):
    v = np.diff(history, axis=1)[:, ::-1]
    # Express rates over unequal intervals in the same units.
    rates = np.stack([v[:, a:b].mean(1)
                      for a, b in ((0, 1), (1, 3), (3, 6), (6, 10), (10, 15))], -1)
    speed = np.abs(v).mean(axis=1)
    activity = (speed + speed.mean(axis=1, keepdims=True)) * 0.5
    # Fit both sides together. Limit extrapolation beyond the outer quarter.
    offset = np.clip(0.5 - history[:, -1], -0.25, 0.25)
    outer = offset - np.clip(offset, -0.10, 0.10)
    moving = np.minimum(activity / 0.001, 1.0)
    regional = np.stack([offset, outer], -1) * (moving * 0.04)[..., None]
    rates = np.concatenate((rates, regional), axis=2)
    z = np.clip(rates / 0.004, -8.0, 8.0)
    # Interpolate between speed bands. A separate term adjusts for jitter.
    t = np.clip(np.log2(np.maximum(activity, 0.0015) / 0.003), -1.0, 1.0)
    roughness = np.abs(np.diff(v, axis=1)).mean(axis=1) / (speed + 1e-5)
    jitter = np.clip((roughness - 0.8) * 2, -1.0, 1.0)
    return np.concatenate((z, z * np.minimum(t, 0)[..., None],
                           z * np.maximum(t, 0)[..., None], z * jitter[..., None]), axis=2)


def _coordinates(values):
    # NumPy discards masks on conversion, even for arrays nested in lists.
    def validate(item):
        if isinstance(item, (list, tuple)):
            for child in item:
                validate(child)
        elif np.ma.isMaskedArray(item) or (
            isinstance(item, np.ndarray) and item.dtype.hasobject
        ):
            raise ValueError("Use unmasked numbers and NaN for missing training points")
        elif not isinstance(item, (np.ndarray, int, float, np.integer, np.floating)):
            raise ValueError("Expected numeric arrays or sequences")

    validate(values)
    return np.asarray(values, dtype=np.float64)


def _eligible_ends(clip, h):
    c = _coordinates(clip)
    if c.ndim != 2 or c.shape[1] != 2:
        raise ValueError("Expected (frames, 2) training clips")
    if np.any((c < 0) | (c > 1)):
        raise ValueError("Expected coordinates in [0, 1] or NaN")
    if len(c) < 16 + h:
        return None
    finite = np.isfinite(c).all(axis=1)
    count = np.cumsum(np.r_[0, finite])
    # Missing points in the unobserved gap do not invalidate a label.
    complete = (count[16:] - count[:-16]) == 16
    ends = np.flatnonzero(complete[:-h] & finite[15 + h:]) + 15
    return ends if ends.size else None


def _sample(clip, h, limit):
    ends = _eligible_ends(clip, h)
    if ends is None:
        return None
    c = np.asarray(clip, dtype=np.float64)
    if ends.size > limit:
        ends = ends[np.linspace(0, ends.size - 1, limit, dtype=int)]
    return c[ends[:, None] + np.arange(-15, 1)], c[ends + h] - c[ends]


def _learn(x, target, weights):
    coef = np.zeros((2, x.shape[-1]))
    reg = np.eye(x.shape[-1]) * (0.02 * weights.sum())
    w = weights
    for i in range(3):
        for axis in range(2):
            a = x[:, axis]
            atw = (a * w[:, None]).T
            coef[axis] = np.linalg.solve(atw @ a + reg, atw @ target[:, axis])
        if i < 2:
            # Reweight joint residuals to approximate mean Euclidean loss.
            residual = target - np.sum(x * coef, axis=2)
            robust = 1.0 / np.sqrt(1e-6 + np.sum(residual ** 2, axis=1))
            w = weights * (robust / np.average(robust, weights=weights))
    return coef


class MotionPredictor:
    """Forecast image coordinates only. A prediction cannot establish object identity."""

    def __init__(self, coefficients):
        self.coefficients = coefficients

    def predict(self, history, horizon):
        """Return unclipped positions for a gap of 6, 15 or 30 frames.

        Input shape is (batch, 16, 2), oldest first. Allow a margin of one
        frame width or height for offscreen tracking noise. Output shape
        is (batch, 2). This function never changes the supplied histories.
        """
        if not isinstance(horizon, (int, np.integer)) or horizon not in _HORIZONS:
            raise ValueError("Expected 6, 15 or 30 frames")
        x = _coordinates(history)
        if x.ndim != 3 or x.shape[1:] != (16, 2):
            raise ValueError("Expected (N, 16, 2) history")
        if not np.isfinite(x).all() or np.any((x < -1) | (x > 2)):
            raise ValueError("Expected finite normalized coordinates within [-1, 2]")
        coef = self.coefficients[horizon]
        out = x[:, -1].copy()
        if coef is not None:
            for i in range(0, len(x), 2048):
                section = slice(i, i + 2048)
                z = _features(x[section])
                out[section] += np.sum(z * coef, axis=2)
        return out


def fit(clips):
    """Fit from a sequence of (frames, 2) arrays with NaN for missing observations.

    At most 65,536 clips are accepted. Each eligible clip starts with equal weight.
    Large errors receive less weight in later iterations. Without examples for a
    horizon, predict the last location.
    """
    if not 1 <= len(clips) <= _MAX_ROWS:
        raise ValueError("Expected between 1 and 65536 clips")
    models = {}
    for h in _HORIZONS:
        # Spend the sample budget on clips with a usable history and target.
        eligible = [c for c in clips if _eligible_ends(c, h) is not None]
        limit = min(_SAMPLES_PER_CLIP, _MAX_ROWS // max(1, len(eligible)))
        features, targets, weights = [], [], []
        for clip in eligible:
            pair = _sample(clip, h, limit)
            if pair is None:
                continue
            history, delta = pair
            features.append(_features(history))
            targets.append(delta)
            weights.append(np.full(len(delta), 1.0 / len(delta)))
        if not features:
            models[h] = None
            continue
        x = np.concatenate(features)
        features.clear()
        models[h] = _learn(x, np.concatenate(targets), np.concatenate(weights))
        del x
    return MotionPredictor(models)
