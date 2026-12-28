"""Authorized isolated Linux QA only. Never accepts a live state root or installs anything.
Usage: python3 -IB cloud-upgrade.py DESKTOP CLI /path/to/FloeLinux/Scripts VETTED_OLD_BUNDLE
Use the verified extracted archives only. Run in an offline, non-root disposable account.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path
from types import SimpleNamespace

if (not __debug__ or not sys.flags.isolated or not sys.dont_write_bytecode or
        sys.platform != "linux" or os.uname().machine != "x86_64" or not os.geteuid() or
        os.environ.get("FLOE_DISPOSABLE_QA") != "1" or len(sys.argv) != 5):
    raise SystemExit("Requires an isolated, authorized x86_64 Linux QA session")
os.umask(0o077)
base = Path.cwd()
assert base.stat().st_uid == os.geteuid() and stat.S_IMODE(base.stat().st_mode) == 0o700
assert not any(base.iterdir())
desktop, cli, scripts, *prior = (Path(p).resolve(strict=True) for p in sys.argv[1:])
old_bundle, = prior
assert old_bundle.name in ("floe-linux-desktop-1.1.3-x86_64", "floe-linux-cli-1.1.3-x86_64")
assert (old_bundle/"Device").is_dir() == ("-desktop-" in old_bundle.name)
for kind, p in (("desktop", desktop), ("cli", cli)):
    assert p.name == f"floe-linux-{kind}-1.1.4-x86_64"
    assert (p / "Device").exists() == (kind == "desktop")
    assert (p / "FloeCoreHost").exists() == (kind == "desktop")
os.environ.clear()
os.environ.update(HOME=str(base), TMPDIR=str(base), PATH="/usr/bin:/bin", LANG="C.UTF-8")
assert (desktop / "floe-linux-core").read_bytes() == (cli / "floe-linux").read_bytes()

def invoke(bundle, *args, rc=0):
    p = subprocess.run([str(bundle / "floe-linux"), *args], stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=15, close_fds=True)
    if p.returncode != rc:
        raise RuntimeError("unexpected result for " + args[0])
    return p.stdout

def modes(root):
    work = root / "sample"
    work.mkdir()
    (work / "empty").mkdir()
    f = work / "file.txt"
    f.write_bytes(b"abc")
    prohibited = root / "not-created"
    reference = None
    for p in [*prior, desktop, cli]:
        expected = "1.1.3" if p in prior else "1.1.4"
        assert invoke(p, "--version").decode().strip() == expected
        probe = json.loads(invoke(p, "probe", "--mode", "bridge"))
        assert probe == dict(mode="bridge", capabilities=["probe", "bridge.digest"], hostVersion=expected)
        args = ("bridge", "digest", "--mode", "bridge", "--input")
        actual = [json.loads(invoke(p, *args, str(path))) for path in (f, work)]
        assert actual[0]["sha256"] == hashlib.sha256(b"abc").hexdigest()
        assert actual[1]["entries"] == 1 and actual[1]["manifestVersion"] == 2
        if reference is not None:
            assert actual == reference
        reference = actual
        invoke(p, *args, str(work), "--state-root", str(prohibited), rc=2)
        invoke(p, "task", "run", "--mode", "bridge", "--summary", rc=3)
        assert not prohibited.exists()
    flags = ("--mode", "execution", "--state-root", str(root / "execution"))
    old = prior[0] if prior else cli
    invoke(old, "task", "init", *flags)
    invoke(old, "task", "run", *flags, "--owner", "fixture", "--workspace", str(work), "--summary")
    before = json.loads(invoke(old, "task", "list", *flags))
    assert len(before) == 1
    for p in desktop, cli:
        assert json.loads(invoke(p, "task", "list", *flags)) == before
    print("PASS bridge and execution modes. Prior version present:", bool(prior), flush=True)

def service(root):
    if not prior:
        print("NOT CHECKED: 1.1.3 device upgrade and rollback require a verified legacy bundle")
        return
    old, = prior
    assert (old / "Device/device.py").is_file()
    sys.argv[1] = str(old)
    spec = importlib.util.spec_from_file_location("flow", scripts / "test-flow.py")
    flow = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(flow)

    class Endpoint(flow.Client):
        def shutdown(self):
            if hasattr(self, "service") and self.service.poll() is None:
                super().shutdown()
            assert not (self.root / "control.sock").exists()

        def switch(self, bundle):
            assert self.service.poll() is not None
            self.cmd[0] = str(bundle / "floe-linux")
            self.start()  # same root, no init, pair, configure or grant

    state, project = root / "device", root / "work"
    project.mkdir()
    (project / "plan.txt").write_bytes(b"synthetic")
    seed = SimpleNamespace(server_port=1)
    with ExitStack() as exits:
        sender = Endpoint(root / "peer", seed, exits)
        host = Endpoint(state, seed, exits, True)
        for a, b in ((sender, host), (host, sender)):
            a.run("pair", "--peer", b.id, data=b.ticket)
        host.run("grant", "--peer", sender.id, "--project", flow.uid(), "--workspace",
                 str(project), "--name", "Fixture", "--files")
        sender.shutdown()
        local = root / "local"
        local.mkdir()
        (local / "note.txt").write_bytes(b"local attachment")
        local_id = host.run("ui-grant", "--project", flow.uid(), "--workspace", str(local),
                            "--name", "Private", "--files")["grantID"]

        # Use each version's own reader. Seed a draft only on the original disposable install.
        def draft_check(seed=False):
            code = """
