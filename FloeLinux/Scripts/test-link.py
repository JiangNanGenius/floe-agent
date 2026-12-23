#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Private loopback QUIC lab. Separate daemon processes, no external network required."""

import argparse
import base64
import os
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Device"))
from host import code, query
from store import Store, decode, endpoint, uid


def wait_until(fn, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if fn():
            return
        time.sleep(0.15)
    raise TimeoutError()


class Node:
    def __init__(self, folder, label, bundle, stack, center=False):
        self.root = folder / label
        self.cli = [sys.executable, "-IB", str(bundle / "Device/device.py"), "--state-root", str(self.root)]
        self.store = Store(self.root, True)
        with self.store.tx() as db:
            self.store.update(db, center=center, forwarder=center, name=label)
        self.proc = None
        stack.callback(self.stop)
        self.start()

    def start(self):
        self.proc = subprocess.Popen([*self.cli, "serve", "--loopback"], stdout=subprocess.DEVNULL)
        wait_until(lambda: (self.root / "control.sock").is_socket() or self.proc.poll() is not None)
        assert self.proc.poll() is None
        self.addr = decode(base64.b64decode(query(self.store, action="ticket")["ticket"][12:]))["address"]
        self.id = endpoint(self.addr["endpointID"])
        assert self.addr["directAddresses"][0].startswith("127.0.0.1:")

    def stop(self):
        if self.proc:
            self.proc.terminate()
            self.proc.wait(timeout=20)
            self.proc = None

    def pair(self, other, directory=False, no_direct=False):
        addr = dict(other.addr)
        if no_direct:
            addr["directAddresses"] = []
        subprocess.run(
            [*self.cli, "pair", "--peer", other.id],
            input=code(addr).encode(),
            stdout=subprocess.DEVNULL,
            check=True,
            timeout=6,
        )
        self.allow(other, True, directory)

    def allow(self, other, yes, directory=False):
        with self.store.tx() as db:
            db.execute(
                "UPDATE peers SET forward=?,directory=?,epoch=? WHERE id=?", (yes, directory, uid(), other.id)
            )

    def centers(self, p, b):
        with self.store.tx() as db:
            self.store.update(db, primary=p.id, backup=b.id)

    def channels(self):
        return query(self.store, action="members")["centers"]

    def roles(self, other):
        return query(
            self.store,
            action="request",
            peer=other.id,
            operation="deviceNetwork",
            request=dict(version=2, operation="roles"),
        )


def run(bundle, rounds):
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        folder = Path(tmp).resolve()
        p, b = [Node(folder, label, bundle, stack, True) for label in ("primary", "backup")]
        a, c = [Node(folder, label, bundle, stack) for label in ("left", "right")]
        a.pair(c)
        c.pair(a)
        assert a.roles(c)["executor"] is False
        print("PASS direct QUIC", flush=True)
        for center in (p, b):
            for node in (a, c):
                center.pair(node, True)
                node.pair(center)
        a.centers(p, b)
        c.centers(p, b)
        time.sleep(3)
        wait_until(lambda: len(a.channels()) == 2 and all(x["forwarding"] for x in a.channels() + c.channels()))
        wait_until(lambda: any(x["members"] for x in a.channels() + c.channels()), 28)
        print("PASS directory and two centers", flush=True)
        # Remove every direct hint and directory grant. Keep only the paired
        # public key, and force a fresh authenticated inner QUIC session.
        for center in (p, b):
            for node in (a, c):
                center.allow(node, True, False)
        for node, peer in ((a, c), (c, a)):
            node.stop()
            node.pair(peer, no_direct=True)
            node.start()
        wait_until(lambda: all(x["forwarding"] and not x["members"] for x in a.channels() + c.channels()))
        assert a.roles(c)["executor"] is False
        print("PASS inner QUIC via exchange", flush=True)
        timings = []
        for i in range(rounds):
            dead, live = (p, b) if i % 2 == 0 else (b, p)
            for n in (a, c):
                live.allow(n, True)
            idx = 1 if i % 2 == 0 else 0
            wait_until(lambda: a.channels()[idx]["forwarding"] and c.channels()[idx]["forwarding"])
            start = time.monotonic()
            for n in (a, c):
                dead.allow(n, False)
            # Break an actual authenticated connection. The executor's key
            # stays unchanged, and no host or model state is copied.
            c.stop()
            c.start()
            wait_until(lambda: c.channels()[idx]["forwarding"])
            assert a.roles(c)["executor"] is False
            elapsed = time.monotonic() - start
            print("round", i + 1, "seconds", round(elapsed, 3), flush=True)
            timings.append(elapsed)
        if timings:
            assert len(timings) == rounds and max(timings) < 15
            print("PASS failover", rounds, "max", round(max(timings), 3), flush=True)


if __name__ == "__main__":
    os.umask(0o077)
    p = argparse.ArgumentParser()
    p.add_argument("bundle", type=Path)
    p.add_argument("--rounds", type=int, default=0)
    args = p.parse_args()
    run(args.bundle.resolve(), args.rounds)
