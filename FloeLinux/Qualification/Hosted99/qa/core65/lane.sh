#!/bin/bash
set -euo pipefail
umask 077
ulimit -c 0
D=$PWD
export LC_ALL=C
[[ $EUID == 0 && $$ == 1 && $D =~ ^/var/tmp/floe-dc-unit-[a-z0-9_]{8}$ ]]
exec 3<&0 4>&1 </dev/null >&2
rc=0
source ./ctrl/precheck.sh >gate.out 2>gate.err 3<&- 4>&- || rc=$?
source ./ctrl/compare.guard 3<&- 4>&-
echo GATE_OK
Jworker /usr/bin/python3 -IB ./sysroot.py 3<&- 4>&-
if ! /bin/bash ./runD "$D" probe 3<&- 4>&-;then
  grep -E '^  File "/work/control/probe.py", line [0-9]+,' probe.out >&2 || :
  exit 84
fi
if [[ ! -s probe.out ]];then exit 84;fi
grep -Fxq 'PROBE_OK python=3.11 sqlite_interrupt=1 ssl=1 landlock=1 ip=0' probe.out 3<&- 4>&-
echo PROBE_OK
(Jworker /usr/bin/python3 -IB ./receive.py; exit 0) <&3 >&4 3<&- 4>&-
exec 3<&- 4>&-
echo INPUT_OK
rc=0
/bin/bash ./runD "$D" unit || rc=$?
grep -E '^(TRACE |UNIT |GATE |PASS |MODULE |ORIGIN |MANIFEST |FIRST |STOP )' unit.out || exit 82
[[ $rc == 0 ]] || exit "$rc"
grep -Fxq 'MANIFEST before base=76 overlay=18 app=94 inputs=34 driver=8 follow=13' unit.out
grep -Fxq 'MANIFEST after base=76 overlay=18 app=94 inputs=34 driver=8 follow=13' unit.out
echo DONE
