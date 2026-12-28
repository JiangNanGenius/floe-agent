"""No setup or authentication. Only a previously approved, dedicated binary process."""
import hashlib, os, re, select, subprocess, sys, time
from pathlib import Path
HERE=Path(__file__).resolve().parent
STATIC=HERE
WIRE=HERE.parent/"fixtures"

def checked(f,h):
    p=f.absolute()
    assert p.is_file() and not p.is_symlink()
    data=p.read_bytes()
    assert hashlib.sha256(data).hexdigest()==h
    return data

def prepare(repo):
    assert __debug__ and (sys.platform=="linux" and os.uname().machine=="x86_64" and os.geteuid()==0 and os.environ.get("FLOE_DISPOSABLE_QA")=="1" and os.statvfs(HERE).f_flag & os.ST_RDONLY) and sys.flags.isolated and sys.dont_write_bytecode
    script=checked(HERE/"guardian.py","dd962dc04cbf57c1e84b5ea3e53487ca0425d2ec4a09761a62acb06e7c66ba0b")
    origin=checked(HERE/"origin.tsv","561b42f57bf14226442f481c9f0fa0660e90dfb7a30695ddfd0c7f4ff5ff7a0d")
    rows=[x.split("\t") for x in origin.decode("ascii").splitlines()]
    lock=checked(HERE/"boot.lock","0969d7fe9a10596e3ebaba12222ee247cfc4e2949021d00a6435dfbf235011a3")
    assert lock==b"".join(("\t".join(x[:3])+"\n").encode() for x in rows) and lock in script
    data=[checked(HERE/f,h) for h,n,name,f in rows]
    assert len(rows)==13 and sum(map(len,data))==45069 and all(int(r[1])==len(f) for r,f in zip(rows,data))
    checked(STATIC/"select_source.py","2a836c5416194fe187d778f3921e7036a1d1f3e8cd9d3648975508536e7a625a")
    checked(WIRE/"wire.py","b63b198414d0751d46af8c48ea95fa009ed2ef6fba3b8a12e2794359a241f3b8")
    assert not {"select_source","wire"}.intersection(sys.modules)
    sys.path[:0]=[str(STATIC),str(WIRE)]
    import select_source,wire
    assert Path(select_source.__file__)==STATIC/"select_source.py" and Path(wire.__file__)==WIRE/"wire.py"
    payload=select_source.take(repo)
    assert len(payload)==100 and sum(map(len,payload))==1704058
    return script,(b"".join(data),b"".join(payload),wire.Pipe)

def consume(session,prepared,record_root,report):
    """Only use the local guardian pipes. Unbuffered fds; callbacks must not block."""
    boot,payload,pipe_type=prepared
    tx,rx,err=session.stdin,session.stdout,session.stderr
    receipt=[]
    state=["GATE_OK","PROBE_OK","INPUT_OK","DONE"]
    clean=bound=bad=closed=False
    pending=b""
    def observe():
        nonlocal pending,clean,bound,bad,closed
        while not closed and select.select([err],[],[],0)[0]:
            chunk=os.read(err.fileno(),4096)
            if not chunk:
                closed=True
                if pending:bad=True
                break
            pending+=chunk
            assert len(pending)<8192
            while b"\n" in pending:
                line,pending=pending.split(b"\n",1)
                msg=line.decode("ascii",errors="replace")
                if re.fullmatch(r"BOUND_ROOT floe-dc-unit-[a-z0-9_]{8} [0-9]+ [0-9]+",msg) and not bound:
                    bound=True
                    record_root(msg.split()[1:])
                    continue
                if bound and not clean and state and msg==state[0]:
                    state.pop(0)
                elif bound and not clean and re.fullmatch(r"CLEAN root=absent refs=0 mounts=0 workers=0 freeKiB=[0-9]+",msg):
                    clean=True
                elif re.fullmatch(r"(CLEAN_PENDING|(?:FAULT|INCOMPLETE|STOP|FIRST) [ -~]{1,800})",msg):
                    bad=True
                elif not (bound and not clean and re.fullmatch(
                     r"(SYSROOT|CHUNK|TRACE|UNIT|GATE|PASS|MODULE|ORIGIN|MANIFEST) [a-zA-Z0-9_./= -]{1,255}",msg)):
                    bad=True
                    report("UNEXPECTED_CONTROL")
                    continue
                report(msg)
                receipt.append(msg)
                assert len(receipt)<100
    def check():
        observe()
        assert not bad
    def wait_for(predicate,seconds):
        until=time.monotonic()+seconds
        while not predicate():
            check()
            assert time.monotonic()<until
            if not predicate():time.sleep(.05)
    def ready():
        return bool(select.select([rx],[],[],0)[0])
    try:
        assert session.poll() is None and not err.isatty()
        wire=pipe_type(rx.fileno(),tx.fileno(),check)
        wire.write(boot)
        wait_for(ready,410)
        assert wire.read(6)==b"READY\n"
        wait_for(lambda:"PROBE_OK" in receipt,5)
        assert len(state)==2 and sum(x.startswith("SYSROOT ") for x in receipt)==1
        for offset in range(0,len(payload),65536):
            check()
            wire.write(payload[offset:offset+65536])
        tx.close()
        assert wire.read(32)==hashlib.sha256(payload).digest()
        report("PAYLOAD_SHA_OK")
        wait_for(ready,220)
        wire.eof()
        wait_for(lambda:closed,15)
        check()
        assert session.wait(timeout=10)==0 and clean and not state
        assert [x for x in receipt if x.startswith("CHUNK ")]==["CHUNK "+str(i) for i in (10,20,27)]
        assert [x for x in receipt if x.startswith(("MANIFEST ","TRACE ","GATE ","ORIGIN ","PASS ","MODULE ","UNIT "))]==[
            "GATE unit uid=61921 caps=0 nnp=1 readonly=1 netns=lo-only routes=0 seccomp=UNIX",
            "MANIFEST before base=76 overlay=18 app=94 inputs=24 driver=5",
            "TRACE copy methods=19 modules=17 sha256=341a5a988cc5e6d0277c1d9ff8997c89bcdaf51596426273287e1e386d9ff164",
            "GATE copy exec=none sockets=none nonroot caps=0",
            "ORIGIN copy loaded=17 gtk=0",
            "PASS copy unexpected=0",
            "MANIFEST after base=76 overlay=18 app=94 inputs=24 driver=5",
        ]
        assert len(receipt)==16 and receipt[-1].startswith("CLEAN ")
    finally:
        tx.close()
        try:
            if session.poll() is None and not clean:
                # Closing the dedicated output reader also trips the guardian's hangup guard.
                rx.close()
            try:session.wait(timeout=25)
            except subprocess.TimeoutExpired:
                session.terminate()
                try:session.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    session.kill()
                    session.wait(timeout=5)
            observe()
        finally:
            rx.close()
            err.close()
            if not clean:report("CLEAN_UNCONFIRMED")
            report("EXIT "+str(session.returncode))
