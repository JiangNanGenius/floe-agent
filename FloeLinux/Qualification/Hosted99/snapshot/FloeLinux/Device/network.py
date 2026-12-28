# SPDX-License-Identifier: MPL-2.0
"""Directory leases and bounded, volatile QUIC datagram forwarding."""

import base64
import ipaddress
import re
import threading
import time
from collections import defaultdict, deque

import follow
from store import Reject, check, decode, encode, https, member, text
from tasks import Tasks, fields

LIMIT = 720 * 1024


def payload(value, limit=LIMIT):
    raw = base64.b64decode(text(value, 4 * ((limit + 2) // 3)), validate=True)
    check(0 < len(raw) <= limit and base64.b64encode(raw).decode() == value)
    return raw


def envelope(obj, operation=None):
    data = encode(obj)
    check(len(data) <= LIMIT, "tooLarge")
    frame = dict(version=1, remotePayload=base64.b64encode(data).decode())
    if operation:
        frame["operation"] = operation
    return frame


def validate_address(obj, allowed=None):
    addresses = obj["directAddresses"]
    check(isinstance(addresses, list) and len(addresses) <= 16)
    for value in addresses:
        m = re.fullmatch(r"(?:\[([0-9A-Fa-f:._]+)\]|([0-9.]+)):(\d{1,5})", text(value, 96))
        check(m and 0 < int(m[3]) <= 65535)
        ip = ipaddress.ip_address(m[1] or m[2])
        check(ip.version == (6 if m[1] else 4) and not ip.is_multicast and not ip.is_unspecified)
    if "relayURL" in obj:
        relay = https(obj["relayURL"])
        check(allowed is None or relay in allowed, "notShared")
    return obj


def validate_member(obj, allowed):
    validate_address(obj, allowed)
    text(obj["name"], 128)
    check(all(type(obj[key]) is bool for key in ("center", "executor", "forwarder")))
    return obj


class Network:
    def __init__(self, store, relays=(), clock=time.monotonic):
        self.store, self.relays, self.clock = store, relays, clock
        self.lock = threading.Lock()
        self.members = {}
        self.queues = defaultdict(lambda: deque(maxlen=128))
        self.tasks = Tasks(store)

    def purge(self, db, cfg):
        now = self.clock()
        peers = {r["id"]: r for r in db.execute("SELECT * FROM peers")}

        def permitted(key, role, epoch):
            return key in peers and peers[key][role] and epoch == peers[key]["epoch"]

        self.members = {
            key: entry
            for key, entry in self.members.items()
            if cfg["center"] and entry[0] > now and permitted(key, "directory", entry[1])
        }
        for target, queue in list(self.queues.items()):
            valid = [
                item
                for item in queue
                if cfg["forwarder"]
                and item[0] > now
                and permitted(target, "forward", item[1])
                and permitted(item[2]["from"], "forward", item[3])
            ]
            if valid:
                self.queues[target] = deque(valid, maxlen=128)
            else:
                del self.queues[target]
        return peers

    def expire(self):
        with self.lock, self.store.tx() as db:
            self.purge(db, self.store.config(db))

    def handle(self, peer, req):
        op = req["operation"]
        check(type(req["version"]) is int and req["version"] == 2, "unsupportedVersion")
        out = dict(version=2, operation=op)
        with self.lock, self.store.tx() as db:
            cfg = self.store.config(db)
            peers = self.purge(db, cfg)
            p = self.store.peer(db, peer)
            center = cfg["center"] and bool(p["directory"])
            forward = cfg["forwarder"] and bool(p["forward"])
            if op == "roles":
                fields(req, "version operation")
                out.update(
                    center=center,
                    executor=cfg["executor"]
                    and bool(p["remote"] or db.execute("SELECT 1 FROM grants WHERE peer=?", (peer,)).fetchone()),
                    forwarder=forward,
                )
            elif op == "register":
                check(center, "notShared")
                fields(req, "version operation name executor center forwarder directAddresses", "relayURL")
                validate_member(req, self.relays)
                check(peer in self.members or len(self.members) < 128, "busy")
                record = {k: v for k, v in req.items() if k not in ("version", "operation")}
                self.members[peer] = (self.clock() + 60, p["epoch"], dict(record, endpointID=peer))
                out["leaseSeconds"] = 60
            elif op == "members":
                check(center, "notShared")
                fields(req, "version operation")
                out["members"] = [item[2] for key, item in self.members.items() if key != peer]
            elif op == "exchange":
                check(forward, "notShared")
                fields(req, "version operation packets")
                batch = req["packets"]
                check(type(batch) is list and len(batch) <= 32)
                for packet in batch:
                    fields(packet, "to bytes")
                    target = member(packet["to"])
                    check(target != peer and target in peers and peers[target]["forward"], "notShared")
                    payload(packet["bytes"], 2048)
                for packet in batch:
                    target = packet["to"]
                    item = {"from": peer, "bytes": packet["bytes"]}
                    self.queues[target].append((self.clock() + 3, peers[target]["epoch"], item, p["epoch"]))
                q = self.queues[peer]
                out["packets"] = [q.popleft()[2] for _ in range(min(32, len(q)))]
            else:
                raise Reject("unsupportedVersion")
        return out

    def reply(self, peer, raw, negotiated, *, connection_epoch=None):
        try:
            check(0 < len(raw) <= 1048576, "tooLarge")
            req = decode(raw)
            check(type(req["version"]) is int and req["version"] == 1, "unsupportedVersion")
            op = req["operation"]
            with self.store.tx() as db:
                p = self.store.peer(db, peer)
                cfg = self.store.config(db)
            if op == "offers":
                fields(req, "version operation")
                response = dict(
                    version=1, offers=[], remoteControl=bool(cfg["executor"] and p["remote"]), networkVersion=2
                )
                if cfg["executor"]:
                    response["taskVersion"] = 2
                    negotiated.add("deviceTask")
                negotiated.add("deviceNetwork")
                return encode(response)
            check(op == "remoteControl" or op in negotiated, "unsupportedVersion")
            fields(req, "version operation remotePayload")
            inner = decode(payload(req["remotePayload"]))
            status = op == "deviceTask" and inner["operation"] == "followStatus"
            resume = op == "deviceTask" and inner["operation"] == "followControl" and inner.get("action") == "resume"
            if status or resume:
                check(connection_epoch and connection_epoch == p["epoch"], "notShared")
            if op == "deviceNetwork":
                result = self.handle(peer, inner)
            elif resume:
                result = self.tasks.handle(peer, inner, connection_epoch=connection_epoch)
            else:
                result = self.tasks.handle(peer, inner, legacy=op == "remoteControl")
            with self.store.tx() as db:
                current = self.store.peer(db, peer)
                check(current["epoch"] == p["epoch"], "notShared")
                if op == "deviceTask" and inner["operation"] == "directory":
                    check(self.store.config(db)["executor"], "notShared")
                    for project in result["projects"]:
                        self.store.access(db, peer, project["projectID"], project["grantID"])
                if op == "deviceTask" and inner["operation"] != "directory":
                    grant = self.store.access(db, peer, inner["projectID"].upper(), inner["grantID"].upper())
                    if status:
                        # Replace the whole response. A changed or revoked plan must not
                        # inherit the earlier plan, checks, or even its unchanged flag.
                        result = dict(version=2, operation="followStatus", **follow.status_view(db, grant, inner))
                        return encode(envelope(result))
            return encode(envelope(result))
        except Reject as exc:
            return encode(dict(version=1, failure=str(exc)))
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
            return encode(dict(version=1, failure="invalidResponse"))
