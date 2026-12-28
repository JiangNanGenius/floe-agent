"""One bounded data pipe feeding a single non-privileged assembler. No control input."""
import hashlib,os,select,subprocess,sys,time
from pathlib import Path
assert __debug__ and os.getresuid()==os.getresgid()==(61921,)*3 and not os.getgroups()
base=Path.cwd()
assert base.parent==Path("/var/tmp") and base.name.startswith("floe-dc-")
assert base.resolve()==base and not os.access(base,os.W_OK)
size=1941305
limit=65536
assert os.write(1,b"READY\n")==6
consumer=subprocess.Popen([sys.executable,"-IB",str(base/"subset.py"),"receive"],
    cwd=base/"rootfs/work",stdin=subprocess.PIPE,stdout=subprocess.PIPE,
    stderr=subprocess.DEVNULL,bufsize=0,close_fds=True)
try:
    os.set_blocking(0,False)
    wire=hashlib.sha256()
    i=0
    while size:
        n=min(limit,size)
        raw=bytearray()
        end=time.monotonic()+90
        while len(raw)<n:
            assert select.select([0],[],[],max(0,end-time.monotonic()))[0]
            data=os.read(0,n-len(raw))
            assert data
            raw+=data
        left=memoryview(raw)
        while left:
            sent=consumer.stdin.write(left)
            assert sent
            left=left[sent:]
        size-=n
        wire.update(raw)
        i+=1
        print("CHUNK",i,file=sys.stderr,flush=True)
    assert i==30 and select.select([0],[],[],90)[0] and not os.read(0,1)
    consumer.stdin.close()
    assert consumer.wait(timeout=20)==0
    assert consumer.stdout.read(1024)==b"MANIFEST receive base=76 overlay=18 app=94 inputs=34 driver=9 follow=13\n"
    ack=wire.digest()
    assert os.write(1,ack)==32
finally:
    consumer.stdin.close()
    consumer.stdout.close()
    if consumer.poll() is None:
        consumer.kill()
        consumer.wait(timeout=5)
