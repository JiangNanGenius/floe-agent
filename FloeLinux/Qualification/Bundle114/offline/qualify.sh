#!/bin/bash
# Run only in the assigned disposable Debian lab after the original dependency and material checks.
set -euo pipefail
umask 077
[[ $EUID == 0 && $# == 1 && ${FLOE_DISPOSABLE_QA:-} == 1 && $(uname -sm) == 'Linux x86_64' ]]
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
[[ -z ${SSH_AUTH_SOCK:-} && -z "${LD_PRELOAD+x}" && -z "${LD_LIBRARY_PATH+x}" ]]
F=$(realpath -e "$(dirname "$0")/..")
W=$1
[[ $W =~ ^/var/tmp/floe-[A-Za-z0-9._-]+$ && $(realpath -e "$W") == "$W" ]]
[[ $(stat -c %u "$W") == 0 && ! -w "$F/offline/qualify.sh" ]]
cd "$F"
sha256sum --strict --quiet -c SHA256SUMS
# Controller and root-only scripts must be the exact selected copies.
for rel in private-run private-isolate drop.py; do
  [[ ! -L $W/$rel && $(stat -c %u "$W/$rel") == 0 ]]
  cmp "offline/$rel" "$W/$rel"
done
for phase in prep engine stage audit audit2 apply gui;do
  test ! -e "$W/$phase.out"
  cmp "controllers/$phase" "$W/controllers/$phase"
done
for f in gate.py gtk.py; do cmp "controllers/$f" "$W/controllers/$f"; done
for dir in rootfs work work/qa work/repo work/prior work/mirror work/check work/controllers work/cli-build work/repo/FloeLinux/.build work/schemas work/home work/log work/tmp;do
  [[ -d "$W/$dir" && $(realpath -e "$W/$dir") == "$W/$dir" ]]
done
for fresh in stage gui cli unpack prior/unpack;do
  [[ ! -e "$W/work/$fresh" && ! -L "$W/work/$fresh" ]]
done
[[ -z $(find "$W/work/cli-build" "$W/work/repo/FloeLinux/.build" -mindepth 1 -print -quit) ]]
[[ -f "$W/transfer.tgz" && ! -L "$W/transfer.tgz" ]]
d=$(sha256sum "$W/transfer.tgz")
sz=$(stat -c %s "$W/transfer.tgz")
sed -e "s/@NEW_ARCHIVE_SHA256@/${d%% *}/" -e "s/@NEW_ARCHIVE_SIZE@/$sz/" offline/verify-input.in | cmp - "$W/verify-input"
# Never execute a script from the extracted input as root.
setpriv --reuid=61921 --regid=61921 --clear-groups --no-new-privs --bounding-set=-all --inh-caps=-all --ambient-caps=-all env -i PATH="$PATH" LC_ALL=C W="$W" /bin/bash "$W/verify-input"
for phase in prep engine stage audit audit2 apply gui;do
  echo "BEGIN $phase"
  if ! /bin/bash "$W/private-run" "$W" "$phase"; then
    python3 -IB /suite/diagnose.py "$W" "$phase"
    exit 74
  fi
  case "$phase" in
    prep) marker=CHECK_PASS ;;
    engine) marker=HOST_PASS ;;
    stage) marker=ASSEMBLY_OK ;;
    audit) marker=AUDIT_OK ;;
    audit2) marker=APP94_MATCH ;;
    apply) marker=UPGRADES_OK ;;
    gui) marker=GUI_COMPLETE ;;
  esac
  grep -Fx "$marker" "$W/$phase.out"
  grep -E '^GATE (prep|engine|stage|audit2?|apply|gui) uid=61921 caps=0 nnp=1 readonly=1 netns=lo-only routes=0 seccomp families ' "$W/$phase.out"
  if [[ $phase == audit2 ]]; then
    (cd "$W/work"; sha256sum gui/floe-linux-desktop-1.1.4-x86_64.tar.gz{,.sha256} cli/floe-linux-cli-1.1.4-x86_64.tar.gz{,.sha256}) >"$W/audited"
  fi
  if [[ $phase == gui ]]; then
    for lang in zh en; do grep -Fx "PASS $lang unexpected=0" "$W/$phase.out"; done
    [[ $(grep -Fxc 'TRACE project_tooltips=0 detached=2 revoked=1 regranted=1' "$W/$phase.out") == 2 ]]
    echo TOOLTIP_GUARD_BOTH_OK
  fi
done
for marker in cli_up_down_pass gui_up_down_pass menu_conflict_install_rollback_pass;do
  grep -Fx "$marker" "$W/apply.out"
done
! pgrep -u 61921 >/dev/null || exit 71
echo DUAL_BUNDLE_QA_OK
