"""Exercise the private child through its real startup pipe and owned loopback socket."""
import asyncio
import http.client
import json
from pathlib import Path
import select
import subprocess
import sys
import unittest
from threading import Event
from types import SimpleNamespace
from unittest.mock import patch
from uuid import UUID, uuid4

from server.paired_main import _serve, create_app
from server.services.paired_store import PairedStore
from server.services.last_visible import LastVisibleMemory
from websockets.exceptions import InvalidStatus
from websockets.sync.client import connect

ROOT = Path(__file__).resolve().parents[2]


class PairedServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.history = "orion-pair-" + uuid4().hex
        grant = str(uuid4())
        cls.auth = {"Authorization": "Bearer " + grant}
        cls.child = subprocess.Popen([sys.executable, "-B", "-m", "server.paired_main"],
                                     cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True)
        cls.addClassCleanup(cls.stop)
        cls.child.stdin.write(json.dumps({"history": cls.history, "grant": grant}) + "\n")
        cls.child.stdin.flush()
        if not select.select([cls.child.stdout], [], [], 12)[0]:
            raise AssertionError("No readiness message")
        line = cls.child.stdout.readline()
        if not line or grant in line or cls.history in line:
            raise AssertionError("Expected only a port and an instance ID on the private pipe")
        ready = json.loads(line)
        cls.port = ready["port"]
        cls.instance = str(UUID(ready["instance_id"]))
        if set(ready) != {"port", "instance_id"} or cls.instance == grant or not 1024 <= cls.port <= 65535:
            raise AssertionError("Invalid launch receipt")

    @classmethod
    def stop(cls):
        child = cls.child
        child.stdin.close()
        try:
            child.wait(timeout=6)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=3)
            raise
        finally:
            extra = child.stdout.read() + child.stderr.read()
            child.stdout.close()
            child.stderr.close()
        if child.returncode or extra:
            raise AssertionError("Paired child failed or wrote unexpected output")

    def status(self, headers):
        self.assertIsNone(self.child.poll())
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3)
        try:
            conn.request("GET", "/status", headers=headers)
            response = conn.getresponse()
            return response.status, response.read()
        finally:
            conn.close()

    def open(self, headers):
        self.assertIsNone(self.child.poll())
        return connect(f"ws://127.0.0.1:{self.port}/ios", additional_headers=headers,
                       proxy=None, open_timeout=3, close_timeout=2)

    def authorize(self):
        ws = self.open(self.auth)
        self.addCleanup(ws.close)
        ack = json.loads(ws.recv(3))
        self.assertEqual(ack, {"type": "connection_ack", "paired_store": {
            "version": 1, "instance_id": self.instance}})
        return ws

    def packet(self, action, **fields):
        return {"type": "paired_" + action, "request_id": str(uuid4()), "device_id": self.history,
                "instance_id": self.instance, "budget_ms": 1500, **fields}

    def send(self, ws, packet, expected, code=None):
        ws.send(json.dumps(packet))
        reply = json.loads(ws.recv(3))
        self.assertEqual(reply["type"], "paired_" + expected)
        self.assertEqual(reply["request_id"], packet["request_id"])
        if code:
            self.assertEqual(reply, {"type": "paired_error", "request_id": packet["request_id"], "code": code})
        return reply

    def test_only_the_native_launcher_can_open_either_route(self):
        for headers in [{}, {"Authorization": "Bearer " + self.instance},
                        dict(self.auth, Origin="https://example.invalid")]:
            status, body = self.status(headers)
            self.assertEqual(status, 403)
            self.assertNotIn(self.instance.encode(), body)
            with self.assertRaises(InvalidStatus) as refusal:
                self.open(headers)
            self.assertEqual(refusal.exception.response.status_code, 403)
        status, body = self.status(self.auth)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["paired_store"], {"version": 1, "instance_id": self.instance})

    def test_invalid_metadata_cannot_claim_an_existing_connection(self):
        ws = self.authorize()
        ask = self.packet("answer", question="Where is the cup?")
        self.send(ws, dict(ask, instance_id=str(uuid4())), "error", "instance")
        self.send(ws, dict(ask, device_id="orion-pair-" + uuid4().hex), "error", "session")
        for extra in ({"budget_ms": True}, {"budget_ms": 4001}, {"image_data": "unrelated"},
                      {"type": "forget_memory"}, {"question": "a\nb"}):
            self.send(ws, dict(ask, **extra), "error", "invalid")
        bad = {"label": "cup", "confidence": 0.9, "bbox": [0.1, 0.2, 0.4, 0.5]}
        for box in [dict(bad, track_id=5), dict(bad, confidence=True), dict(bad, bbox=[1, 2, 3, 4])]:
            self.send(ws, self.packet("record", timestamp=2, detections=[box]), "error", "invalid")

    def test_reconnect_lost_forget_and_wrong_history(self):
        old = self.authorize()
        cup = {"label": "cup", "confidence": 0.91, "bbox": [0.1, 0.2, 0.4, 0.5]}
        first = self.packet("record", timestamp=100, detections=[cup])
        self.send(old, first, "recorded")
        erase = self.packet("forget", cutoff=95)
        self.assertEqual(self.send(old, erase, "forgotten")["deleted"], 1)
        new = self.authorize()
        second = self.packet("record", timestamp=115, detections=[cup])
        self.send(new, second, "recorded")
        self.send(old, self.packet("forget", cutoff=120), "error", "session")
        self.send(old, self.packet("answer", question="Where is my cup?"), "error", "session")
        self.send(new, first, "error", "stale")
        self.send(new, dict(second, timestamp=116), "error", "conflict")
        self.assertEqual(self.send(new, erase, "forgotten")["deleted"], 1)
        self.send(new, self.packet("record", timestamp=116, detections=[]), "recorded")
        ask = self.packet("answer", question="Where is the cup now?")
        answer = self.send(new, ask, "answered")
        self.assertIsNone(answer["memory"]["current_location"])
        self.assertEqual(answer["memory"]["last_visible"]["frame_id"], second["request_id"])
        for question in ("Where is my cup?", "Why did the cup move?"):
            reply = self.send(new, self.packet("answer", question=question), "answered")
            self.assertIsNone(reply["memory"]["last_visible"])
            self.assertEqual(reply["memory"]["status"], "unsupported")
        self.send(new, self.packet("forget", cutoff=116), "forgotten")
        self.assertEqual(self.send(new, ask, "answered")["memory"]["status"], "unknown")


