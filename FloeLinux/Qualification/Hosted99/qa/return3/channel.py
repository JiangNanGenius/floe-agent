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
    script=checked(HERE/"guardian.py","57e1822b4731de59b13bf8514a8d8e2427dc10e78187049d807e776453b47074")
    origin=checked(HERE/"origin.tsv","ef322239fc40a018c75f25d1cb91c33190fd62d365b9ce83e2cae197e3ccd2ca")
    rows=[x.split("\t") for x in origin.decode("ascii").splitlines()]
    lock=checked(HERE/"boot.lock","72acbadc58bcb67740bef03bcef430d865934bd6cc27cfde546bac354ef988b2")
    assert lock==b"".join(("\t".join(x[:3])+"\n").encode() for x in rows) and lock in script
    data=[checked(HERE/f,h) for h,n,name,f in rows]
    assert len(rows)==13 and sum(map(len,data))==41302 and all(int(r[1])==len(f) for r,f in zip(rows,data))
    checked(STATIC/"select_source.py","8ac147ce3d05eb3526164544edcb8ab72cddd618f44abffadac623a6233ca437")
    checked(WIRE/"wire.py","b63b198414d0751d46af8c48ea95fa009ed2ef6fba3b8a12e2794359a241f3b8")
    assert not {"select_source","wire"}.intersection(sys.modules)
    sys.path[:0]=[str(STATIC),str(WIRE)]
    import select_source,wire
    assert Path(select_source.__file__)==STATIC/"select_source.py" and Path(wire.__file__)==WIRE/"wire.py"
    payload=select_source.take(repo)
    assert len(payload)==110 and sum(map(len,payload))==1941305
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
        assert [x for x in receipt if x.startswith("CHUNK ")]==["CHUNK "+str(i) for i in (10,20,30)]
        assert [x for x in receipt if x.startswith(("MANIFEST ","TRACE ","GATE ","ORIGIN ","PASS ","MODULE ","UNIT "))]==[
            "GATE unit uid=61921 caps=0 nnp=1 readonly=1 netns=lo-only routes=0 seccomp=UNIX",
            "MANIFEST before base=76 overlay=18 app=94 inputs=34 driver=9 follow=13",
            "TRACE unit methods=1 modules=21 sha256=9e38eeb14e84db60f83ab5b8e85ed366c63dabf198159a39d83f3a27689cfa0d",
            "GATE unit exec=none sockets=unix nonroot caps=0",
            "TRACE reopen_device=1 bind=1 child=0",
            "PASS unit unexpected=0",
            "ORIGIN unit=1 loaded=21 gtk=0",
            "TRACE runs methods=2 modules=23 sha256=9adc6242269d08b1d374572d6a2a5e59a97a55df3cc832bfad85f225e6e9896d",
            "GATE runs exec=fixture sockets=unix nonroot caps=0",
            "TRACE runs=2 child=2/2 bind=0 origin=1 reopen_source=1 dispatch_on_view=0",
            "PASS runs unexpected=0",
            "ORIGIN runs=1 loaded=23 gtk=0",
            "MANIFEST after base=76 overlay=18 app=94 inputs=34 driver=9 follow=13",
        ]
        assert len(receipt)==22 and receipt[-1].startswith("CLEAN ")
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
