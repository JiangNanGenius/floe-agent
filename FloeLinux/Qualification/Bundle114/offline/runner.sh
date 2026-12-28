#!/bin/bash
set -euo pipefail
umask 022
[[ $EUID == 0 && $(uname -sm) == 'Linux x86_64' && ! -w /suite/source.py ]]
[[ -z "${SSH_AUTH_SOCK+x}" && -z "${LD_PRELOAD+x}" && -z "${LD_LIBRARY_PATH+x}" ]]
W=/var/tmp/floe-native114
export W
cd /suite
sha256sum --strict --quiet -c SHA256SUMS
guard(){
  if pgrep -u 61921 >/dev/null;then exit 71;fi
  avail=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
  free=$(df -Pk /var/tmp|awk 'END{print $4}')
  echo "RESOURCE memoryKiB=$avail freeKiB=$free"
  (( avail>=2097152 && free>=10485760 ))
}
step(){
  local name=$1 home=$2
  shift 2
  guard
  echo "START $name"
  [[ ! -e "$W/$name.out" ]]
  if ! setpriv --reuid=61921 --regid=61921 --clear-groups --no-new-privs --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
     env -i "PATH=$PATH" LC_ALL=C.UTF-8 "W=$W" "HOME=$home" "TMPDIR=/tmp" "$@" </dev/null >"$W/$name.out" 2>&1;then
     python3 -IB /suite/diagnose.py "$W" "$name"
     exit 73
  fi
  printf '0\n' >"$W/$name.rc"
  echo "READY $name"
}
if [[ $1 == online ]];then
  [[ $# == 2 && $2 =~ ^[a-f0-9]{40}$ && ! -e $W && ! -L $W ]]
  mkdir -m755 "$W" "$W/controllers"
  for d in work dl inputs rootfs; do install -d -o61921 -g61921 -m0755 "$W/$d";done
  for f in private-run private-isolate drop.py;do install -m0444 "offline/$f" "$W/$f";done
  install -m0444 controllers/* "$W/controllers/"
  cd "$W/inputs"
  step source "$W/inputs" python3 -IB /suite/source.py "$2"
  grep -Fx 'SOURCE_VERIFIED repo=1994 qa=10 released=4 checks=6' "$W/source.out"
  [[ -f transfer.tgz && ! -L transfer.tgz && $(stat -c '%u:%h' transfer.tgz) == 61921:1 ]]
  install -m0444 transfer.tgz "$W/transfer.tgz"
  d=$(sha256sum "$W/transfer.tgz" | cut -d' ' -f1)
  sz=$(stat -c %s "$W/transfer.tgz")
  sed -e "s/@NEW_ARCHIVE_SHA256@/$d/" -e "s/@NEW_ARCHIVE_SIZE@/$sz/" /suite/offline/verify-input.in >"$W/verify-input"
  step verify "$W/inputs" bash -ec 'umask 022; tar --no-same-owner --keep-old-files -xzf "$W/transfer.tgz" -C "$W/work"; bash "$W/verify-input"'
  grep -Fx inputs-ok "$W/verify.out"
  step system "$W/dl" bash /suite/deps/system
  step extra "$W/dl" bash /suite/deps/extra
  step tools "$W/inputs" bash /suite/deps/tools
  step asn "$W/inputs" bash /suite/deps/get-asn1
  step packages "$W/inputs" bash /suite/deps/rust-packages
  guard
  echo SIGNED_DEPENDENCIES_READY
else
  [[ $1 == offline && $# == 1 && $(ip -o link|wc -l) == 1 && -z $(ip route show) ]]
  [[ $(cat "$W"/{source,verify,system,extra,tools,asn,packages}.rc|tr -d '\n') == 0000000 ]]
  step unpack "$W/inputs" bash /suite/deps/unpack
  grep -Fx READY "$W/unpack.out"
  guard
  bash /suite/offline/qualify.sh "$W"
  guard
fi