class DisconnectTests(unittest.IsolatedAsyncioTestCase):
    async def test_disconnect_mid_transaction_rolls_back_before_reopen(self):
        history = "orion-pair-" + uuid4().hex
        store = PairedStore()
        with patch("server.paired_main.PairedStore", return_value=store):
            app = create_app(history, uuid4())
        async with app.router.lifespan_context(app):
            incoming = asyncio.Queue()
            staged, revoked, resume = Event(), Event(), Event()
            replies = []
            real_observe, real_end = LastVisibleMemory.observe, store.end

            def stall(memory, frame, stream):
                real_observe(memory, frame, stream)
                staged.set()
                resume.wait(3)

            def end(session):
                real_end(session)
                revoked.set()

            async def send_json(message):
                replies.append(message)

            ws = SimpleNamespace(app=app, receive=incoming.get, send_json=send_json)
            packet = dict(type="paired_record", device_id=history, request_id=str(uuid4()),
                          instance_id=str(store.instance_id), budget_ms=4000, timestamp=120,
                          detections=[dict(label="cup", confidence=0.9, bbox=[0.1, 0.1, 0.6, 0.6])])
            with patch.object(LastVisibleMemory, "observe", stall), patch.object(store, "end", end):
                task = asyncio.create_task(_serve(ws, history, store, app.state.pool))
                await incoming.put({"type": "websocket.receive", "text": json.dumps(packet)})
                try:
                    self.assertTrue(await asyncio.to_thread(staged.wait, 2))
                    await incoming.put({"type": "websocket.disconnect"})
                    self.assertTrue(await asyncio.to_thread(revoked.wait, 2))
                finally:
                    resume.set()
                    await asyncio.wait_for(task, 4)
            self.assertEqual(replies, [])
            await incoming.put({"type": "websocket.receive", "text": json.dumps(dict(
                type="paired_answer", request_id=str(uuid4()), question="Where is the cup?",
                instance_id=str(store.instance_id), device_id=history, budget_ms=2000))})

            async def finish(message):
                replies.append(message)
                await incoming.put({"type": "websocket.disconnect"})

            ws.send_json = finish
            await asyncio.wait_for(_serve(ws, history, store, app.state.pool), 3)
            self.assertEqual(replies[0]["memory"]["status"], "unknown")
