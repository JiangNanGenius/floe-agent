# SPDX-License-Identifier: MPL-2.0
"""Opt-in daemon. All administrative changes require local access to the private state."""

import base64
import contextlib
import fcntl
import signal
import socket
import sqlite3
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import desktop_ops
import follow
import models
import temporary
import temporary_provider
import task_schedule
import workbench
import web_scope
from agent import Worker, sandbox_binary
from browser import Browser
from link import Endpoint, LinkError, native
from network import Network
from routes import Routes
from store import Reject, check, decode, encode, uid

LOCAL = "control.sock"
ERRORS = (
    LinkError,
    OSError,
    sqlite3.Error,
    ValueError,
    TypeError,
    KeyError,
    Reject,
    RecursionError,
    OverflowError,
)


def read_local(sock):
    data = bytearray()
    while True:
        block = sock.recv(65536)
        if not block:
            return decode(data)
        data.extend(block)
        check(len(data) <= 1048576, "tooLarge")


def query(store, **req):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(30)
        sock.connect(str(store.root / LOCAL))
        sock.sendall(encode(req))
        sock.shutdown(socket.SHUT_WR)
        result = read_local(sock)
        if "failure" in result:
            raise Reject(result["failure"])
        return result


def code(addr):
    return "floe-device:" + base64.b64encode(encode(dict(version=1, address=addr))).decode()


