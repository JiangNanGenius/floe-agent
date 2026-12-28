# SPDX-License-Identifier: MPL-2.0
"""Connection reuse, member refresh and opaque UDP relay paths."""

import base64
import socket
import threading
import time

import follow
from link import LinkError
from network import envelope, payload, validate_member
from store import Reject, check, decode, encode, member, uid
from tasks import fields, fingerprint_request


class Channel:
    def __init__(self, ep, addr):
        self.conn = ep.connect(addr)
        try:
            self.offers = self.exchange(dict(version=1, operation="offers"))
        except BaseException:
            self.close()
            raise

    def exchange(self, request):
        reply = decode(self.conn.receive(encode(request), timeout=2300))
        check(type(reply["version"]) is int and reply["version"] == 1)
        if "failure" in reply:
            failure = reply["failure"]
            check(
                failure
                in (
                    "notShared",
                    "busy",
                    "conflict",
                    "cursorExpired",
                    "invalidResponse",
                    "tooLarge",
                    "unsupportedVersion",
                    "unavailable",
                    "disconnected",
                )
            )
            raise Reject(failure)
        return reply

    def request(self, op, inner):
        if op == "remoteControl":
            check(self.offers.get("remoteControl") is True, "notShared")
        else:
            version = self.offers.get({"deviceTask": "taskVersion", "deviceNetwork": "networkVersion"}[op])
            check(type(version) is int and version == 2, "unsupportedVersion")
        out = decode(payload(self.exchange(envelope(inner, op))["remotePayload"]))
        if op != "remoteControl":
            check(out["version"] == 2 and out["operation"] == inner["operation"])
        return out

    def close(self):
        self.conn.close()


class Center:
    """One independent worker per selected center, with its own serial Iroh channels."""

    def __init__(self, store, ep, key, stop):
        self.store, self.ep, self.key, self.stop = store, ep, key, stop
        self.members = {}
        self.sockets = {}
        self.lock = threading.Lock()
        self.ready = False
        self.thread = threading.Thread(target=self.loop)
        self.thread.start()

    def tunnel(self, peer):
        with self.lock:
            if not self.ready or peer not in self.sockets:
                return None
            port = self.sockets[peer].getsockname()[1]
            return dict(endpointID=peer, directAddresses=["127.0.0.1:" + str(port)])

    def sync_sockets(self, peers):
        with self.lock:
            for peer in set(self.sockets) - peers:
                self.sockets.pop(peer).close()
            for peer in peers - set(self.sockets):
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.bind(("127.0.0.1", 0))
                s.setblocking(False)
                self.sockets[peer] = s

    def exchange(self, channel):
        batch = []
        local = ("127.0.0.1", self.ep.port)
        for peer, sock in self.sockets.items():
            while len(batch) < 32:
                try:
                    data, source = sock.recvfrom(2049)
                except BlockingIOError:
                    break
                if source == local and 0 < len(data) <= 2048:
                    batch.append({"to": peer, "bytes": base64.b64encode(data).decode()})
        out = channel.request("deviceNetwork", dict(version=2, operation="exchange", packets=batch))
        packets = out["packets"]
        check(type(packets) is list and len(packets) <= 32)
        with self.store.tx() as db:
            check(self.store.peer(db, self.key)["forward"], "notShared")
            for packet in packets:
                fields(packet, "from bytes")
                peer = member(packet["from"])
                if peer in self.sockets and self.store.peer(db, peer)["forward"]:
                    self.sockets[peer].sendto(payload(packet["bytes"], 2048), local)
        return bool(batch or packets)

    def directory(self, channel, cfg):
        addr = self.ep.address()
        addr.pop("endpointID")
        channel.request(
            "deviceNetwork",
            dict(
                version=2,
                operation="register",
                name=cfg["name"],
                **{k: cfg[k] for k in ("executor", "center", "forwarder")},
                **addr,
            ),
        )
        members = channel.request("deviceNetwork", dict(version=2, operation="members"))["members"]
        check(type(members) is list and len(members) <= 128)
        found = {}
        for row in members:
            fields(row, "endpointID name executor center forwarder directAddresses", "relayURL")
            who = member(row["endpointID"])
            check(who not in found and who != self.ep.id)
            found[who] = validate_member(row, self.ep.relays)
        self.members = found

    def loop(self):
        directory = transfer = None
        renew = retry = 0
        errors = (LinkError, Reject, ValueError, OSError, TypeError, KeyError, RecursionError)
        try:
            while not self.stop.is_set():
                try:
                    with self.store.tx() as db:
                        cfg = self.store.config(db)
                        center = self.store.peer(db, self.key)
                        check(self.key in (cfg["primary"], cfg["backup"]), "notShared")
                        others = {
                            r[0] for r in db.execute("SELECT id FROM peers WHERE forward=1 AND id<>?", (self.key,))
                        }
                    address = decode(center["address"])
                except errors:
                    break
                now = time.monotonic()
                if now >= renew:
                    try:
                        if not directory:
                            directory = Channel(self.ep, address)
                        self.directory(directory, cfg)
                        renew = now + 20
                    except errors as exc:
                        # A relay-only peer has no directory grant. Its independently
                        # approved exchange channel must remain usable.
                        self.members = {}
                        if directory:
                            directory.close()
                        directory = None
                        renew = now + (20 if isinstance(exc, Reject) else 2)
                if not (center["forward"] and others and self.ep.port):
                    self.ready = False
                    self.sync_sockets(set())
                    if transfer:
                        transfer.close()
                        transfer = None
                    self.stop.wait(0.3)
                    continue
                if now < retry:
                    self.stop.wait(0.15)
                    continue
                try:
                    self.sync_sockets(others)
                    if not transfer:
                        transfer = Channel(self.ep, address)
                    active = self.exchange(transfer)
                    self.ready = True
                    self.stop.wait(0.003 if active else 0.05)
                except errors:
                    self.ready = False
                    if transfer:
                        transfer.close()
                    transfer = None
                    retry = time.monotonic() + 1
        finally:
            self.ready = False
            self.members = {}
            self.sync_sockets(set())
            for ch in (directory, transfer):
                if ch:
                    ch.close()


