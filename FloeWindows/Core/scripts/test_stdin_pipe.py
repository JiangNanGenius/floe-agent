#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Run with an actual FloeCoreHost executable. Never emit arbitrary wire content."""

import json, queue, subprocess, sys, threading, uuid

with subprocess.Popen([sys.argv[1]], stdin=-1, stdout=-1, stderr=-1) as p:
    try:
        received = queue.Queue()

        def drain():
            for line in p.stdout:
                received.put(line)

        threading.Thread(target=drain, daemon=True).start()
        marker = uuid.uuid4().hex.encode()
        for part in (b"\nmalformed-" + marker[:8], marker[8:] + b"\n{}\n"):
            p.stdin.write(part)
            p.stdin.flush()
        for _ in range(2):
            data = received.get(timeout=4)
            assert marker not in data
            reply = json.loads(data)
            assert reply == dict(id="", text="malformed operation", v=1, event="error")
        assert p.poll() is None
        print("PASS two responses before EOF, blank and split lines, no input reflected")
        p.stdin.close()
        assert p.wait(timeout=5) == 0
        diag = p.stderr.read()
        assert marker not in diag and b"stdin closed" in diag
        assert received.empty()
        print("PASS clean EOF")
    finally:
        if p.poll() is None:
            p.kill()
