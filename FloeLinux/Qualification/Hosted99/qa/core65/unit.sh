#!/bin/bash
# Run ONLY from the assigned disposable namespace after the isolated Debian root is locked.
set -euo pipefail
umask 077
[[ $EUID != 0 && ${FLOE_OFFLINE_DESKTOP_QA:-} = 1 && ! -e /work/lab/unit && ! -e /work/lab/runs ]]
cd /work
[[ -z ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} && -z ${SSH_AUTH_SOCK:-} ]]
[[ ! -w app && ! -w inputs && -d log && -d lab ]]
export PATH=/usr/bin:/bin LANG=C.UTF-8 LC_ALL=C.UTF-8
export FLOE_DISPOSABLE_QA=1
python3 -IB /work/control/subset.py before
ulimit -c 0
for stage in follow read unit runs labels pdf; do
  before=/work/log/$stage
  [[ ! -e "$before.raw" && ! -e "$before.guard" ]]
  box=/work/lab/$stage
  mkdir -m 700 "$box" "$box"/{h,t,d,c,k,r}
  cd /work/app
  timeout -k 4 110 env HOME="$box/h" TMPDIR="$box/t" XDG_DATA_HOME="$box/d" XDG_CONFIG_HOME="$box/c" XDG_CACHE_HOME="$box/k" XDG_RUNTIME_DIR="$box/r" python3 -IB /work/control/subset.py "$stage" >"$before.raw" 2>&1 &
  job=$!
  result=0
  while kill -0 "$job" 2>/dev/null; do
    mem=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
    disk=$(df -Pk /work | awk 'END{print $4}')
    echo "$(date -u +%H%M%S) $mem $disk" >>"$before.guard"
    if (( ${mem:-0}<420000 || ${disk:-0}<4194304 )); then
      kill -TERM "$job" 2>/dev/null || :
      result=88
      break
    fi
    sleep 2
  done
  wait "$job" || result=$?
  sha256sum "$before.raw"
  if [[ $result != 0 ]] || ! grep -Fxq "PASS $stage unexpected=0" "$before.raw"; then
    grep '^FIRST ' "$before.raw" || :
    echo "STOP $stage exit=$result"; exit 81
  fi
  case "$stage" in
    follow) expected=c61a9804c90537d13d32bf8b767f1e0cc90cfaa95e48fc91cc0fc2bfdce8ee7e ;;
    read) expected=90adbb50dad74c49ab04f37a432e965b6117a690aa8a67d975cb2580f23a5fc7 ;;
    unit) expected=601b530530da7fc0fedb81d045ec0b11402ec672e41647093af4e688417068e2 ;;
    runs) expected=73cab29b6611718404f9320a45dc0f4d249abcbc882ba32e85ba9ca32d238fd7 ;;
    labels) expected=e78b84d9af09b976e06a3df086f3a11f249f9b538414abafe1cd2246caac230a ;;
    pdf) expected=ac8840b948654d6e36e2b2021fff5bbff9d0912b898708e4af10b1b13bcd0731 ;;
    *) exit 81 ;;
  esac
  # Include every named method, module path, gate, origin, trace and PASS in order.
  actual=$(grep -E '^(MODULE |ORIGIN |TRACE |UNIT |GATE |PASS |FIRST |STOP )' "$before.raw" | sha256sum)
  if [[ $actual != "$expected  -" ]]; then
    echo "STOP $stage receipt"; exit 81
  fi
  if grep -Eqi 'symbolic\.svg|unrecognized image file format|failed to load.*(icon|svg)|CRITICAL|Traceback|UNPUBLISHED_DETAIL|UNSHOWN_SUFFIX|UNCONFIRMED_OUTPUT|Inspect the same document' "$before.raw";then
    echo "STOP $stage diagnostic"; exit 82
  fi
  case "$stage" in
    follow) echo 'TRACE follow methods=40 modules=9 sha256=c61a9804c90537d13d32bf8b767f1e0cc90cfaa95e48fc91cc0fc2bfdce8ee7e' ;;
    read) echo 'TRACE read methods=3 modules=7 sha256=90adbb50dad74c49ab04f37a432e965b6117a690aa8a67d975cb2580f23a5fc7' ;;
    unit) echo 'TRACE unit methods=11 modules=21 sha256=601b530530da7fc0fedb81d045ec0b11402ec672e41647093af4e688417068e2' ;;
    runs) echo 'TRACE runs methods=5 modules=22 sha256=73cab29b6611718404f9320a45dc0f4d249abcbc882ba32e85ba9ca32d238fd7' ;;
    labels) echo 'TRACE labels methods=2 modules=6 sha256=e78b84d9af09b976e06a3df086f3a11f249f9b538414abafe1cd2246caac230a' ;;
    pdf) echo 'TRACE pdf methods=4 modules=6 sha256=ac8840b948654d6e36e2b2021fff5bbff9d0912b898708e4af10b1b13bcd0731' ;;
  esac
  grep -E '^(ORIGIN |TRACE |GATE |PASS )' "$before.raw"
done
python3 -IB /work/control/subset.py after
