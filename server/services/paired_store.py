"""Ephemeral LastVisible histories for an authorized Mac bridge."""
from __future__ import annotations

import hashlib
import math
import time
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from threading import Lock
from uuid import UUID, uuid4

from .last_visible import LastVisibleMemory

if __package__ == "server.services":
    from ..models import DetectionFrame, FrameDataMessage
else:
    from models import DetectionFrame, FrameDataMessage


class PairedStoreError(Exception):
    """A refusal code safe to return without echoing evidence."""

    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


@dataclass(frozen=True)
class PairedSession:
    instance_id: UUID
    history: str
    session_id: UUID


def _new_history() -> LastVisibleMemory:
    # A separate in-memory database keeps eviction local to this pair.
    memory = LastVisibleMemory()
    # Python 3.12+ leaves explicit transactions alone inside observe's "with db".
    memory.db.autocommit = True
    memory.db.execute("""
        CREATE TABLE paired_forgets (
            request_id BLOB PRIMARY KEY, sent REAL NOT NULL, cutoff REAL NOT NULL, deleted INTEGER NOT NULL
        )
    """)
    memory.db.execute("CREATE INDEX paired_cutoff ON paired_forgets(cutoff)")
    memory.db.execute("CREATE TABLE paired_frames (frame_id TEXT PRIMARY KEY, digest BLOB NOT NULL)")
    return memory


class PairedStore:
    """Keep SQLite on one owner thread. Other threads can call end and shutdown."""

    def __init__(self, *, clock: Callable[[], float] = time.monotonic):
        self.instance_id = uuid4()
        self._clock = clock
        self._gate = Lock()
        self._stopped = False
        self._active: dict[str, PairedSession] = {}
        self._histories: dict[str, LastVisibleMemory] = {}

    def bind(self, history: str, *, instance_id: UUID) -> PairedSession:
        """Call only after the Mac authorizes this history on this server."""
        if instance_id != self.instance_id:
            raise PairedStoreError("instance")
        if not isinstance(history, str) or not history or history.strip() != history or len(history) > 128:
            raise PairedStoreError("invalid")
        with self._gate:
            if self._stopped:
                raise PairedStoreError("closed")
            if history not in self._histories:
                self._histories[history] = _new_history()
            self._histories[history].previous.clear()
            session = PairedSession(self.instance_id, history, uuid4())
            self._active[history] = session
            return session

    def end(self, session: PairedSession) -> None:
        with self._gate:
            if self._active.get(session.history) == session:
                del self._active[session.history]

    def shutdown(self) -> None:
        """Revoke pending work immediately, even while observe is running."""
        with self._gate:
            self._stopped = True
            self._active.clear()

    def close(self) -> None:
        """Release SQLite on the owner thread once outstanding calls have returned."""
        self.shutdown()
        for memory in self._histories.values():
            memory.close()
        self._histories.clear()

    def _check(self, session: PairedSession, deadline: float) -> None:
        if self._stopped:
            raise PairedStoreError("closed")
        if self._active.get(session.history) != session:
            raise PairedStoreError("session")
        if type(deadline) not in (int, float) or not self._clock() < deadline < math.inf:
            raise PairedStoreError("expired")

    @contextmanager
    def _transaction(self, session: PairedSession, deadline: float) -> Iterator[LastVisibleMemory]:
        with self._gate:
            self._check(session, deadline)
            memory = self._histories[session.history]
        # observe replaces entire entries. Rollback must also restore those entries.
        previous = memory.previous.copy()
        db = memory.db
        db.execute("BEGIN")
        try:
            yield memory
            with self._gate:
                self._check(session, deadline)
                db.execute("COMMIT")
        except BaseException:
            memory.previous = previous
            if db.in_transaction:
                db.execute("ROLLBACK")
            raise

    def record(self, session: PairedSession, frame: FrameDataMessage, *, deadline: float) -> None:
        """Accept a validated paired observation before the monotonic deadline."""
        if (frame.device_id != session.history or frame.detections is None
                or frame.image_data is not None or frame.vlm_description is not None
                or any(d.track_id is not None or d.contextual_label is not None for d in frame.detections)):
            raise PairedStoreError("invalid")
        observed = DetectionFrame(frame_id=frame.frame_id, device_id=session.history,
                                  timestamp=frame.timestamp, detections=frame.detections)
        with self._transaction(session, deadline) as memory:
            db = memory.db
            cutoff, = db.execute("SELECT max(cutoff) FROM paired_forgets").fetchone()
            if cutoff is not None and observed.timestamp <= cutoff:
                raise PairedStoreError("stale")
            # A newer sighting may have replaced the original frame in LastVisible.
            digest = hashlib.sha256(observed.model_dump_json().encode()).digest()
            prior = db.execute("SELECT digest FROM paired_frames WHERE frame_id=?",
                               (observed.frame_id,)).fetchone()
            if prior is not None:
                if prior[0] != digest:
                    raise PairedStoreError("conflict")
                return
            memory.observe(observed, session.session_id.hex)
            cursor = db.execute("INSERT INTO paired_frames VALUES (?, ?)", (observed.frame_id, digest))
            db.execute("DELETE FROM paired_frames WHERE rowid <= ?", (cursor.lastrowid - memory.capacity,))

    def forget(self, session: PairedSession, request_id: UUID, cutoff: float, *, deadline: float) -> int:
        """Retry with the same phone request ID and original Unix timestamp."""
        if (not isinstance(request_id, UUID) or type(cutoff) not in (int, float)
                or not 0 <= cutoff < 253_402_300_799):
            raise PairedStoreError("invalid")
        with self._transaction(session, deadline) as memory:
            db = memory.db
            receipt = db.execute("SELECT sent, deleted FROM paired_forgets WHERE request_id=?",
                                 (request_id.bytes,)).fetchone()
            if receipt is not None:
                if receipt[0] != cutoff:
                    raise PairedStoreError("conflict")
                return receipt[1]
            # The phone clock can move back. Cover every erased timestamp on replay.
            latest, = db.execute("SELECT max(seen) FROM orion_last_visible_v1").fetchone()
            deleted = memory.forget(session.history, session.session_id.hex)
            db.execute("DELETE FROM paired_frames")
            db.execute("INSERT INTO paired_forgets VALUES (?, ?, ?, ?)",
                       (request_id.bytes, cutoff, max(cutoff, latest or 0), deleted))
            return deleted

    def answer(self, session: PairedSession, question: str, *, deadline: float) -> dict:
        with self._transaction(session, deadline) as memory:
            return memory.answer(question, session.history, session.session_id.hex)
