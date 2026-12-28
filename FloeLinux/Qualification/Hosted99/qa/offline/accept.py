"""One authorised offline Debian 12 pass. Only the existing namespace supervisor runs as root."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parents[1]
LOCK = "c314ee064c0397ccfd58ae0ba3bf7438efa77d0ead810d7900ebb11a8f565900"
GROUPS = ("core65", "copy19", "return3", "picker1", "save3", "reply8")


def required(ok):
    if not ok:
        raise SystemExit("STOP acceptance precondition")


def trusted(path):
    required(path.resolve(strict=True) == path and path.is_file())
    required(path.stat().st_uid == 0 and not path.stat().st_mode & 0o6022)
    required(os.statvfs(path).f_flag & os.ST_RDONLY)
    return path.read_bytes()


def main():
    required(__debug__ and sys.dont_write_bytecode and sys.flags.isolated)
    required(sys.platform == "linux" and os.uname().machine == "x86_64" and os.geteuid() == 0)
    required(sys.version_info[:2] == (3, 11) and Path(sys.executable) == Path("/usr/bin/python3"))
    required(os.environ.get("FLOE_DISPOSABLE_QA") == "1" and not os.environ.get("SSH_AUTH_SOCK"))
    required(HERE == Path("/suite/qa") and os.statvfs(HERE).f_flag & os.ST_RDONLY)
    required(len(sys.argv) == 2 and sys.argv[1] in GROUPS)
    folder = HERE / sys.argv[1]
    data = trusted(HERE / "accept.sha256")
    required(hashlib.sha256(data).hexdigest() == LOCK)
    rows = data.decode("ascii").splitlines()
    expected = {line[66:]: line[:64] for line in rows}
    actual = {str(p.relative_to(HERE)) for sub in (*GROUPS, "fixtures")
              for p in (HERE/sub).rglob("*") if p.is_symlink() or not p.is_dir()}
    required(len(rows) == len(expected) == 95 and set(expected) == actual)
    for name, digest in expected.items():
        required(hashlib.sha256(trusted(HERE/name)).hexdigest() == digest)
    sys.path.insert(0, str(folder))
    import channel
    required(Path(channel.__file__) == folder / "channel.py")
    script, prepared = channel.prepare(HERE.parent / "src")
    guardian = folder / "guardian.py"
    required(script == trusted(guardian))
    with subprocess.Popen(["/usr/bin/python3", "-IB", str(guardian)], cwd="/",
                          env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C", "HOME": "/"},
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          close_fds=True, bufsize=0) as session:
        channel.consume(session, prepared, lambda parts: print("BOUND_ROOT", *parts, flush=True),
                        lambda line: print(line, flush=True))
        required(session.returncode == 0)
    print("VERIFIED", folder.name, flush=True)


if __name__ == "__main__":
    main()
