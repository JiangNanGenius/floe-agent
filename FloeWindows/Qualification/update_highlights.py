# SPDX-License-Identifier: MPL-2.0
"""Run the Debug app with a disposable update verification library and loopback feed."""
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import uuid
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def b64(data):
    return base64.b64encode(data).decode("ascii")


def run(app, out, work):
    out.mkdir(parents=True, exist_ok=True)
    identity = dict(identity="Floe.Agent", channel="preview", arch="x64")
    key = Ed25519PrivateKey.generate()
    pin = b64(key.public_key().public_bytes_raw())
    # As in ota.py, embed a one-use test pin only in a fresh copy.
    library = work / "Updates"
    shutil.copytree(Path(__file__).resolve().parents[1] / "Updates", library,
                    ignore=shutil.ignore_patterns("bin", "obj", "public.key", "__pycache__"))
    (library / "public.key").write_text(pin+"\n", encoding="ascii")
    subprocess.run(["dotnet", "build", "Updates.csproj", "-m:1", "--disable-build-servers",
                    "-p:UseSharedCompilation=false", "-p:NuGetAudit=false",
                    "-p:RestoreSources="+os.environ["NUGET_PACKAGES"]], cwd=library, check=True)
    bundle = work / "app"
    shutil.copytree(app.parent, bundle)
    dll = "Floe.Windows.Updates.dll"
    shutil.copy2(library / "bin/Debug/net10.0" / dll, bundle / dll)
    print("QA library SHA-256", hashlib.sha256((bundle/dll).read_bytes()).hexdigest())
    profile = uuid.uuid4().hex
    root = work / ("FloeSmoke-"+profile)
    previous = root / "fixture/versions/1.0.0+1"
    previous.mkdir(parents=True)
    (previous/"FloeAgent.exe").touch()
    (previous/".floe-install.json").write_text(json.dumps(dict(
        **identity, version="1.0.0", build=1, entryPoint="FloeAgent.exe")))
    requests = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            requests.append(self.path)
            if self.path != "/preview.json" or len(requests)>len(feeds):
                self.send_error(404)
                return
            body = feeds[len(requests)-1]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        def release(n, notes=None):
            artifact = dict(name="fixture.zip", url=f"http://127.0.0.1:{server.server_port}/fixture.zip",
                            size=1, sha256="0"*64)
            row = dict(version=f"1.{n-1}.0", build=n, artifacts=dict(payload=artifact))
            if notes is not None:
                row["notes"] = notes
            return row

        def signed(*rows, tamper=False):
            data = json.dumps(dict(**identity, schema=1, releases=rows)).encode()
            signature = key.sign(data)
            if tamper:
                data = data.replace(b"before", b"after")
            return json.dumps(dict(signed=b64(data), signature=dict(
                alg="Ed25519", keyId="fixture", publicKey=pin, sig=b64(signature)))).encode()

        zh = "按正文找任务\r\n• 在任务中心搜索聊天内容，点结果就能回到原消息。\n• 在检查器里查看进度和文件变更。"
        en = ("Find a task by its conversation\n• Search for a phrase in Task Center to jump to the message.\n"
              "• Check progress and file changes from the same task.\n\n<b>https://example.invalid/</b>\u202e\n"
              + "".join(f"Line {i} of the long plain text sample.\n" for i in range(300)) + "omitted")
        feeds = [signed(release(3, zh), release(2, "older")), signed(release(4, en)),
                 signed(release(5)), b'{"signed":""}', signed(release(6, "before"), tamper=True),
                 signed(release(1, "old"))]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            env = dict(os.environ, TMPDIR=str(work), TMP=str(work), TEMP=str(work),
                       FLOE_TEST_DRAFT_ID=profile, FLOE_TEST_IMAGES=str(out),
                       FLOE_TEST_UPDATE_PORT=str(server.server_port))
            child = subprocess.run([bundle/app.name, "--smoke-test"], env=env, cwd=work, timeout=70)
            if (root/"failure.log").exists():
                raise SystemExit((root/"failure.log").read_text())
            assert child.returncode == 0
            assert requests == ["/preview.json"]*len(feeds)
            assert not (root/"fixture/updates").exists()
            print("PASS six loopback checks, no payload requested and no update staged")
        finally:
            server.shutdown()
            if (root/"updates.log").is_file():
                print((root/"updates.log").read_text(), end="")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        run(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(temp))
