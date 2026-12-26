"""One Mac-owned, memory-only child per approved pair. No ordinary Orion routes."""
from __future__ import annotations

import asyncio
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
import json
import re
import secrets
import socket
import sys
from threading import Event
import time
from uuid import UUID

from fastapi import FastAPI, Request, Response, WebSocket, WebSocketDisconnect
import uvicorn

from .models import FrameDataMessage
from .services.paired_store import PairedStore, PairedStoreError

_COMMON = {"type", "instance_id", "device_id", "request_id", "budget_ms"}
_FIELDS = {
    "paired_record": {"timestamp", "detections"},
    "paired_answer": {"question"},
    "paired_forget": {"cutoff"},
}


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Duplicate field")
    return result


def _uuid(text) -> UUID:
    if not isinstance(text, str) or str(parsed := UUID(text)) != text:
        raise ValueError("Expected a canonical UUID")
    return parsed


def _validate(packet, history, instance):
    kind = packet["type"]
    if not isinstance(kind, str) or kind not in _FIELDS or packet.keys() != _COMMON | _FIELDS[kind]:
        raise ValueError("Invalid message")
    if packet["instance_id"] != str(instance):
        raise PairedStoreError("instance")
    if packet["device_id"] != history:
        raise PairedStoreError("session")
    budget = packet["budget_ms"]
    if type(budget) is not int or not 1 <= budget <= 4000:
        raise ValueError("Invalid budget")
    if kind == "paired_record":
        boxes = packet["detections"]
        if not isinstance(boxes, list) or len(boxes) > 12:
            raise ValueError("Invalid detection list")
        for box in boxes:
            if not isinstance(box, dict) or box.keys() != {"label", "confidence", "bbox"}:
                raise ValueError("Only measured boxes are accepted")
            label = box["label"]
            if not isinstance(label, str) or not re.fullmatch(r"[a-z ]{1,32}", label) or label != label.strip():
                raise ValueError("Invalid label")
        return FrameDataMessage.model_validate(dict(
            frame_id=packet["request_id"], timestamp=packet["timestamp"], device_id=history,
            detections=boxes), strict=True)
    if kind == "paired_answer":
        question = packet["question"]
        if (not isinstance(question, str) or not question.strip() or len(question.encode()) > 1000
                or not question.isprintable()):
            raise ValueError("Invalid question")
    elif type(packet["cutoff"]) not in (float, int) or not 0 <= packet["cutoff"] < 253402300799:
        raise ValueError("Invalid cutoff")
    return None


class _Connection:
    """Keep the binding with the originating socket, including while SQLite is busy."""

    def __init__(self, store: PairedStore):
        self.store = store
        self.session = None
        self.ended = Event()

    def end(self):
        self.ended.set()
        if self.session is not None:
            self.store.end(self.session)

    def run(self, packet, request_id, frame, deadline):
        if self.ended.is_set():
            raise PairedStoreError("session")
        if time.monotonic() >= deadline:
            raise PairedStoreError("expired")
        if self.session is None:
            self.session = self.store.bind(packet["device_id"], instance_id=self.store.instance_id)
            if self.ended.is_set():
                self.store.end(self.session)
                raise PairedStoreError("session")
        if frame is not None:
            self.store.record(self.session, frame, deadline=deadline)
            return {"type": "paired_recorded"}
        if packet["type"] == "paired_forget":
            count = self.store.forget(self.session, request_id, packet["cutoff"], deadline=deadline)
            return {"type": "paired_forgotten", "deleted": count}
        # Validate the active binding and deadline even for an unsupported question.
        question = packet["question"]
        answer = self.store.answer(self.session, question, deadline=deadline)
        if re.search(r"\b(my|our|mine|ours)\b", question, re.I):
            return {"type": "paired_answered", "answer": "I can’t identify your belongings from shared boxes.",
                    "memory": {"status": "unsupported", "last_visible": None, "current_location": None}}
        if answer is None:
            answer = {"answer": "I can look up the last sighting of a shared object.",
                      "memory": {"status": "unsupported", "last_visible": None, "current_location": None}}
        return {"type": "paired_answered", **answer}


