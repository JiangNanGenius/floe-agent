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
    script=checked(HERE/"guardian.py","571522ac9b449b5a225b9bf8281ee8668205b4f6ed90b81ca223849024ebc119")
    origin=checked(HERE/"origin.tsv","db0b96625be14b3a8a5a1b3ea554f17ea562a8d3c93e551f07ee80d1918bd7fd")
    rows=[x.split("\t") for x in origin.decode("ascii").splitlines()]
    lock=checked(HERE/"boot.lock","1c3a4203a58be8b9e90de6effb3b695a2cbad58c99deca79982f2ae51b514df1")
    assert lock==b"".join(("\t".join(x[:3])+"\n").encode() for x in rows) and lock in script
    data=[checked(HERE/f,h) for h,n,name,f in rows]
    assert len(rows)==13 and sum(map(len,data))==55984 and all(int(r[1])==len(f) for r,f in zip(rows,data))
    checked(STATIC/"select_source.py","19712c71103c13f39f37ca41a0a8611224fbbf19baf9bd4da03eff2b95cce46f")
    checked(WIRE/"wire.py","b63b198414d0751d46af8c48ea95fa009ed2ef6fba3b8a12e2794359a241f3b8")
    assert not {"select_source","wire"}.intersection(sys.modules)
    sys.path[:0]=[str(STATIC),str(WIRE)]
    import select_source,wire
    assert Path(select_source.__file__)==STATIC/"select_source.py" and Path(wire.__file__)==WIRE/"wire.py"
    payload=select_source.take(repo)
    assert len(payload)==110 and sum(map(len,payload))==1935285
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
            "MANIFEST before base=76 overlay=18 app=94 inputs=34 driver=8 follow=13",
            "TRACE follow methods=40 modules=9 sha256=c61a9804c90537d13d32bf8b767f1e0cc90cfaa95e48fc91cc0fc2bfdce8ee7e",
            "GATE follow exec=none sockets=none nonroot caps=0",
            "ORIGIN follow loaded=9 gtk=0",
            "PASS follow unexpected=0",
            "TRACE read methods=3 modules=7 sha256=90adbb50dad74c49ab04f37a432e965b6117a690aa8a67d975cb2580f23a5fc7",
            "GATE read exec=none sockets=none nonroot caps=0",
            "ORIGIN read loaded=7 gtk=0",
            "PASS read unexpected=0",
            "TRACE unit methods=11 modules=21 sha256=601b530530da7fc0fedb81d045ec0b11402ec672e41647093af4e688417068e2",
            "GATE unit exec=fixture sockets=unix nonroot caps=0",
            "TRACE device=9 return=2 actual_read=1 create=0 edit=0 repeat=0 synthetic_child=1",
            "PASS unit unexpected=0",
            "ORIGIN unit=1 loaded=21 gtk=0",
            "TRACE runs methods=5 modules=22 sha256=73cab29b6611718404f9320a45dc0f4d249abcbc882ba32e85ba9ca32d238fd7",
            "GATE runs exec=fixture sockets=unix nonroot caps=0",
            "TRACE runs=5 child=1/1/2/1/2 bind=0 aba_list=8 aba_fence=3 dispatch_on_view=0",
            "PASS runs unexpected=0",
            "ORIGIN runs=1 loaded=22 gtk=0",
            "TRACE labels methods=2 modules=6 sha256=e78b84d9af09b976e06a3df086f3a11f249f9b538414abafe1cd2246caac230a",
            "GATE labels exec=none sockets=none nonroot caps=0",
            "ORIGIN labels loaded=6 gtk=0",
            "PASS labels unexpected=0",
            "TRACE pdf methods=4 modules=6 sha256=ac8840b948654d6e36e2b2021fff5bbff9d0912b898708e4af10b1b13bcd0731",
            "GATE pdf exec=none sockets=none nonroot caps=0",
            "ORIGIN pdf loaded=6 gtk=0",
            "PASS pdf unexpected=0",
            "MANIFEST after base=76 overlay=18 app=94 inputs=34 driver=8 follow=13",
        ]
        assert len(receipt)==38 and receipt[-1].startswith("CLEAN ")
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
