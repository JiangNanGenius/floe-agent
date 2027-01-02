#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Output in a fresh directory. Caller controls the immutable dependency mirrors.
set -euo pipefail
[[ $(uname -s) == Linux && $# == 1 ]] || { echo "Usage: $0 NEW_STAGE" >&2; exit 2; }
stage=$(realpath -m "$1")
cd "$(dirname "$0")/../.."
jobs=${FLOE_BUILD_JOBS:-6}
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || exit 2
mkdir -m 700 "$stage"
bash FloeLinux/Scripts/stage-engine.sh "$stage/shared"
python3 -B FloeLinux/Scripts/prepare-engine.py "$stage/FloeLinux/Engine" "$stage/shared"
mkdir "$stage/FloeAgent"
ln -s "$PWD/FloeAgent/ThirdParty" "$stage/FloeAgent/ThirdParty"
swift build --package-path "$stage/FloeLinux/Engine" -c release --product FloeCoreHost --jobs "$jobs" --force-resolved-versions
bin=$(swift build --package-path "$stage/FloeLinux/Engine" -c release --show-bin-path)
cargo build --release --locked --jobs "$jobs" --target-dir "$stage/rust" --manifest-path FloeWindows/Link/native/floe-link-native/Cargo.toml
mkdir "$stage/bin"
install -m755 "$bin/FloeCoreHost" "$stage/rust/release/libfloe_link_native.so" "$stage/bin/"
cp -R "$bin/FloeWindowsCore_FloeSecurity.resources" "$stage/bin/"
