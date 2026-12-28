"""Public stage and bounded diagnostic categories only."""
from pathlib import Path
import re, sys
base, phase = Path(sys.argv[1]), sys.argv[2]
assert phase in {"prep","engine","stage","audit","audit2","apply","gui","system","tools","extra","packages","asn","unpack","source","verify"}
files=[base/(phase+".out")]
if phase=="gui":
    files += [base/"work/log"/(lang+".raw") for lang in ("zh","en")]
for path in files:
    if path.is_symlink() or not path.is_file() or path.resolve()!=path:
        continue
    with path.open("rb") as f:
        f.seek(max(0,path.stat().st_size-131072))
        data=f.read(131072).decode("utf-8","replace")
    print("STOP",phase,path.name)
    for m in re.findall(r"(?m)^(?:FIRST |failed )?([a-zA-Z]{1,40}(?:Error|Exception)|error:|fatal:|STOP (?:zh|en))",data)[-3:]:
        print("KIND",m)
    for kind in ("No space left on device","No such file or directory","Permission denied","not found",
                 "Could not resolve","Connection timed out","FAILED","signature verification failed",
                 "Failed to fetch","out of memory","Operation not permitted","curl: (","Resource temporarily unavailable"):
        if kind.lower() in data.lower():
            print("CAUSE",kind)
    for name,number in re.findall(r"(?:^|[/'\" ])(source\.py|gate\.py|gtk\.py|<stdin>|expanded\.py|cliup\.py|cloud-upgrade\.py|build-device\.sh|package-linux\.sh)[\"']?,? (?:line )?([0-9]+)",data)[-4:]:
        print("LOCATION",name,number)
