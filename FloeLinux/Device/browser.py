# SPDX-License-Identifier: MPL-2.0
"""Explicit, revocable IPv4 loopback access to the local task projection."""

import os
import secrets
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from store import Reject, check, decode, encode
from workbench import api, preference

PUBLIC = Path(__file__).resolve().parents[1] / "public"
ASSETS = {
    "/index.html": "text/html; charset=utf-8",
    "/app.css": "text/css; charset=utf-8",
    "/app.js": "text/javascript; charset=utf-8",
    "/brand.png": "image/png",
}
CSP = (
    "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; "
    "base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'none'"
)
LIMIT = 96 * 1024


def assets():
    return all((PUBLIC / key[1:]).is_file() and not (PUBLIC / key[1:]).is_symlink() for key in ASSETS)


def has_display_socket():
    runtime = Path(os.getenv("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}")
    return any(Path("/tmp/.X11-unix").glob("X*")) or any(runtime.glob("wayland-*"))


def console_only():
    # Without a working session manager require positive process visibility
    # and no installed session definitions or active display manager.
    if not Path("/proc/1/status").is_file():
        return False
    for base in ("/usr/share", "/usr/local/share"):
        for folder in ("xsessions", "wayland-sessions"):
            if any((Path(base) / folder).glob("*.desktop")):
                return False
    if any(
        Path(p).exists()
        for p in ("/etc/X11/default-display-manager", "/etc/systemd/system/display-manager.service", "/dev/fb0")
    ):
        return False
    for status in Path("/sys/class/drm").glob("card*-*/status"):
        if status.read_text().strip() != "disconnected":
            return False
    for name in Path("/proc").glob("[0-9]*/comm"):
        try:
            if name.read_text().strip() in {
                "X",
                "Xorg",
                "Xwayland",
                "weston",
                "sway",
                "gnome-shell",
                "kwin_wayland",
                "Xvfb",
                "wayfire",
                "Hyprland",
            }:
                return False
        except FileNotFoundError:
            continue
    return True


def display_mode():
    if sys.platform != "linux":
        return "unknown"
    if any(os.getenv(k) for k in ("DISPLAY", "WAYLAND_DISPLAY", "MIR_SOCKET")):
        return "graphical"
    if os.getenv("XDG_SESSION_TYPE", "tty") not in ("tty", "unspecified"):
        return "graphical"

    def sessions(*argv):
        return subprocess.check_output(
            ["/usr/bin/loginctl", *argv], timeout=2, text=True, stderr=subprocess.DEVNULL
        )

    try:
        if has_display_socket():
            return "graphical"
        try:
            rows = sessions("list-sessions", "--no-pager", "--no-legend").splitlines()
        except (FileNotFoundError, subprocess.CalledProcessError):
            return "headless" if console_only() else "unknown"
        if len(rows) > 32:
            return "unknown"
        for line in rows:
            item = line.split()
            if not item:
                return "unknown"
            kind = sessions("show-session", item[0], "-p", "Type", "--value").strip()
            if kind in ("x11", "wayland", "mir"):
                return "graphical"
            if kind != "tty":
                return "unknown"
        return "headless"
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return "unknown"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def setup(self):
        self.request.settimeout(4)
        super().setup()

    def respond(self, status, body, mime="application/json; charset=utf-8"):
        if not isinstance(body, bytes):
            body = encode(body)
        self.close_connection = True
        self.send_response_only(status)
        for k, v in (
            ("Content-Type", mime),
            ("Content-Length", str(len(body))),
            ("Cache-Control", "no-store"),
            ("Connection", "close"),
            ("Referrer-Policy", "no-referrer"),
            ("X-Content-Type-Options", "nosniff"),
            ("Content-Security-Policy", CSP),
            ("Cross-Origin-Resource-Policy", "same-origin"),
        ):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def send_error(self, code, *args):
        self.respond(code, dict(error="Invalid request"))

    def process(self):
        host = f"127.0.0.1:{self.server.server_port}"
        h = self.headers
        check(h.get_all("Host") == [host] and h.get_all("Origin", []) in ([], ["http://" + host]), "notShared")
        check(h.get("Sec-Fetch-Site", "none") in ("none", "same-origin"), "notShared")
        check("Transfer-Encoding" not in h and len(h.get_all("Content-Length", [])) <= 1)
        check(self.requestline.split()[1] == self.path and len(self.path) <= 128, "notFound")
        path = "/index.html" if self.path == "/" else self.path
        body = {}
        if self.command == "POST":
            check(len(h.get_all("Content-Type", [])) == 1 and h.get_content_type() == "application/json", "media")
            size = int(h.get("Content-Length", "0"))
            check(0 < size <= LIMIT, "tooLarge")
            raw = self.rfile.read(size)
            check(len(raw) == size)
            body = decode(raw)
        else:
            check(h.get("Content-Length", "0") == "0")
            if path in ASSETS:
                return self.respond(200, (PUBLIC / path[1:]).read_bytes(), ASSETS[path])
        with self.server.lock:
            check(self.server.active, "unauthorized")
            if path == "/api/pair" and self.command == "POST":
                check(set(body) == {"ticket"} and isinstance(body["ticket"], str))
                result = self.server.pair(body["ticket"])
            else:
                auth = h.get_all("Authorization", [])
                check(len(auth) == 1 and auth[0].startswith("Bearer "), "unauthorized")
                check(self.server.sessions.get(auth[0][7:], 0) > time.monotonic(), "unauthorized")
                result = api(self.server.store, self.command, path, body)
        self.respond(200, result)

    def handle_api(self):
        try:
            self.process()
        except Reject as e:
            code = {
                "notShared": 403,
                "unauthorized": 401,
                "conflict": 409,
                "busy": 429,
                "notFound": 404,
                "media": 415,
                "tooLarge": 413,
                "unavailable": 503,
            }.get(str(e), 400)
            self.respond(
                code,
                dict(
                    error={401: "Pair again", 403: "Access denied", 409: "Operation conflict"}.get(
                        code, "Request rejected"
                    )
                ),
            )
        except (ValueError, TypeError, KeyError, RecursionError):
            self.respond(400, dict(error="Invalid request"))
        except OSError:
            pass
        except Exception:
            self.respond(503, dict(error="Service unavailable"))

    do_GET = do_POST = handle_api


class Server(ThreadingHTTPServer):
    allow_reuse_address = False

    def __init__(self, store):
        self.lock = threading.Lock()
        self.slots = threading.BoundedSemaphore(12)
        self.active = True
        self.sessions = {}
        self.tickets = {}
        self.store = store
        super().__init__(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.serve_forever, args=(0.05,), daemon=True)
        self.thread.start()

    def process_request(self, request, address):
        if not self.slots.acquire(False):
            self.shutdown_request(request)
            return
        super().process_request(request, address)

    def process_request_thread(self, *args):
        try:
            super().process_request_thread(*args)
        finally:
            self.slots.release()

    def handle_error(self, *args):
        pass

    def issue(self):
        with self.lock:
            ticket = secrets.token_urlsafe(32)
            self.tickets = {ticket: time.monotonic() + 90}
            return ticket

    def pair(self, ticket):
        now = time.monotonic()
        check(self.tickets.pop(ticket, 0) > now, "unauthorized")
        self.sessions = {k: v for k, v in self.sessions.items() if v > now}
        if len(self.sessions) >= 16:
            self.sessions.pop(next(iter(self.sessions)))
        token = secrets.token_urlsafe(32)
        self.sessions[token] = now + 1800
        return dict(token=token)

    def close(self):
        with self.lock:
            self.active = False
            self.sessions.clear()
            self.tickets.clear()
        self.shutdown()
        self.server_close()
        self.thread.join()


class Browser:
    def __init__(self, store):
        self.store = store
        self.lock = threading.Lock()
        self.server = None
        self.closed = False
        self.available = assets()
        self.mode = "auto"
        self.display = "unknown"
        if self.available:
            self.status("apply")

    def status(self, mode):
        with self.lock:
            check(not self.closed, "unavailable")
            if mode in ("apply", "on", "off", "auto"):
                with self.store.tx() as db:
                    self.mode = preference(db, None if mode == "apply" else mode)
                if self.mode == "auto":
                    self.display = display_mode()
                enabled = self.available and (
                    self.mode == "on" or self.mode == "auto" and self.display == "headless"
                )
                if enabled and not self.server:
                    try:
                        self.server = Server(self.store)
                    except OSError:
                        pass
                elif not enabled and self.server:
                    self.server.close()
                    self.server = None
            result = dict(online=True, available=self.available, enabled=bool(self.server), preference=self.mode)
            if self.mode == "auto" and self.display == "unknown":
                result["notice"] = (
                    "Cannot determine display status. Use device web on / 无法确认显示环境，请用 device web on 手动开启"
                )
            if self.server:
                result["port"] = self.server.server_port
            if mode == "pair":
                check(self.server, "unavailable")
                result["ticket"] = self.server.issue()
            return result

    def close(self):
        with self.lock:
            self.closed = True
            if self.server:
                self.server.close()
