"""Require the read-only suite, reviewed inputs and published baseline."""
from pathlib import Path
import hashlib, os, stat, sys, tarfile

HERE=Path(__file__).resolve().parent
BASE=HERE.parents[1]
DESKTOP="floe-linux-desktop-1.1.3-x86_64"

def checked(f,h):
    assert f==f.resolve(strict=True) and f.is_file()
    data=f.read_bytes()
    assert hashlib.sha256(data).hexdigest()==h
    return data

def take(repo):
    repo=Path(repo)
    assert repo == HERE.parent.parent/"src"
    assert repo.resolve(strict=True)==repo and repo.is_dir()
    assert __debug__ and (sys.platform=="linux" and os.uname().machine=="x86_64" and os.geteuid()==0 and os.environ.get("FLOE_DISPOSABLE_QA")=="1" and os.statvfs(HERE).f_flag & os.ST_RDONLY) and sys.flags.isolated and sys.dont_write_bytecode
    lock=checked(HERE/"picker.lock","74b139926b32d993157750269d95b0d6fa0de56df28347f623e751e80682204a")
    orig=checked(HERE/"picker-sources.tsv","966d89293addab0e41c2bbf66e4fd2ef3207eb2b992a6451ee69b28d299a0a54")
    cells=[v.split("\t") for v in lock.decode("ascii").splitlines()]
    want={name:(h,int(n),int(m,8)) for h,n,m,name in cells}
    keep={}
    for row in orig.decode("ascii").splitlines():
        digest,kind,rel,name=row.split("\t")
        assert kind in ("repo","fixture") and name.startswith("inputs/")
        source=HERE.parent if kind=="fixture" else repo
        file=source/rel
        assert ".." not in Path(rel).parts and not Path(rel).is_absolute() and file.is_relative_to(source)
        assert name not in keep and want[name][0]==digest
        keep[name]=checked(file,digest)
    table=keep["inputs/desktop.tsv"].decode("ascii").splitlines()
    original={name:(int(m,8),digest) for m,digest,name in (s.split("\t") for s in table)}
    assert len(keep)==25 and len(original)==len(table)==134
    omitted=set(["Desktop/FloeHolidays/ornaments.png","Desktop/FloeHolidays/ribbons.png","Desktop/desktop.py","Desktop/document_preview.py","Desktop/history_panel.py","Desktop/library_panel.py","Desktop/local_reading.py","Desktop/reading_panel.py","Desktop/schedule_panel.py","Desktop/schedule_runs.py","Desktop/task_selection.py","Desktop/workspace_reveal.py","Device/files.py","Device/follow.py","Device/host.py","Device/network.py","Device/quote.py","Device/routes.py","Device/tasks.py"])
    assert len(omitted)==19 and omitted.issubset(original)
    path=BASE/"baseline"/(DESKTOP+".tar.gz")
    assert path.resolve(strict=True)==path
    seen=set()
    with path.open("rb") as src:
        before=os.fstat(src.fileno())
        assert stat.S_ISREG(before.st_mode) and before.st_size==59649368
        assert hashlib.file_digest(src,"sha256").hexdigest()=="57fc99d4f1efdf4296112643f43ebaa8420c5158e29361465842ee2855182485"
        src.seek(0)
        with tarfile.open(fileobj=src,mode="r|gz") as archive:
            for entry in archive:
                assert ".." not in Path(entry.name).parts and not entry.name.startswith("/")
                if entry.isdir():
                    assert entry.name==DESKTOP or entry.name.startswith(DESKTOP+"/")
                    continue
                assert entry.name.startswith(DESKTOP+"/")
                rel=entry.name[len(DESKTOP)+1:]
                assert rel in original and rel not in seen
                seen.add(rel)
                mode,digest=original[rel]
                assert mode==entry.mode
                if entry.issym():
                    assert rel=="floe-tools" and "link:"+entry.linkname==digest=="link:Tools/floe_tools.py"
                    continue
                assert entry.isfile() and entry.size<250000000
                key="before/"+rel
                selected=key in want
                if selected:
                    assert want[key]==(digest,entry.size,mode)
                assert selected==(rel.startswith(("Device/","Desktop/","Tools/")) and rel not in omitted)
                h=hashlib.sha256()
                data=bytearray()
                with archive.extractfile(entry) as reader:
                    while block:=reader.read(65536):
                        h.update(block)
                        if selected:
                            data.extend(block)
                assert h.hexdigest()==digest
                if selected:
                    keep[key]=bytes(data)
        assert os.path.samestat(before,path.lstat()) and os.fstat(src.fileno()).st_ctime_ns==before.st_ctime_ns
    assert seen==set(original) and len(keep)==len(want)==len(cells)==101
    assert set(keep)==set(want) and sum(map(len,keep.values()))==1705643
    for name,(h,size,_) in want.items():
        assert len(keep[name])==size and hashlib.sha256(keep[name]).hexdigest()==h
    return tuple(keep[name] for name in want)
