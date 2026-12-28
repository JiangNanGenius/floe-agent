"""Private minimal root only. Never dispatch a product here."""
import os,sys,ctypes
assert __debug__ and sys.flags.isolated and sys.dont_write_bytecode and sys.version_info[:2]==(3,11)
assert os.getresuid()==os.getresgid()==(61921,)*3 and not os.getgroups()
assert not any(os.path.exists(k) for k in ("/root","/home","/usr/local","/run/user"))
assert not os.access("/",os.W_OK)
assert not open("/proc/net/route").readlines()[1:]
import ast,concurrent.futures,decimal,fcntl,hashlib,http.server,json,lzma,sqlite3,ssl,subprocess,tempfile
import inspect,unittest.mock,urllib.parse,uuid,weakref,xml.etree.ElementTree,zipfile
from pathlib import Path
assert hasattr(hashlib,"file_digest")
assert sys.executable=="/usr/bin/python3"
assert not any(x in sys.modules for x in ("gi","desktop","tasks","sitecustomize","usercustomize"))
assert sys.getfilesystemencoding()=="utf-8"
for key in ("app","inputs","driver","before"):
    assert not os.listdir("/work/"+key)
for name in ("bash","env","timeout","awk","df","mkdir","grep","date","sleep","sha256sum","python3"):
    path=Path("/usr/bin",name)
    assert path.is_file() and os.access(path,os.X_OK) and not os.access(path,os.W_OK)
for args in (["bash","--noprofile","--norc","-c","true"],["env","-i","/usr/bin/python3","-IB","-c","pass"],
             ["timeout","2","/usr/bin/sleep","0"],["awk","BEGIN{exit 0}"],["df","-Pk","/work"],
             ["mkdir","--version"],["grep","--version"],["date","-u","+%T"],["sha256sum","--version"]):
    subprocess.run(["/usr/bin/"+args[0],*args[1:]],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL,timeout=4,check=True)
with sqlite3.connect(":memory:") as db:
    db.set_progress_handler(lambda:1,1)
    try:db.execute("SELECT 1").fetchone()
    except sqlite3.OperationalError as exc:assert exc.sqlite_errorcode==sqlite3.SQLITE_INTERRUPT
    else:raise AssertionError()
    db.set_progress_handler(None,0)
    assert db.execute("SELECT 1").fetchone()==(1,)
db.close()
assert ctypes.CDLL(None).syscall(444,None,0,1)>=1
print("PROBE_OK python=3.11 sqlite_interrupt=1 ssl=1 landlock=1 ip=0",flush=True)
