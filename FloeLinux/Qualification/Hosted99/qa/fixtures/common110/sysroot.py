"""Debian 12 amd64 only. Copy a narrow OS-owned closure into this private root, no installers."""
import hashlib,os,sys
from pathlib import Path
root=Path.cwd()/"rootfs"
assert __debug__ and os.getresuid()==os.getresgid()==(61921,)*3 and not os.getgroups()
assert root.resolve()==root and root.parent.parent==Path("/var/tmp") and root.parent.name.startswith("floe-dc-")
assert root.stat().st_uid==61921 and not any(root.iterdir())
assert os.uname().machine=="x86_64" and sys.version_info[:2]==(3,11)
assert not os.access(root.parent,os.W_OK)
assert not Path("/proc/net/route").read_text().splitlines()[1:]
for d in ("bin","usr/bin","lib64","lib/x86_64-linux-gnu","usr/lib/python3.11","opt/swift","proc","dev","tmp",
          "work/inputs","work/control","work/app","work/before","work/driver","work/lab","work/log","work/build"):
    (root/d).mkdir(parents=True,exist_ok=True)
count=total=0
sums={}
inventory=hashlib.sha256()
def official(p):
    f=p.resolve(strict=True)
    assert f.is_relative_to("/usr") or f.is_relative_to("/var/lib/dpkg/info")
    for path in (f,*f.parents):
        st=path.lstat()
        assert st.st_uid==0 and not st.st_mode&0o6022
    assert f.is_file() and not os.access(f,os.W_OK)
    return f
def index(pkg):
    if pkg not in sums:
        files=[f for arch in ("",":amd64") if (f:=Path("/var/lib/dpkg/info",pkg+arch+".md5sums")).exists()]
        assert len(files)==1
        sums[pkg]={}
        for line in official(files[0]).read_text().splitlines():
            if "  " not in line:continue
            h,name=line.split("  ",1)
            if not name.startswith(("usr/lib/","lib/","lib64/","usr/bin/","bin/")):continue
            if name.startswith(("lib/","lib64/","bin/")):name="usr/"+name
            sums[pkg]["/"+name]=h
    return sums[pkg]

def put(src,dst,pkg,executable=False):
    global count,total
    f=official(Path(src))
    expected=index(pkg)[str(f)]
    assert f.stat().st_size<=32*1024*1024 and not os.access(f,os.W_OK)
    raw=f.read_bytes()
    # Local dpkg consistency only. Host OS is the trust boundary.
    assert hashlib.md5(raw,usedforsecurity=False).hexdigest()==expected
    target=root/dst
    assert target.resolve()==target and target.is_relative_to(root) and not target.exists()
    count+=1
    total+=len(raw)
    assert count<=2500 and total<=192*1024*1024
    target.parent.mkdir(parents=True,exist_ok=True)
    with target.open("xb") as fd:assert fd.write(raw)==len(raw)
    target.chmod(0o555 if executable else 0o444)
    assert hashlib.sha256(target.read_bytes()).digest()==hashlib.sha256(raw).digest()
    inventory.update(dst.encode()+b"\0"+hashlib.sha256(raw).digest())

for name,pkg in [("python3.11","python3.11-minimal"),("bash","bash"),("grep","grep")]+[
        (x,"coreutils") for x in ("env","timeout","date","df","mkdir","sleep","sha256sum")]:
    put("/usr/bin/"+name,"usr/bin/"+name,pkg,True)
assert Path("/usr/bin/python3").resolve(strict=True)==Path("/usr/bin/python3.11")
(root/"usr/bin/python3").symlink_to("python3.11")
(root/"bin/bash").symlink_to("/usr/bin/bash")
awk=Path("/usr/bin/awk").resolve(strict=True)
assert awk.name in ("mawk","gawk")
put(awk,"usr/bin/awk",awk.name,True)
lib="lib/x86_64-linux-gnu/"
put("/lib64/ld-linux-x86-64.so.2","lib64/ld-linux-x86-64.so.2","libc6",True)
for pkg,names in {
 "libc6":"libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libutil.so.1",
 "libsqlite3-0":"libsqlite3.so.0","libffi8":"libffi.so.8","libssl3":"libcrypto.so.3 libssl.so.3",
 "libexpat1":"libexpat.so.1","liblzma5":"liblzma.so.5","libbz2-1.0":"libbz2.so.1.0",
 "libtinfo6":"libtinfo.so.6","libpcre2-8-0":"libpcre2-8.so.0","zlib1g":"libz.so.1",
 "libselinux1":"libselinux.so.1","libuuid1":"libuuid.so.1",
 **({"libsigsegv2":"libsigsegv.so.2","libreadline8":"libreadline.so.8",
     "libmpfr6":"libmpfr.so.6","libgmp10":"libgmp.so.10"} if awk.name=="gawk" else {})
}.items():
    for soname in names.split():put("/"+lib+soname,lib+soname,pkg)
for pkg in ("libpython3.11-minimal","libpython3.11-stdlib"):
    for name in sorted(index(pkg)):
        if name.startswith("/usr/lib/python3.11/") and name.endswith((".py",".so")):
            if Path(name).name in ("sitecustomize.py","usercustomize.py"):continue
            put(name,name[1:],pkg)
for name in ("input-110.lock","unit.sh","subset.py","probe.py"):
    f=Path.cwd()/name
    assert f.lstat().st_uid==0 and not os.access(f,os.W_OK) and f.resolve()==f
    dst=root/"work/control"/name
    with dst.open("xb") as out:out.write(f.read_bytes())
    dst.chmod(0o444)
    assert dst.read_bytes()==f.read_bytes()
print("SYSROOT count=%d bytes=%d sha256=%s"%(count,total,inventory.hexdigest()),flush=True)