class Routes:
    def __init__(self, store, ep, stop):
        self.store, self.ep = store, ep
        with store.tx() as db:
            cfg = store.config(db)
        self.centers = [Center(store, ep, cfg[k], stop) for k in ("primary", "backup") if cfg[k]]
        self.pool = {}
        # Keep a given connection serial without blocking all other destinations.
        self.locks = [threading.Lock() for _ in range(32)]

    def close(self):
        for c in self.centers:
            c.thread.join()
        for ch in self.pool.values():
            ch.close()
        self.pool.clear()

    def candidates(self, peer):
        with self.store.tx() as db:
            row = self.store.peer(db, peer)
            addr = decode(row["address"])
            forward = bool(row["forward"])
        yield addr
        for center in self.centers:
            hint = center.members.get(peer)
            if hint:
                new = {k: hint[k] for k in ("endpointID", "directAddresses", "relayURL") if k in hint}
                if new != addr:
                    yield new
        if forward:
            for center in self.centers:
                tunnel = center.tunnel(peer)
                if tunnel:
                    yield tunnel

    def request(self, peer, op, req):
        with self.locks[hash(peer) % len(self.locks)]:
            with self.store.tx() as db:
                epoch = self.store.peer(db, peer)["epoch"]
                ambiguous = False
                mutation = op == "deviceTask" and req["operation"] in ("control", "create", *follow.MUTATIONS)
                resume = op == "deviceTask" and req["operation"] == "followControl" and req.get("action") == "resume"
                if mutation:
                    # A previous process may have died after sending. Remember only
                    # a fingerprint, never a copy of the other computer's task.
                    operation = uid(req["operationID"])
                    fingerprint = fingerprint_request(req)
                    db.execute("CREATE TABLE IF NOT EXISTS sent(peer TEXT,id TEXT,hash TEXT,PRIMARY KEY(peer,id))")
                    row = db.execute("SELECT hash FROM sent WHERE peer=? AND id=?", (peer, operation)).fetchone()
                    if row:
                        check(row["hash"] == fingerprint, "conflict")
                        ambiguous = True
                    else:
                        db.execute("INSERT INTO sent VALUES (?,?,?)", (peer, operation, fingerprint))
            cached = self.pool.pop(peer, None)

            def attempts():
                if cached:
                    yield None
                yield from self.candidates(peer)

            for addr in attempts():
                ch = None
                dispatched = False
                try:
                    ch = cached if addr is None else Channel(self.ep, addr)
                    if op == "deviceTask" and req["operation"] in follow.OPS:
                        directory = ch.request(op, dict(version=2, operation="directory"))
                        item = next(
                            (
                                p
                                for p in directory["projects"]
                                if uid(p["projectID"]) == uid(req["projectID"])
                                and uid(p["grantID"]) == uid(req["grantID"])
                            ),
                            None,
                        )
                        check(item and item["files"] is True, "notShared")
                        check(
                            type(item.get("followVersion")) is int and item["followVersion"] == 1,
                            "unsupportedVersion",
                        )
                    if ambiguous:
                        if op != "deviceTask":
                            raise Reject("disconnected")
                        query = {k: req[k] for k in ("version", "operationID", "projectID", "grantID")}
                        receipt = ch.request(op, dict(query, operation="receipt"))["receipt"]
                        check(receipt["operationID"].upper() == req["operationID"].upper())
                        check(receipt["state"] in ("unknown", "pending", "accepted", "rejected"))
                        # A lost rejection can also yield unknown. Do not resume a
                        # restored folder without a fresh, explicit operation.
                        if resume or receipt["state"] != "unknown":
                            result = dict(version=2, operation=req["operation"], receipt=receipt)
                        else:
                            result = ch.request(op, req)
                    else:
                        dispatched = True
                        result = ch.request(op, req)
                    if mutation:
                        receipt = result["receipt"]
                        check(uid(receipt["operationID"]) == operation)
                        if req["operation"] in follow.MUTATIONS and receipt["state"] == "accepted":
                            fields(receipt, "operationID state planID")
                            check(uid(receipt["planID"]) == uid(req.get("planID", operation)))
                    with self.store.tx() as db:
                        check(self.store.peer(db, peer)["epoch"] == epoch, "notShared")
                    self.pool[peer] = ch
                    ch = None
                    return result
                except LinkError as exc:
                    if exc.args[0] not in (-1, -2, -3, -5, -13):
                        raise Reject("unavailable")
                    if ch and (not resume or dispatched) and req["operation"] in (
                        "control",
                        "create",
                        *follow.MUTATIONS,
                        "stop",
                        "steer",
                        "answerQuestion",
                        "resolveApproval",
                        "cancelQuestion",
                    ):
                        ambiguous = True
                finally:
                    if ch:
                        ch.close()
            raise Reject("disconnected")
