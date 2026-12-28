#!/usr/bin/env bash
# Only after verify-prior.sh and verify-new.sh in the isolated, offline lab.
set -euo pipefail
umask 077
test "${FLOE_DISPOSABLE_QA:-}" = 1
test "$(id -u)" != 0 && test "$(uname -sm)" = "Linux x86_64" || exit 91
cd /work
qa=/work/qa
desktop=/work/unpack/floe-linux-desktop-1.1.4-x86_64
cli=/work/unpack/floe-linux-cli-1.1.4-x86_64
prior=/work/prior/unpack
oldgui=$prior/floe-linux-desktop-1.1.3-x86_64
oldcli=$prior/floe-linux-cli-1.1.3-x86_64
scripts=/work/repo/FloeLinux/Scripts
for p in "$desktop" "$oldgui" "$cli" "$oldcli"; do test -x "$p/floe-linux"; done
export PATH=/usr/bin:/bin GSETTINGS_SCHEMA_DIR=/work/schemas GDK_PIXBUF_MODULE_FILE=/work/loaders
export GDK_BACKEND=x11 GTK_A11Y=none GSK_RENDERER=cairo GSETTINGS_BACKEND=memory
export NO_AT_BRIDGE=1 NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost
export TMPDIR=/work/qa114-tmp HOME=/work/qa114-home
mkdir -m700 "$TMPDIR" "$HOME" qa114-cli qa114-gui qa114-menu
unset DBUS_SESSION_BUS_ADDRESS SSH_AUTH_SOCK SSH_AGENT_PID XDG_DATA_HOME XDG_CONFIG_HOME XDG_RUNTIME_DIR
# Do not log subprocess messages, paths, payloads or tracebacks.
redact(){
 python3 -IB -c '
import sys,re
for text in sys.stdin:
 if text.startswith(("PASS bridge and execution modes.", "VERIFIED standalone CLI bridge selector","VERIFIED single owner + original scope","VERIFIED visible installed GTK window","PASS synthetic 1.1.3 -> 1.1.4")):
  print(text.split(",",1)[0].rstrip()[:68],flush=True)
 elif re.fullmatch("[A-Za-z]+(Error|Exception)",text.partition(":")[0].strip()):
  print("failed",text.partition(":")[0].strip(),flush=True)
'
}
(cd qa114-cli && python3 -IB "$qa/cliup.py" "$desktop" "$cli" "$scripts" "$oldcli") 2>&1 | redact
echo cli_up_down_pass
(cd qa114-gui && xvfb-run -a -s '-screen 0 1360x850x24 -nolisten tcp' python3 -IB "$qa/expanded.py" "$desktop" "$cli" "$scripts" "$oldgui") 2>&1 | redact
echo gui_up_down_pass
# Real menu installer, synthetic XDG tree. No overwrite of a conflicting launcher.
cd /work/qa114-menu
export HOME="$PWD" XDG_DATA_HOME="$PWD/data"
entry="$XDG_DATA_HOME/applications/org.floeagent.Workbench.desktop"
install_entry(){
 python3 -IB "$1/Scripts/install-desktop.py" >/dev/null
 test -f "$entry" && test ! -L "$entry" || exit 92
 grep -Fqx "Exec=\"$1/floe-linux\" desktop" "$entry"
 grep -Fqx "Icon=$1/public/brand.png" "$entry"
}
install_entry "$oldgui"
cp "$entry" previous.desktop
if python3 -IB "$desktop/Scripts/install-desktop.py" >/dev/null 2>conflict.txt; then exit 93; fi
grep -Fqx 'Launcher already exists / 已有不同的启动项' conflict.txt
cmp "$entry" previous.desktop
mv "$entry" saved.desktop
install_entry "$desktop"
install_entry "$desktop"
mv "$entry" current.desktop
mv saved.desktop "$entry"
cmp "$entry" previous.desktop
install_entry "$oldgui"
echo menu_conflict_install_rollback_pass
