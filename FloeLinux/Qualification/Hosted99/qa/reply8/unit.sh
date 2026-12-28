#!/bin/bash
# Run ONLY from the assigned disposable namespace after the isolated Debian root is locked.
set -euo pipefail
umask 077
[[ $EUID != 0 && ${FLOE_OFFLINE_DESKTOP_QA:-} = 1 && ! -e /work/lab/planqueue && ! -e /work/lab/reply_local ]]
cd /work
[[ -z ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} && -z ${SSH_AUTH_SOCK:-} ]]
[[ ! -w app && ! -w inputs && -d log && -d lab ]]
export PATH=/usr/bin:/bin LANG=C.UTF-8 LC_ALL=C.UTF-8
export FLOE_DISPOSABLE_QA=1
python3 -IB /work/control/subset.py before
ulimit -c 0
for stage in planqueue reply_local; do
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
    planqueue) expected=f5563407c86df76e7b6e6e2d73cd7c3fed82a48c61ba94495aadcf0c23869b37 ;;
    reply_local) expected=1472b7da7550f90d934b77c23300db79588567d1da1b9db9bbdedc596cd29ecf ;;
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
    planqueue) echo 'TRACE planqueue methods=6 modules=16 sha256=f5563407c86df76e7b6e6e2d73cd7c3fed82a48c61ba94495aadcf0c23869b37' ;;
    reply_local) echo 'TRACE reply_local methods=2 modules=16 sha256=1472b7da7550f90d934b77c23300db79588567d1da1b9db9bbdedc596cd29ecf' ;;
  esac
  grep -E '^(ORIGIN |TRACE |GATE |PASS )' "$before.raw"
done
python3 -IB /work/control/subset.py after
