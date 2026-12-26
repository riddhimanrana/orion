"""Run with python -m unittest discover -s tests -p test_motion.py from research/."""

import unittest

import numpy as np

from orion.evaluation.motion import _sample, fit


def track(length, speed):
    return np.array([0.3, 0.4]) + np.arange(length)[:, None] * np.array([speed, -speed])


class MotionTests(unittest.TestCase):
    def setUp(self):
        self.model = fit([track(80, v) for v in (0.002, -0.001, 0.001)])
        self.history = track(16, 0.002)[None]

    def test_gap_is_relative_to_the_last_observation(self):
        for gap in (6, 15, 30):
            actual = self.model.predict(self.history, gap)
            expected = track(16 + gap, 0.002)[-1:]
            history, delta = _sample(track(16 + gap, 0.002), gap, 128)
            np.testing.assert_array_equal(history, self.history)
            np.testing.assert_allclose(delta, expected - self.history[:, -1])
            baseline_error = np.linalg.norm(expected - self.history[:, -1])
            self.assertLess(np.linalg.norm(actual - expected), baseline_error * 0.1)

    def test_no_motion(self):
        stationary = np.full((2, 16, 2), 0.2)
        np.testing.assert_array_equal(self.model.predict(stationary, 30), stationary[:, -1])

    def test_skips_missing_history_and_label_but_not_hidden_interval(self):
        full = track(22, 0.002)
        expected = fit([full]).predict(self.history, 6)
        self.assertGreater(expected[0, 0], full[15, 0])
        for index in (0, 15, 16, 20, 21):
            clip = full.copy()
            clip[index] = np.nan
            result = fit([clip]).predict(self.history, 6)
            target = expected if 16 <= index <= 20 else self.history[:, -1]
            np.testing.assert_array_equal(result, target)

    def test_no_cross_clip_windows_or_fabricated_long_gap(self):
        for clips, gap in (([self.history[0]] * 4, 6), ([track(22, 0.002)], 15)):
            np.testing.assert_array_equal(fit(clips).predict(self.history, gap), self.history[:, -1])

    def test_batch_boundaries_and_immutable_input(self):
        x = np.repeat(self.history, 2051, axis=0)
        x[::2] = 0.5
        x.flags.writeable = False
        actual = self.model.predict(x, np.int64(6))
        for row in (0, 1, 2047, 2048, 2050):
            np.testing.assert_allclose(actual[row:row + 1], self.model.predict(x[row:row + 1], 6))
        self.assertFalse(np.shares_memory(actual, x))

    def test_masked_values_cannot_become_observations(self):
        missing = np.ma.array(self.history.copy(), mask=False)
        missing[0, -1] = np.ma.masked
        with self.assertRaises(ValueError):
            self.model.predict(missing, 6)
        with self.assertRaises(ValueError):
            fit([missing[0]])

        with self.assertRaises(ValueError):
            self.model.predict([missing[0]], 6)
        points = list(track(80, 0.002))
        points[12] = np.ma.array(points[12], mask=[False, True])
        with self.assertRaises(ValueError):
            fit([points])

    def test_unseen_velocity(self):
        for speed in (0.0015, -0.0008):
            path = track(46, speed)
            for gap in (6, 15, 30):
                pred = self.model.predict([path[:16].tolist()], gap)[0]
                target = path[15 + gap]
                self.assertLess(np.linalg.norm(pred - target),
                                0.1 * np.linalg.norm(path[15] - target))

    def test_unusable_clips_do_not_reduce_the_sampling_budget(self):
        clip = np.random.default_rng(114).uniform(0.25, 0.75, (240, 2))
        model = fit([clip])
        empty = np.full((60, 2), np.nan)
        padded = fit([clip] + [empty] * 1024)
        for h in (6, 15, 30):
            np.testing.assert_array_equal(model.predict(self.history, h),
                                          padded.predict(self.history, h))

    def test_invalid_inputs(self):
        for item in ([], [np.zeros((1, 3))], [np.full((20, 2), np.inf)], [track(100, 1)]):
            with self.assertRaises(ValueError):
                fit(item)
        for bad in (np.nan, np.inf, 3.0):
            with self.assertRaises(ValueError):
                self.model.predict(np.full((1, 16, 2), bad), 6)
        for gap in (0, 6.0, 31):
            with self.assertRaises(ValueError):
                self.model.predict(self.history, gap)
        with self.assertRaises(ValueError):
            self.model.predict(self.history[0], 6)
