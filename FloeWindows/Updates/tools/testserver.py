#!/usr/bin/env python3
"""Loopback fixture server for the offline updater tests.

Serves files from a directory over http://127.0.0.1 with an explicit redirect
route so the updater's redirect validation is exercised offline.

Routes:
  GET /<path>            -> file from --root (404 when missing)
  GET /redirect/<path>   -> 302 Location: /<path>

Nothing sensitive is logged; access lines go to stderr.

Usage:
  python3 testserver.py --root <dir> --port <port>
"""

import argparse
import functools
import http.server
import sys


def make_handler(root: str):
    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=root, **kwargs)

        def do_GET(self):  # noqa: N802 (stdlib naming)
            if self.path.startswith("/redirect/"):
                target = "/" + self.path[len("/redirect/"):]
                self.send_response(302)
                self.send_header("Location", target)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            super().do_GET()

        def log_message(self, fmt, *args):  # noqa: A002 (stdlib signature)
            sys.stderr.write("testserver: %s\n" % (fmt % args,))

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True)
    parser.add_argument("--port", required=True, type=int)
    args = parser.parse_args()

    handler = functools.partial(make_handler(args.root))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), handler)
    sys.stderr.write(f"testserver: serving {args.root} on 127.0.0.1:{args.port}\n")
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