import hashlib, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]) / "Device"))
from store import Store, uid, encode
from host import query
from workbench import draft
store, grant = Store(Path(sys.argv[2])), sys.argv[3]
meta = query(store, action="compose", mode="attach", projectID=grant, path="note.txt")
if sys.argv[4] == "seed":
    blank = draft(store, grant, None)
    assert not blank["content"] and not blank["files"]
    draft(store, grant, None, dict(blank, content="Keep this", cursor=2, anchor=7,
                                   operationID=uid(), files=[meta]))
row = draft(store, grant, None)
assert (row["content"], row["cursor"], row["anchor"], row["files"]) == ("Keep this", 2, 7, [meta])
print(hashlib.sha256(encode(row)).hexdigest())
"""
            child = subprocess.run([sys.executable, "-IB", "-c", code, str(Path(host.cmd[0]).parent),
                                    str(state), local_id, "seed" if seed else "check"],
                                   capture_output=True, stdin=subprocess.DEVNULL, timeout=40)
            if child.returncode or len(child.stdout.strip()) != 64:
                raise RuntimeError("synthetic draft or attachment did not round-trip")
            return child.stdout

        saved = draft_check(True)

        def snapshot():
            assert host.run("status")["online"]
            probe = host.run("diagnose")
            assert probe["integrity"] == "ok"
            rights = host.run("list")
            peer, = rights["peers"]
            rights["grants"].sort(key=lambda g: g["grantID"])
            assert len(rights["grants"]) == 2
            grant, = [g for g in rights["grants"] if g["peer"] == sender.id]
            owned, = [g for g in rights["grants"] if g["peer"] == "workbench"]
            assert owned["grantID"] == local_id and owned["files"] and not owned["shell"]
            assert draft_check() == saved
            assert not any(peer[key] for key in ("remote", "directory", "forward"))
            assert grant["files"] and not grant["shell"] and grant["peer"] == peer["id"] == sender.id
            with (state / "service.lock").open("rb") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    pass
                else:
                    raise RuntimeError("service lock not held")
            return host.id, rights, probe["config"], host.run("tasks")
        previous = snapshot()
        host.shutdown()
        backup = root / "offline"
        state.rename(backup)
        assert not any(p.is_symlink() or not (p.is_file() or p.is_dir()) for p in backup.rglob("*"))
        shutil.copytree(backup, state)
        host.switch(desktop)
        assert snapshot() == previous
        host.shutdown()
        state.rename(root / "kept-new")
        backup.rename(state)
        host.switch(old)
        assert snapshot() == previous
        host.shutdown()
        assert (project / "plan.txt").read_bytes() == b"synthetic"
        print("PASS synthetic 1.1.3 -> 1.1.4 -> 1.1.3, same endpoint, grants, draft selection and attachment, single owner")

# Remove the private fixture only after successful shutdown. On error the operator first
# verifies process exit and then retires this dedicated root, retaining sanitized evidence.
tmp = Path(tempfile.mkdtemp(dir=base))
modes(tmp)
service(tmp)
shutil.rmtree(tmp)
