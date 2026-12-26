"""Compact local observation memory for Orion's split and full frame paths."""
from __future__ import annotations

import hashlib
import json
import math
import sqlite3
from collections import Counter
from pathlib import Path

if __package__ == "server.services":
    from ..models import DetectionFrame
    from research.orion.recall import answer_location, get_spatial_label
else:  # Uvicorn --app-dir server
    from models import DetectionFrame
    from orion.recall import answer_location, get_spatial_label


class LastVisibleMemory:
    """Retain one last visible observation per stream-local entity, without images."""

    def __init__(self, path: Path | None = None, capacity: int = 1024):
        self.capacity = capacity
        self.previous = {}  # At most one frame per active stream and scope.
        self.durable = path is not None
        if path is not None:
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if not path.exists():
                path.touch(mode=0o600, exist_ok=False)
        self.db = sqlite3.connect(path or ":memory:", timeout=1)
        self.db.execute("PRAGMA secure_delete=ON")
        self.db.execute("""
            CREATE TABLE IF NOT EXISTS orion_last_visible_v1 (
                scope TEXT NOT NULL, entity TEXT NOT NULL, seen REAL NOT NULL,
                evidence TEXT NOT NULL, PRIMARY KEY (scope, entity)
            )
        """)

    def _scope(self, device_id: str | None, stream: str) -> str:
        if self.durable and not device_id:
            raise ValueError("A stable device_id is required for saved memory")
        # A namespace for routing only. This is not client authentication.
        # An anonymous stream must never overlap with a caller-supplied device ID.
        key = device_id.encode() if device_id else b"\xff" + stream.encode()
        return hashlib.sha256(key).hexdigest()

    def observe(self, frame: DetectionFrame, stream: str) -> None:
        scope = self._scope(frame.device_id, stream)
        key = (stream, scope)
        last_time, last_frame, previous = self.previous.get(key, (-1, None, []))
        if (frame.timestamp, frame.frame_id) == (last_time, last_frame):
            return
        if frame.detections and self.db.execute("""
            SELECT 1 FROM orion_last_visible_v1 WHERE scope=? AND seen=?
            AND json_extract(evidence, '$.frame_id')=? LIMIT 1
        """, (scope, frame.timestamp, frame.frame_id)).fetchone():
            # A reconnect can retry an already committed packet with a new stream ID.
            # Preserve the original entity instead of inventing a second sighting.
            return
        records = []
        new_tracks = []
        centers = [((d.bbox[0] + d.bbox[2]) / 2, (d.bbox[1] + d.bbox[3]) / 2)
                   for d in frame.detections]
        # Without a detector track, use only unambiguous one-to-one matches in
        # consecutive, nearby frames. Never carry that guess over a gap or restart.
        candidates = [[] for _ in frame.detections]
        if 0 < frame.timestamp - last_time <= 2:
            for i, det in enumerate(frame.detections):
                if det.track_id is None:
                    candidates[i] = [entity for label, center, entity in previous
                                     if label == det.label and math.dist(centers[i], center) < 0.15]
        counts = Counter(entity for group in candidates for entity in group)
        for i, det in enumerate(frame.detections):
            tag = f"track:{det.track_id}" if det.track_id is not None else f"frame:{frame.frame_id}:{i}"
            entity = hashlib.sha256(f"{scope}:{stream}:{det.label}:{tag}".encode()).hexdigest()[:24]
            source = "track_id"
            if det.track_id is None:
                source = "observation"
                if len(candidates[i]) == 1 and counts[candidates[i][0]] == 1:
                    entity = candidates[i][0]
                    source = "proximity"
                new_tracks.append((det.label, centers[i], entity))
            near = sorted({other.label for j, other in enumerate(frame.detections)
                           if i != j and math.dist(centers[i], centers[j]) < 0.25})
            evidence = {
                "entity_id": entity, "label": det.label, "track_id": det.track_id,
                "identity_source": source,
                "timestamp": frame.timestamp, "timebase": "unix", "frame_id": frame.frame_id,
                "bbox": det.bbox, "location": get_spatial_label(det.bbox),
                "confidence": det.confidence, "near": near[:4],
            }
            records.append((scope, entity, frame.timestamp, json.dumps(evidence, separators=(",", ":"))))
        if records:
            with self.db:
                self.db.executemany("""
                    INSERT INTO orion_last_visible_v1 VALUES (?, ?, ?, ?)
                    ON CONFLICT(scope, entity) DO UPDATE SET seen=excluded.seen, evidence=excluded.evidence
                    WHERE excluded.seen > orion_last_visible_v1.seen
                """, records)
                self.db.execute("""
                    DELETE FROM orion_last_visible_v1 WHERE rowid IN (
                        SELECT rowid FROM orion_last_visible_v1
                        ORDER BY seen DESC, rowid DESC LIMIT -1 OFFSET ?
                    )
                """, (self.capacity,))

        if frame.timestamp > last_time:
            if key not in self.previous and len(self.previous) >= 32:
                self.previous.pop(next(iter(self.previous)))
            self.previous[key] = (frame.timestamp, frame.frame_id, new_tracks)

    def end_stream(self, stream: str) -> None:
        self.previous = {k: v for k, v in self.previous.items() if k[0] != stream}
        if not self.durable:
            with self.db:
                self.db.execute("DELETE FROM orion_last_visible_v1 WHERE scope=?",
                                (self._scope(None, stream),))

    def answer(self, question: str, device_id: str | None, stream: str, *, known_only: bool = False) -> dict | None:
        rows = self.db.execute(
            "SELECT evidence FROM orion_last_visible_v1 WHERE scope=?",
            (self._scope(device_id, stream),),
        )
        return answer_location(question, (json.loads(row[0]) for row in rows), known_only=known_only)

    def count(self) -> int:
        return self.db.execute("SELECT count(*) FROM orion_last_visible_v1").fetchone()[0]

    def forget(self, device_id: str, stream: str) -> int:
        scope = self._scope(device_id, stream)
        self.previous = {k: v for k, v in self.previous.items() if k[1] != scope}
        with self.db:
            return self.db.execute(
                "DELETE FROM orion_last_visible_v1 WHERE scope=?",
                (scope,),
            ).rowcount

    def clear(self) -> None:
        self.previous.clear()
        with self.db:
            self.db.execute("DELETE FROM orion_last_visible_v1")

    def close(self) -> None:
        self.db.close()
