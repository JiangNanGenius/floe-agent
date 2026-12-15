#!/bin/bash
# Run via select_test_simulator.py --canonical --with-lock. Install only the synthetic probe.
set -euo pipefail
: "${FLOE_SIMULATOR_UDID:?Use select_test_simulator.py --canonical --with-lock}"
: "${PAIR_DERIVED_DATA:?Provide an isolated directory for the Pair build}"
products="$PAIR_DERIVED_DATA/Build/Products"
udid="$FLOE_SIMULATOR_UDID"
bundle=org.floeagent.test.syntheticpair68
booted=0;installed=0
function cleanup_floe_pair {
 if [[ "$installed" = 1 ]];then xcrun simctl uninstall "$udid" "$bundle"; fi
 if [[ "$booted" = 1 ]];then xcrun simctl shutdown "$udid"; fi
}
trap cleanup_floe_pair EXIT
if ! xcrun simctl list devices booted |grep -Fq "$udid";then xcrun simctl boot "$udid";booted=1;fi
xcrun simctl bootstatus "$udid" >/dev/null
if xcrun simctl get_app_container "$udid" "$bundle" data >/dev/null 2>&1;then echo 'existing installation';exit 1;fi
xcrun simctl install "$udid" "$products/Debug-iphonesimulator/PadPeer.app"
installed=1
folder="$(xcrun simctl get_app_container "$udid" "$bundle" data)/Documents"
mkdir -p "$folder"
xcrun simctl launch "$udid" "$bundle"
"$products/Debug/MacPeer" "$folder"
for i in {1..40};do if test -f "$folder/pad.result";then break;fi;sleep .25;done
for side in mac pad;do printf '%s ' "$side";cat "$folder/$side.result" || true;echo;done
test "$(cat "$folder/pad.result")" = passed && test "$(cat "$folder/mac.result")" = passed
