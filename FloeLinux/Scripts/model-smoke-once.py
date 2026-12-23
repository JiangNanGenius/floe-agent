#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""One disposable Linux provider check. Supply one credential on a pipe, never argv."""
import argparse
import os
from pathlib import Path
import resource
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


def interrupt(signum, frame):
    raise InterruptedError


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--endpoint", required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--api", choices=["openai", "anthropic"], default="openai")
    parser.add_argument("--timeout", type=int, default=45)
    args = parser.parse_args()
    url = urlsplit(args.endpoint)
    if (not url.hostname or url.username is not None or url.password is not None or url.query or url.fragment
            or not (url.scheme == "https" or (url.scheme == "http" and url.hostname in ("127.0.0.1", "::1")))):
        parser.error("use a trusted HTTPS endpoint or a loopback fixture, without URL credentials or query")
    if not 1 <= args.timeout <= 120 or not stat.S_ISFIFO(os.fstat(sys.stdin.fileno()).st_mode) or "FLOE_API_KEY" in os.environ:
        parser.error("use piped stdin, no inherited FLOE_API_KEY and a timeout of 1 to 120 seconds")
    if os.geteuid() == 0:
        parser.error("run as an unprivileged user")
    if not any(line.split()[1:3] == ["/dev/shm", "tmpfs"] for line in Path("/proc/mounts").read_text().splitlines()):
        parser.error("a private tmpfs mount at /dev/shm is required")
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.umask(0o077)
    binary = str(args.binary.resolve(strict=True))
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGALRM):
        signal.signal(sig, interrupt)
    child = None
    root = Path(tempfile.mkdtemp(dir="/dev/shm", prefix="floe-once-"))
    code = 1
    try:
        state, workspace = root / "state", root / "workspace"
        state.mkdir(mode=0o700)
        workspace.mkdir(mode=0o700)
        signal.alarm(15)
        key = sys.stdin.buffer.readline(8194).rstrip(b"\r\n")
        signal.alarm(0)
        if not key or len(key) > 8192 or any(c < 33 or c > 126 for c in key):
            raise ValueError
        cmd = [binary, "chat", "--mode", "execution", "--state-root", str(state),
               "--workspace", str(workspace), "--owner", "provider-check",
               "--api", args.api, "--endpoint", args.endpoint, "--model", args.model,
               "--timeout", str(args.timeout), "--prompt", "Reply with OK."]
        # Do not pass a key to the SSH client, Docker configuration, or command line.
        # Even an endpoint that echoes its request cannot write to our stdout/logs.
        child = subprocess.Popen(cmd, cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, start_new_session=True,
                                 env={"PATH": "/usr/bin:/bin", "HOME": str(root), "TMPDIR": str(root),
                                      "LANG": "C.UTF-8", "FLOE_API_KEY": key.decode("ascii")})
        del key
        code = child.wait(timeout=args.timeout + 10)
    except (InterruptedError, subprocess.TimeoutExpired):
        code = 124
    except (OSError, ValueError):
        code = 2
    finally:
        signal.alarm(0)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        if child is not None and child.poll() is None:
            child.kill()
            child.wait()
        shutil.rmtree(root)
        if os.path.lexists(root):
            raise RuntimeError("temporary provider state still exists")
    print(f"provider exit={code} temporary state removed")
    return code if code >= 0 else 1


if __name__ == "__main__":
    sys.exit(main())
