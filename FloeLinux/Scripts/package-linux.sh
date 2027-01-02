#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Local unpack-and-run bundle. Invoke in a trusted Linux build environment.
set -euo pipefail
cd "$(dirname "$0")/.."
# Existing one-argument callers keep the original archive and directory names.
prefix=floe-linux
if [[ "${1:-}" == --release-names ]]; then
    shift
    if [[ -n "${FLOE_DEVICE_BIN:-}" ]]; then
        prefix=floe-linux-desktop
    else
        prefix=floe-linux-cli
    fi
fi
[[ "$(uname -s)" == Linux && $# == 1 ]] || { echo "Usage on Linux: $0 [--release-names] OUTPUT_DIRECTORY" >&2; exit 2; }
command -v patchelf >/dev/null
bash Scripts/verify-upstream.sh
jobs=${FLOE_BUILD_JOBS:-6}
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid FLOE_BUILD_JOBS" >&2; exit 2; }
swift build -c release --jobs "$jobs" --force-resolved-versions --product floe-linux
bin=$(swift build -c release --show-bin-path)
version=$("$bin/floe-linux" --version)
name="$prefix-$version-$(uname -m)"
mkdir -p "$1"
out=$(realpath "$1")
[[ ! -e "$out/$name.tar.gz" && ! -e "$out/$name.tar.gz.sha256" ]] || { echo "Bundle already exists" >&2; exit 1; }
stage=$(mktemp -d "$out/.bundle.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
dest="$stage/$name"
mkdir -p "$dest/licenses"
install -m 755 "$bin/floe-linux" "$bin/libCrypto.so" "$dest/"
swift_root=$(dirname "$(dirname "$(realpath "$(command -v swift)")")")
runtime="$swift_root/lib/swift/linux"
ldd "$bin/floe-linux" > "$stage/linkage"
while read -r library arrow location rest; do
    if [[ "$arrow" == '=>' && "$location" == "$runtime/"* ]]; then
        install -m 755 "$location" "$dest/$library"
    fi
done < "$stage/linkage"
for file in "$dest/floe-linux" "$dest/libCrypto.so"; do
    strip --strip-debug "$file"
    patchelf --set-rpath '$ORIGIN' "$file"
done
cli=floe-linux
if [[ -n "${FLOE_DEVICE_BIN:-}" ]]; then
    cli=floe-linux-core
    install -m755 "$FLOE_DEVICE_BIN/FloeCoreHost" "$FLOE_DEVICE_BIN/libfloe_link_native.so" "$dest/"
    cp -R "$FLOE_DEVICE_BIN/FloeWindowsCore_FloeSecurity.resources" "$dest/"
    mv "$dest/floe-linux" "$dest/floe-linux-core"
    install -m755 Scripts/floe-linux "$dest/"
    mkdir "$dest/Device"
    install -m644 Device/*.py "$dest/Device/"
    install -m644 Scripts/floe-linux.service DEVICE.md "$dest/"
    bash Scripts/stage-workbench.sh "$dest"
    install -m644 ../FloeWindows/Core/Licenses/ZXing-Cpp.txt "$dest/licenses/"
    cmp ../FloeWindows/Core/Licenses/ZXing-Cpp.txt "$dest/licenses/ZXing-Cpp.txt"
    ldd "$FLOE_DEVICE_BIN/FloeCoreHost" >"$stage/engine-linkage"
    while read -r library arrow location rest; do
        if [[ "$arrow" == '=>' && "$location" == "$runtime/"* ]]; then
            install -m755 "$location" "$dest/$library"
        fi
    done <"$stage/engine-linkage"
    patchelf --set-rpath '$ORIGIN' "$dest/FloeCoreHost"
    for file in FloeCoreHost libfloe_link_native.so; do
        env -u LD_LIBRARY_PATH ldd "$dest/$file" >"$stage/$file.libs"
        ! grep -F -e 'not found' -e "$runtime/" "$stage/$file.libs" || exit 1
    done
    env -u LD_LIBRARY_PATH "$dest/floe-linux" device --help >/dev/null
    env -u LD_LIBRARY_PATH /usr/bin/python3 -IB - "$dest" <<'PYTHON'
import sys
from pathlib import Path
bundle = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(bundle / "Device"))
import temporary_provider
if not temporary_provider.available(bundle / "FloeCoreHost"):
    raise SystemExit("FloeCoreHost temporary chat handshake failed")
PYTHON
else
    bash Scripts/stage-tools.sh "$dest"
fi
/usr/bin/python3 -IB Scripts/stage-cli-providers.py "$dest"
cp README.md "$dest/"
mkdir -p "$dest/Scripts"
install -m 755 Scripts/model-smoke-once.py "$dest/Scripts/"
cp ../LICENSE "$dest/licenses/Floe.txt"
cp "$swift_root/share/swift/LICENSE.txt" "$dest/licenses/Swift.txt"
for notice in LICENSE NOTICE; do
    cp "../FloeAgent/ThirdParty/swift-crypto/$notice.txt" "$dest/licenses/Crypto-$notice.txt"
    cp ".build/checkouts/swift-asn1/$notice.txt" "$dest/licenses/ASN1-$notice.txt"
done
cp ../FloeAgent/ThirdParty/swift-crypto/FLOE_PATCHES.md "$dest/licenses/"
env -u LD_LIBRARY_PATH ldd "$dest/$cli" > "$stage/packaged-linkage"
cat "$stage/packaged-linkage"
if grep -F -e 'not found' -e "$runtime/" -e "$bin/" "$stage/packaged-linkage"; then
    echo "Unresolved or build-local dependency" >&2
    exit 1
fi
[[ "$(env -u LD_LIBRARY_PATH "$dest/floe-linux" --version)" == "$version" ]]
tar -C "$stage" -czf "$stage/$name.tar.gz" "$name"
(cd "$stage" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")
mv "$stage/$name.tar.gz" "$stage/$name.tar.gz.sha256" "$out/"
