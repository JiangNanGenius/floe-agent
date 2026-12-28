set -euo pipefail
test "$(id -u)" != 0 && test "$(uname -sm)" = "Linux x86_64" || exit 91
test "${FLOE_DISPOSABLE_QA:-}" = 1
cd /work/prior
sha256sum -c /work/qa/prior.sha256
mkdir -m700 unpack
for kind in desktop cli;do
 src=.
 name=floe-linux-$kind-1.1.3-x86_64
 (cd "$src";sha256sum "$name.tar.gz" | cmp - "$name.tar.gz.sha256")
 python3 -IB - "$src" "$name" <<'PY'
import sys,tarfile,pathlib,re
src,name=sys.argv[1:]
with tarfile.open(src+'/'+name+'.tar.gz') as t:
 paths=set()
 for item in t:
  p=pathlib.PurePosixPath(item.name)
  assert str(p)==item.name and p.parts[0]==name and '..' not in p.parts and p not in paths
  paths.add(p)
  assert (item.issym() or not item.mode&0o6002) and (item.isdir() or item.isfile() or (p.parts[1:]==('floe-tools',) and item.issym() and item.linkname=='Tools/floe_tools.py'))
  assert not re.search(r'\.pem|\.p12|\.key|\.git|\.cache|__pycache__|\.pyc|\.dSYM|\.debug|\.sqlite|\.db$|known_hosts|authorized_keys',item.name)
 assert len(paths)==(142 if '-desktop-' in name else 33)
 print(name,'tar members',len(paths))
PY
 tar -xzf "$src/$name.tar.gz" -C unpack
 test "$(unpack/"$name"/floe-linux --version)" = 1.1.3
done
cmp unpack/floe-linux-desktop-1.1.3-x86_64/floe-linux-core unpack/floe-linux-cli-1.1.3-x86_64/floe-linux
