set -euo pipefail
test "$(id -u)" != 0 && test "$(uname -sm)" = "Linux x86_64" || exit 91
test "${FLOE_DISPOSABLE_QA:-}" = 1
cd /work
mkdir -m700 unpack
for kind in desktop cli;do
 if test "$kind" = desktop;then src=gui;else src=cli;fi
 name=floe-linux-$kind-1.1.4-x86_64
 (cd "$src";sha256sum "$name.tar.gz" | cmp - "$name.tar.gz.sha256")
 python3 -IB - "$src" "$name" <<'PY'
import sys,tarfile,pathlib,re,hashlib
src,name=sys.argv[1:]
with tarfile.open(src+'/'+name+'.tar.gz') as t:
 paths=set()
 layout=[]
 for item in t:
  p=pathlib.PurePosixPath(item.name)
  assert str(p)==item.name and p.parts[0]==name and '..' not in p.parts and p not in paths
  paths.add(p)
  assert (item.issym() or not item.mode&0o6002) and (item.isdir() or item.isfile() or (p.parts[1:]==('floe-tools',) and item.issym() and item.linkname=='Tools/floe_tools.py'))
  assert not re.search(r'\.pem|\.p12|\.key|\.git|\.cache|__pycache__|\.pyc|\.dSYM|\.debug|\.sqlite|\.db$|known_hosts|authorized_keys',item.name)
  if not item.isdir():
   leaf='/'.join(p.parts[1:])
   kind='link:'+item.linkname if item.issym() else 'file'
   layout.append((leaf,f'{item.mode:04o}\t{kind}\t{leaf}\n'))
 desktop='-desktop-' in name
 assert len(paths)==(143 if desktop else 33)
 assert len(layout)==(135 if desktop else 29)
 expected=('7e9372032e8bf517a8d92cd13dd448b4e104068bff88b04a894cc9c903241a08' if desktop else
           'a222e08cb7fd54f79011cb649668dcd7353c5bff13eb2dea3f668014c3e3cf3a')
 assert hashlib.sha256(''.join(row for _,row in sorted(layout)).encode()).hexdigest()==expected
 print(name,'tar members',len(paths))
PY
 tar -xzf "$src/$name.tar.gz" -C unpack
 (
 cd unpack/"$name"
 for f in floe-linux libCrypto.so floe-tools licenses/Floe.txt licenses/Swift.txt licenses/Crypto-LICENSE.txt licenses/ASN1-LICENSE.txt;do test -s "$f";done
 test "$(./floe-linux --version)" = 1.1.4
 ./floe-linux --help >/dev/null
 ./floe-linux providers >/dev/null
 if test "$kind" = desktop;then bins="floe-linux-core FloeCoreHost libfloe_link_native.so"; test -s licenses/ZXing-Cpp.txt; for f in /work/repo/FloeLinux/Device/*.py; do cmp "$f" "Device/${f##*/}"; done; for f in Device/*.py; do cmp "$f" /work/repo/FloeLinux/"$f";done
 else bins=floe-linux;test ! -e Device;test ! -e FloeCoreHost;fi
 for bin in $bins;do
  readelf -h "$bin"|grep -q 'Machine:.*X86-64'
  ldd "$bin" >"/work/log/$kind.$bin.ldd"
  if grep -Eq 'not found|/opt/swift|/work/stage|/work/repo/' "/work/log/$kind.$bin.ldd";then exit 97;fi
  sha256sum "$bin"
 done
 )
done
cmp unpack/floe-linux-desktop-1.1.4-x86_64/floe-linux-core unpack/floe-linux-cli-1.1.4-x86_64/floe-linux
echo SAME-CORE

cd /work/unpack/floe-linux-desktop-1.1.4-x86_64
sha256sum -c /work/qa/desktop.sha256
test -z "$(find Desktop -type l -print -quit)"
find Desktop -type f -print | LC_ALL=C sort | cmp - /work/qa/desktop.names
test ! -e /work/unpack/floe-linux-cli-1.1.4-x86_64/Desktop
cmp /work/repo/FloeLinux/README.md README.md
cmp README.md /work/unpack/floe-linux-cli-1.1.4-x86_64/README.md
test ! -e Scripts/test-folder-navigation.py
test ! -e Scripts/stage-workbench.sh
test ! -e Scripts/test-settings-search.py
cmp Desktop/skill_panel.py /work/repo/FloeLinux/Desktop/skill_panel.py
cmp Desktop/workspace_reveal.py /work/repo/FloeLinux/Desktop/workspace_reveal.py
for file in schedule_panel.py schedule_runs.py task_selection.py; do
 cmp "Desktop/$file" "/work/repo/FloeLinux/Desktop/$file"
done
for bundle in /work/unpack/floe-linux-*-1.1.4-x86_64; do
 test ! -e "$bundle/Scripts/test-continuation.py"
 test ! -e "$bundle/Scripts/test-conversation-modes.py"
done