async def _serve(ws, history, store, pool):
    connection = _Connection(store)
    loop = asyncio.get_running_loop()
    receive = asyncio.create_task(ws.receive())
    try:
        while True:
            event = await receive
            arrived = time.monotonic()
            if event["type"] == "websocket.disconnect":
                return
            raw = event.get("text")
            if not raw or len(raw.encode()) > 65536:
                await ws.close(code=1008)
                return
            try:
                packet = json.loads(raw, object_pairs_hook=_unique)
                request_id = _uuid(packet["request_id"])
            except (ValueError, KeyError, TypeError, RecursionError):
                await ws.close(code=1008)
                return

            # Watch for a disconnect while the owner thread has an open transaction.
            # The bridge must wait for the reply before starting another operation.
            receive = asyncio.create_task(ws.receive())
            try:
                frame = _validate(packet, history, store.instance_id)
                deadline = arrived + packet["budget_ms"] / 1000
                # Revoke in the event loop so a replacement can interrupt a staged write.
                # An old socket can never take the binding back.
                if connection.ended.is_set():
                    raise PairedStoreError("session")
                owner = ws.app.state.owner
                if owner is not connection:
                    if owner is not None:
                        owner.end()
                    ws.app.state.owner = connection
                work = loop.run_in_executor(pool, connection.run, packet, request_id, frame, deadline)
                done, _ = await asyncio.wait((receive, work), return_when=asyncio.FIRST_COMPLETED)
                if receive in done:
                    connection.end()
                    await asyncio.gather(work, return_exceptions=True)
                    if receive.result()["type"] != "websocket.disconnect":
                        await ws.close(code=1008)
                    return
                reply = work.result()
            except PairedStoreError as error:
                code = "unavailable" if error.code == "expired" else error.code
                reply = {"type": "paired_error", "code": code}
            except (KeyError, TypeError, ValueError, OverflowError):
                reply = {"type": "paired_error", "code": "invalid"}
            except Exception:
                reply = {"type": "paired_error", "code": "unavailable"}
            await ws.send_json({"request_id": str(request_id), **reply})
    except WebSocketDisconnect:
        pass
    finally:
        connection.end()
        if ws.app.state.owner is connection:
            ws.app.state.owner = None
        receive.cancel()
        await asyncio.gather(receive, return_exceptions=True)


def create_app(history: str, grant: UUID) -> FastAPI:
    if not re.fullmatch(r"orion-pair-[0-9a-f]{32}", history) or grant.version != 4:
        raise ValueError("Invalid private launch parameters")
    auth = f"Bearer {grant}".encode("ascii")
    store = PairedStore()
    offer = {"version": 1, "instance_id": str(store.instance_id)}

    @asynccontextmanager
    async def lifespan(app):
        with ThreadPoolExecutor(max_workers=1, thread_name_prefix="orion-pair") as pool:
            app.state.pool = pool
            try:
                yield
            finally:
                store.shutdown()
                await asyncio.get_running_loop().run_in_executor(pool, store.close)

    app = FastAPI(lifespan=lifespan, openapi_url=None, docs_url=None, redoc_url=None)
    app.state.owner = None
    app.state.instance_id = store.instance_id

    def allowed(request):
        headers = request.headers.getlist("authorization")
        return (request.client is not None and request.client.host == "127.0.0.1"
                and "origin" not in request.headers and not request.url.query
                and len(headers) == 1 and secrets.compare_digest(headers[0].encode("latin1"), auth))

    @app.get("/status")
    async def status(request: Request):
        if not allowed(request):
            return Response(status_code=403)
        return {"status": "ready", "memory_only": True, "processing_mode": "split", "paired_store": offer}

    @app.websocket("/ios")
    async def paired(ws: WebSocket):
        if not allowed(ws):
            await ws.close(code=1008)
            return
        await ws.accept()
        await ws.send_json({"type": "connection_ack", "paired_store": offer})
        await _serve(ws, history, store, app.state.pool)

    return app


async def _launch(app):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]

        class Child(uvicorn.Server):
            async def startup(self, sockets=None):
                await super().startup(sockets)
                if self.started:
                    print(json.dumps({"port": port, "instance_id": str(app.state.instance_id)}), flush=True)

        child = Child(uvicorn.Config(app, host="127.0.0.1", port=port, proxy_headers=False,
                                    ws_max_size=65536, ws_max_queue=2, access_log=False, log_level="critical",
                                    timeout_graceful_shutdown=3))
        loop = asyncio.get_running_loop()
        fd = sys.stdin.fileno()

        def stop():
            loop.remove_reader(fd)
            child.should_exit = True

        loop.add_reader(fd, stop)
        try:
            await child.serve(sockets=[listener])
        finally:
            loop.remove_reader(fd)


if __name__ == "__main__":
    try:
        bootstrap = json.loads(sys.stdin.buffer.readline(257), object_pairs_hook=_unique)
        if set(bootstrap) != {"history", "grant"}:
            raise ValueError("Invalid launch")
        app = create_app(bootstrap["history"], _uuid(bootstrap["grant"]))
    except (ValueError, KeyError, TypeError):
        sys.exit("Invalid paired server launch")
    asyncio.run(_launch(app))
