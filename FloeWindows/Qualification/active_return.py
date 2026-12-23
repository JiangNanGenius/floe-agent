# SPDX-License-Identifier: MPL-2.0
"""One isolated desktop process, real input handlers, loopback-only provider."""
from pathlib import Path
from http.server import ThreadingHTTPServer
import os
import subprocess
import sys
import tempfile
import threading

from workflow import Model
import office_fixtures


def main():
    app, out = [Path(x).resolve() for x in sys.argv[1:]]
    out.mkdir(parents=True, exist_ok=True)
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as tmp:
        office = Path(tmp) / "Office"
        office_fixtures.build(office)
        original = (office / "Report.docx").read_bytes()
        server.finished = threading.Event()
        server.seen = []
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_IMAGES=str(out),
                   FLOE_TEST_RETURN_PORT=str(server.server_port))
        child = subprocess.Popen([app, "--smoke-test"], env=env, cwd=tmp)
        root = server.root = Path(tmp) / ("FloeSmoke-" + str(child.pid))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            code = child.wait(timeout=80)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
            server.finished.set()
            server.shutdown()
            if (root / "return.log").exists():
                print((root / "return.log").read_text(encoding="utf-8"), end="")
            print("Synthetic prompts", server.seen)
        if (root / "failure.log").exists():
            raise SystemExit((root / "failure.log").read_text(encoding="utf-8"))
        assert code == 0 and (root / "return.log").read_text().endswith("PASS finished\n")
        assert server.seen == ["stop-start", "choices", "local-deny", "local-deny", "choices", "choices"]
        assert not (root / "Studio" / "local-deny.txt").exists()
        assert (office / "Report.docx").read_bytes() == original
        print("PASS exact model calls, original document unchanged, denied file absent")


if __name__ == "__main__":
    main()