class Host:
    def __init__(self, store, library, engine, key, loopback=False):
        self.store = store
        self.stop = threading.Event()
        self.engine = Path(engine)
        self.worker = Worker(store, self.engine, self.stop, key)
        with store.tx() as db:
            self.cfg = store.config(db)
            store.models.key(models.current(db, False))
        if self.cfg["executor"]:
            check(self.engine.is_file() and self.cfg.get("model") and self.cfg.get("baseUrl"), "unavailable")
        self.ep = Endpoint(native(library), store.root, self.cfg["relay"], loopback)
        self.net = Network(store, self.ep.relays)
        self.routes = Routes(store, self.ep, self.stop)
        self.jobs = []
        self.slots = threading.BoundedSemaphore(24)
        self.temporary_epoch = uid()
        self.temporary_slots = threading.BoundedSemaphore(2)

    def spawn(self, handler, *args):
        self.jobs = [t for t in self.jobs if t.is_alive()]
        t = threading.Thread(target=handler, args=args)
        self.jobs.append(t)
        t.start()

    def serve(self, conn):
        try:
            with self.store.tx() as db:
                epoch = self.store.peer(db, conn.peer)["epoch"]
            negotiated = set()
            while not self.stop.is_set():
                try:
                    data = conn.receive(timeout=1200)
                except LinkError as exc:
                    if exc.args[0] != -13:
                        break
                    with self.store.tx() as db:
                        check(self.store.peer(db, conn.peer)["epoch"] == epoch, "notShared")
                    continue
                try:
                    with self.store.tx() as db:
                        check(self.store.peer(db, conn.peer)["epoch"] == epoch, "notShared")
                    answer = self.net.reply(conn.peer, data, negotiated, connection_epoch=epoch)
                    conn.respond(answer)
                except ERRORS:
                    conn.lib.floe_connection_discard(conn.ptr)
                    break
        except ERRORS:
            pass
        finally:
            conn.close()
            self.slots.release()

    def local(self, listener):
        # Keep administrative calls responsive during slow network requests or partial reads.
        slots = threading.BoundedSemaphore(8)
        with ThreadPoolExecutor(max_workers=8) as clients:
            while not self.stop.is_set():
                try:
                    conn, _ = listener.accept()
                except socket.timeout:
                    continue
                if not slots.acquire(False):
                    conn.close()
                    continue
                clients.submit(self.local_request, conn, slots)

    def local_request(self, conn, slots):
        try:
            with conn:
                conn.settimeout(3)
                try:
                    req = read_local(conn)
                    op = req["action"]
                    if op == "temporary":
                        check(self.temporary_slots.acquire(False), "busy")
                        try:
                            temporary.respond(self.store, conn, req, self.stop, self.temporary_epoch, engine=self.engine)
                        finally:
                            self.temporary_slots.release()
                        return
                    if op == "web":
                        reply = self.browser.status(req["mode"])
                    elif op == "skills":
                        import local_skills
                        import skill_hub
                        if req["mode"] == "refresh":
                            try:
                                reply = dict(previews=skill_hub.catalog(self.store, self.engine, True))
                            except Exception:
                                raise Reject("unavailable") from None
                        else:
                            reply = local_skills.request(self.store, req)
                            if req["mode"] == "list":
                                try:
                                    reply["previews"] = skill_hub.catalog(self.store, self.engine)
                                except Exception:
                                    reply["catalogError"] = True
                    elif op == "web-scope":
                        reply = web_scope.request(self.store, req)
                    elif op == "provider":
                        reply = self.store.models.request(self.store, req, self.engine)
                    elif op == "ui":
                        reply = workbench.api(self.store, req["method"], req["path"], req["body"], native=True)
                    elif op == "pending":
                        with self.store.tx() as db:
                            reply = workbench.state(
                                self.store, db, native=True, target=req.get("task"), project=req.get("project")
                            )
                    elif op == "guide":
                        reply = workbench.guide(self.store, req)
                    elif op == "task-schedule":
                        reply = task_schedule.request(self.store, req)
                    elif op == "compose":
                        reply = desktop_ops.request(self.store, req)
                    elif op == "desktop":
                        if not hasattr(self, "temporary_ready"):
                            engine = getattr(self, "engine", None)
                            self.temporary_ready = bool(engine and temporary_provider.available(engine))
                        catalog = getattr(self.store, "reasoning", None)
                        if catalog:
                            with self.store.tx() as db:
                                selected = models.current(db)
                            catalog.refresh(selected)
                        with self.store.tx() as db:
                            reply = workbench.state(self.store, db, desktop=True)
                            if getattr(self, "worker", None) and not self.stop.is_set():
                                workbench.mark_active(self.store, db, reply["tasks"], self.worker.claimed)
                            reply["taskSchedules"] = True
                            reply["localSkills"] = True
                            reply["temporaryChat"] = self.temporary_ready
                            reply["temporaryBinding"] = temporary.channel(models.current(db), self.temporary_epoch)
                        reply["readOnlyCommands"] = bool(sandbox_binary())
                        reply["taskAccess"] = True
                        reply["privateFiles"] = True
                    elif op == "resolve":
                        reply = workbench.resolve(self.store, req["args"], req.get("answer"))
                    elif op == "ticket":
                        reply = dict(ticket=code(self.ep.address()))
                    elif op == "members":
                        reply = dict(
                            centers=[
                                dict(id=c.key, forwarding=c.ready, members=list(c.members.values()))
                                for c in self.routes.centers
                            ]
                        )
                    elif op == "status":
                        reply = dict(
                            endpointID=self.ep.id,
                            port=self.ep.port,
                            online=True,
                            relayConfigured=bool(self.ep.relays),
                            agentReady=self.engine.is_file(),
                            shellAvailable=bool(sandbox_binary()),
                        )
                    else:
                        check(op == "request")
                        reply = self.routes.request(req["peer"], req["operation"], req["request"])
                except Reject as exc:
                    reply = dict(failure=str(exc))
                except ERRORS:
                    reply = dict(failure="unavailable")
                with contextlib.suppress(OSError):
                    conn.sendall(encode(reply))
        finally:
            slots.release()

    def execute(self):
        try:
            while not self.stop.is_set():
                if not self.worker.next_task():
                    self.stop.wait(0.2)
        finally:
            self.stop.set()

    def run(self):
        path = self.store.root / LOCAL
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            try:
                if path.is_socket():
                    path.unlink()
                self.worker.recover()
                schedules = task_schedule.Clock()
                self.browser = Browser(self.store)
                listener.bind(str(path))
                listener.listen(8)
                listener.settimeout(0.4)
                self.spawn(self.local, listener)
                if self.cfg["executor"]:
                    self.spawn(follow.serve, self.store, self.stop)
                started = False
                while not self.stop.is_set():
                    self.net.expire()
                    with self.store.tx() as db:
                        self.worker.cancel_queued(db)
                        if self.store.config(db) != self.cfg:
                            return
                        schedules.tick(self.store, db)
                        if not started and models.current(db)["executor"]:
                            for _ in range(2):
                                self.spawn(self.execute)
                            started = True
                    try:
                        conn = self.ep.accept()
                    except LinkError as exc:
                        if exc.args[0] == -2:
                            raise
                        continue
                    if self.slots.acquire(False):
                        self.spawn(self.serve, conn)
                    else:
                        conn.close()
            finally:
                self.stop.set()
                if hasattr(self, "browser"):
                    self.browser.close()
                for t in self.jobs:
                    t.join()
                self.routes.close()
                self.ep.close()
                if path.is_socket():
                    path.unlink()


def daemon(store, library, engine, session, loopback=False):
    with (store.root / "service.lock").open("ab") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        quit = threading.Event()
        current = None

        def interrupt(*_):
            quit.set()
            if current:
                current.stop.set()

        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, interrupt)
        store.models = session
        while not quit.is_set():
            current = Host(store, library, engine, store.models, loopback)
            if quit.is_set():
                current.stop.set()
            current.run()
            if not quit.is_set():
                with store.tx() as db:
                    check(current.cfg != store.config(db), "unavailable")
