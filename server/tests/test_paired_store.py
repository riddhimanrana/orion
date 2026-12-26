"""Synthetic paired histories on the real in-memory LastVisible store."""
import sqlite3
import unittest
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from itertools import permutations
from unittest.mock import patch
from uuid import UUID

from server.models import FrameDataMessage
from server.services.paired_store import PairedStore, PairedStoreError


FIRST = UUID(int=1)
SECOND = UUID(int=2)


def frame(stamp, *labels, history="a"):
    return FrameDataMessage(
        frame_id=f"frame-{stamp}", timestamp=stamp, device_id=history,
        detections=[dict(label=label, confidence=0.9, bbox=[0.1, 0.4, 0.2, 0.6])
                    for label in labels],
    )


class TestPairedStore(unittest.TestCase):
    def setUp(self):
        self.now = 1.0
        self.store = PairedStore(clock=lambda: self.now)
        self.addCleanup(self.store.close)
        self.a = self.bind("a")

    def bind(self, history):
        return self.store.bind(history, instance_id=self.store.instance_id)

    def seen(self, session, label="cup"):
        reply = self.store.answer(session, f"Where is the {label}?", deadline=10)
        self.assertIsNone(reply["memory"]["current_location"])
        return reply["memory"]["last_visible"]

    def test_lost_reply_then_reconnect_cannot_erase_a_newer_sighting(self):
        self.store.record(self.a, frame(10, "cup"), deadline=5)
        self.store.forget(self.a, FIRST, 10, deadline=5)  # Discard the reply.
        self.store.record(self.a, frame(11, "cup"), deadline=5)
        session = self.bind("a")
        self.store.end(self.a)  # The old connection reports its loss late.
        self.assertEqual(self.store.forget(session, FIRST, 10, deadline=5), 1)
        self.assertEqual(self.seen(session)["timestamp"], 11)
        with self.assertRaisesRegex(PairedStoreError, "stale"):
            self.store.record(session, frame(10, "bottle"), deadline=5)
        with self.assertRaisesRegex(PairedStoreError, "session"):
            self.store.record(self.a, frame(12, "cup"), deadline=5)

    def test_two_forgets_then_reordered_retries_and_delayed_frames(self):
        self.store.record(self.a, frame(1, "cup", "book"), deadline=5)
        self.assertEqual(self.store.forget(self.a, FIRST, 2, deadline=5), 2)
        self.store.record(self.a, frame(4, "book"), deadline=5)
        self.assertEqual(self.store.forget(self.a, SECOND, 5, deadline=5), 1)
        self.store.record(self.a, frame(6, "cup"), deadline=5)
        self.assertIsNone(self.seen(self.a, "book"))
        for request_id, before, expected in [
            (FIRST, 2, 2), (SECOND, 5, 1), (FIRST, 2, 2)
        ]:
            self.assertEqual(self.store.forget(self.a, request_id, before, deadline=5), expected)
        with self.assertRaisesRegex(PairedStoreError, "conflict"):
            self.store.forget(self.a, FIRST, 100, deadline=5)
        for stamp in (1, 2, 4, 5):
            with self.assertRaisesRegex(PairedStoreError, "stale"):
                self.store.record(self.a, frame(stamp, "book"), deadline=5)
        self.assertEqual(self.seen(self.a)["timestamp"], 6)
        self.store.record(self.a, frame(7, "cup"), deadline=5)
        self.assertEqual(self.seen(self.a)["timestamp"], 7)

    def test_scopes_cutoffs_counts_and_cache_belong_to_one_pair(self):
        b = self.bind("b")
        for session in (self.a, b):
            self.store.record(session, frame(10, "cup", history=session.history), deadline=5)
        old_a, old_b = self.seen(self.a), self.seen(b)
        with self.assertRaisesRegex(PairedStoreError, "invalid"):
            self.store.record(b, frame(15, "cup"), deadline=5)
        with self.assertRaisesRegex(PairedStoreError, "session"):
            self.store.forget(replace(self.a, history="b"), FIRST, 18, deadline=5)
        self.assertEqual(self.store.forget(self.a, FIRST, 10, deadline=5), 1)
        self.assertIsNone(self.seen(self.a))
        self.assertEqual(self.seen(b), old_b)
        self.store.record(b, frame(9, "book", history="b"), deadline=5)
        self.assertEqual(self.seen(b, "book")["timestamp"], 9)
        self.store.record(b, frame(11, "cup", history="b"), deadline=5)
        self.assertEqual(self.seen(b)["entity_id"], old_b["entity_id"])
        self.assertEqual(self.store.forget(b, FIRST, 11, deadline=5), 2)
        self.assertEqual(self.store.forget(self.a, FIRST, 10, deadline=5), 1)
        self.store.record(self.a, frame(11, "cup"), deadline=5)
        self.assertNotEqual(self.seen(self.a)["entity_id"], old_a["entity_id"])

    def test_clock_rollback_cannot_leave_a_row_or_replay_it_after_forget(self):
        self.store.record(self.a, frame(100, "book"), deadline=5)
        self.assertEqual(self.store.forget(self.a, FIRST, 40, deadline=5), 1)
        self.assertIsNone(self.seen(self.a, "book"))
        with self.assertRaisesRegex(PairedStoreError, "stale"):
            self.store.record(self.a, frame(100, "book"), deadline=5)
        self.assertEqual(self.store.forget(self.a, SECOND, 35, deadline=5), 0)
        self.store.record(self.a, frame(101, "cup"), deadline=5)
        self.assertEqual(self.store.forget(self.a, FIRST, 40, deadline=5), 1)
        self.assertEqual(self.store.forget(self.a, SECOND, 35, deadline=5), 0)
        self.assertEqual(self.seen(self.a)["timestamp"], 101)

    def test_whole_history_erasure_in_every_order_of_two_forgets_and_three_sightings(self):
        labels = {1: "cup", 3: "book", 5: "bottle"}
        for order in permutations(range(1, 6)):
            with self.subTest(order=order):
                store = PairedStore(clock=lambda: 1)
                try:
                    session = store.bind("a", instance_id=store.instance_id)
                    rows, counts = set(), {}
                    cutoff = 0
                    for stamp in order:
                        if stamp in labels:
                            packet = frame(stamp, labels[stamp])
                            if stamp <= cutoff:
                                with self.assertRaisesRegex(PairedStoreError, "stale"):
                                    store.record(session, packet, deadline=5)
                            else:
                                store.record(session, packet, deadline=5)
                                rows.add(stamp)
                        else:
                            cutoff = max(cutoff, stamp, *rows)
                            counts[stamp] = len(rows)
                            rows.clear()
                            count = store.forget(session, UUID(int=stamp), stamp, deadline=5)
                            self.assertEqual(count, counts[stamp])
                    for stamp in (4, 2):
                        count = store.forget(session, UUID(int=stamp), stamp, deadline=5)
                        self.assertEqual(count, counts[stamp])
                    for stamp, label in labels.items():
                        reply = store.answer(session, f"Where is the {label}?", deadline=5)
                        self.assertEqual(reply["memory"]["last_visible"] is not None, stamp in rows)
                finally:
                    store.close()

    def test_full_restart_rejects_queued_work_and_requires_a_fresh_binding(self):
        old = self.a
        self.store.record(old, frame(10, "cup"), deadline=5)
        self.store.forget(old, FIRST, 10, deadline=5)
        self.store.record(old, frame(11, "book"), deadline=5)
        self.store.close()
        with self.assertRaisesRegex(PairedStoreError, "closed"):
            self.bind("a")
        fresh = PairedStore(clock=lambda: 1)
        self.addCleanup(fresh.close)
        with self.assertRaisesRegex(PairedStoreError, "instance"):
            fresh.bind("a", instance_id=old.instance_id)
        new = fresh.bind("a", instance_id=fresh.instance_id)
        self.assertNotEqual(new.session_id, old.session_id)
        self.assertIsNone(fresh.answer(new, "Where is the book?", deadline=5)["memory"]["last_visible"])
        for retired in (old, replace(old, instance_id=new.instance_id)):
            with self.assertRaisesRegex(PairedStoreError, "session"):
                fresh.record(retired, frame(10, "cup"), deadline=5)
            with self.assertRaisesRegex(PairedStoreError, "session"):
                fresh.forget(retired, SECOND, 20, deadline=5)
        fresh.record(new, frame(12, "cup"), deadline=5)
        self.assertEqual(fresh.forget(new, SECOND, 20, deadline=5), 1)

    def test_mac_session_ends_while_the_store_holds_a_write(self):
        self.store.record(self.a, frame(1, "book"), deadline=5)
        memory = self.store._histories["a"]
        observe = memory.observe

        def held(frame, stream):
            observe(frame, stream)
            self.assertTrue(memory.db.in_transaction)
            self.store.end(self.a)

        with patch.object(memory, "observe", held):
            with self.assertRaisesRegex(PairedStoreError, "session"):
                self.store.record(self.a, frame(2, "cup"), deadline=5)
        rebound = self.bind("a")
        self.assertIsNone(self.seen(rebound))
        self.assertEqual(self.seen(rebound, "book")["timestamp"], 1)

    def test_shutdown_from_another_thread_during_observe_rolls_back(self):
        memory = self.store._histories["a"]
        observe = memory.observe

        def held(frame, stream):
            observe(frame, stream)
            self.assertEqual(memory.count(), 1)
            worker.submit(self.store.shutdown).result(timeout=2)

        with ThreadPoolExecutor(max_workers=1) as worker, patch.object(memory, "observe", held):
            with self.assertRaisesRegex(PairedStoreError, "closed"):
                self.store.record(self.a, frame(10, "cup"), deadline=5)
        self.assertEqual(memory.count(), 0)
        self.assertEqual(memory.previous, {})
        with self.assertRaisesRegex(PairedStoreError, "closed"):
            self.store.forget(self.a, FIRST, 11, deadline=5)

    def test_deadline_at_commit_restores_evicted_rows_and_retries_the_failed_frame(self):
        memory = self.store._histories["a"]
        memory.capacity = 1
        self.store.record(self.a, frame(10, "cup"), deadline=5)
        observe = memory.observe

        def late(frame, stream):
            observe(frame, stream)
            self.now = 5

        with patch.object(memory, "observe", late):
            with self.assertRaisesRegex(PairedStoreError, "expired"):
                self.store.record(self.a, frame(11, "book"), deadline=5)
        self.assertEqual(self.seen(self.a)["timestamp"], 10)
        self.assertIsNone(self.seen(self.a, "book"))
        self.store.record(self.a, frame(11, "book"), deadline=6)
        self.assertEqual(self.seen(self.a, "book")["timestamp"], 11)

    def test_expired_forget_restores_rows_cutoff_cache_and_receipt(self):
        self.store.record(self.a, frame(10, "cup"), deadline=5)
        prior = self.seen(self.a)
        with patch.object(self.store, "_clock", side_effect=[1, 5]):
            with self.assertRaisesRegex(PairedStoreError, "expired"):
                self.store.forget(self.a, FIRST, 12, deadline=5)
        self.assertEqual(self.seen(self.a), prior)
        self.store.record(self.a, frame(11, "cup"), deadline=5)
        self.assertEqual(self.seen(self.a)["entity_id"], prior["entity_id"])
        self.assertEqual(self.store.forget(self.a, FIRST, 11, deadline=5), 1)

    def test_failed_receipt_leaves_history_intact_for_a_retry(self):
        self.store.record(self.a, frame(10, "cup"), deadline=5)
        db = self.store._histories["a"].db
        db.execute("""
            CREATE TRIGGER fail_receipt BEFORE INSERT ON paired_forgets
            BEGIN SELECT RAISE(ABORT, 'fixture'); END
        """)
        with self.assertRaises(sqlite3.IntegrityError):
            self.store.forget(self.a, FIRST, 14, deadline=5)
        self.assertEqual(self.seen(self.a)["timestamp"], 10)
        db.execute("DROP TRIGGER fail_receipt")
        self.store.record(self.a, frame(12, "book"), deadline=5)
        self.assertEqual(self.store.forget(self.a, FIRST, 14, deadline=5), 2)

    def test_invalid_forget_does_not_erase_or_reserve_an_id(self):
        self.store.record(self.a, frame(10, "cup"), deadline=5)
        for cutoff in (-1, 253_402_300_799, float("nan"), float("inf"), True, None):
            with self.assertRaises(PairedStoreError) as failure:
                self.store.forget(self.a, FIRST, cutoff, deadline=5)
            self.assertEqual(failure.exception.code, "invalid")
        self.assertEqual(self.store.forget(self.a, FIRST, 12, deadline=5), 1)

    def test_expired_or_unbounded_deadlines_never_start_work(self):
        for deadline in (0, 1, float("inf"), float("nan")):
            with self.assertRaisesRegex(PairedStoreError, "expired"):
                self.store.record(self.a, frame(1, "book"), deadline=deadline)
            with self.assertRaisesRegex(PairedStoreError, "expired"):
                self.store.forget(self.a, FIRST, 10, deadline=deadline)
        self.store.record(self.a, frame(2, "cup"), deadline=5)
        self.assertIsNone(self.seen(self.a, "book"))

    def test_ephemeral_capacity_blank_frame_and_duplicate_after_reconnect(self):
        b = self.bind("b")
        for memory in self.store._histories.values():
            self.assertFalse(memory.durable)
            self.assertEqual(memory.db.execute("PRAGMA database_list").fetchall(), [(0, "main", "")])
            memory.capacity = 1
        self.store.record(self.a, frame(1, "cup"), deadline=5)
        self.store.record(b, frame(2, "cup", history="b"), deadline=5)
        self.store.record(b, frame(3, "book", history="b"), deadline=5)
        self.assertIsNone(self.seen(b))
        self.assertEqual(self.seen(b, "book")["timestamp"], 3)
        prior = self.seen(self.a)
        self.store.record(self.a, frame(2), deadline=5)
        self.a = self.bind("a")
        self.store.record(self.a, frame(1, "cup"), deadline=5)
        self.assertEqual(self.seen(self.a), prior)
        self.assertEqual(self.store.forget(self.a, FIRST, 1, deadline=5), 1)

    def test_no_images_descriptions_or_missing_measurements(self):
        for fields in ({"image_data": "marker"}, {"vlm_description": "marker"}, {"detections": None}):
            with self.assertRaisesRegex(PairedStoreError, "invalid"):
                self.store.record(self.a, frame(1, "cup").model_copy(update=fields), deadline=5)
        self.assertIsNone(self.seen(self.a))

    def test_retried_intermediate_frame_does_not_invent_a_second_row(self):
        for stamp in (10, 11, 12):
            self.store.record(self.a, frame(stamp, "cup"), deadline=5)
        session = self.bind("a")
        self.store.record(session, frame(11, "cup"), deadline=5)
        self.assertEqual(self.seen(session)["timestamp"], 12)
        self.assertEqual(self.store.forget(session, FIRST, 13, deadline=5), 1)

    def test_recent_frame_ids_reject_changed_content_and_expire_with_the_evidence(self):
        memory = self.store._histories["a"]
        memory.capacity = 2
        for stamp in range(5):
            self.store.record(self.a, frame(stamp, "cup"), deadline=5)
        with self.assertRaisesRegex(PairedStoreError, "conflict"):
            self.store.record(self.a, frame(4, "book"), deadline=5)
        self.assertEqual(memory.db.execute("SELECT count(*) FROM paired_frames").fetchone()[0], 2)
        self.store.forget(self.a, FIRST, 6, deadline=5)
        self.assertEqual(memory.db.execute("SELECT count(*) FROM paired_frames").fetchone()[0], 0)
