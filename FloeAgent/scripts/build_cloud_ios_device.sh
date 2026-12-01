#!/usr/bin/env bash
set -euo pipefail
cd "${1:-$(dirname "$0")/..}"

: "${RUNNER_TEMP:?requires an isolated cloud runner}"
: "${SOURCE_SHA:?requires the frozen source SHA}"
test "$(git rev-parse HEAD)" = "$SOURCE_SHA"
test "$(uname -m)" = arm64
xcodebuild -version | grep -Fx 'Build version 27B52'
test "$(xcrun --sdk iphoneos --show-sdk-version)" = 27.2

export FLOE_SPM_CACHE_ROOT="$RUNNER_TEMP/floe-spm"
export PYTHONDONTWRITEBYTECODE=1
brew install xcodegen automake cmake ninja
xcodebuild -downloadComponent MetalToolchain
python3 scripts/prime_shell_artifact_cache.py --cache-dir "$FLOE_SPM_CACHE_ROOT/artifacts"
bash scripts/bootstrap_native_components.sh
cad_developer=/Applications/Xcode_27.1.app/Contents/Developer
DEVELOPER_DIR="$cad_developer" xcodebuild -version | grep -Fx 'Build version 27A9275'
env -u FLOECAD_LOCAL_RELINK DEVELOPER_DIR="$cad_developer" python3 ThirdParty/FloeCADKit/bootstrap.py
env -u FLOECAD_LOCAL_RELINK DEVELOPER_DIR="$cad_developer" python3 ThirdParty/FloeCADKit/bootstrap.py --release-check
python3 scripts/fonts/fetch_fonts.py --check || python3 scripts/fonts/fetch_fonts.py
python3 scripts/fonts/fetch_fonts.py --check
bash scripts/gen_project.sh
python3 scripts/audit_native_runtime_free.py --project
bash scripts/pin_check.sh
python3 scripts/tests/test_dash_framework_provenance.py

simulation=Modules/FloeSimulationKit
if ! python3 "$simulation/Native/verify_apple.py" --check; then
    rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
    python3 "$simulation/Native/Physics/build_apple.py" --build-root "$RUNNER_TEMP/floe-rapier"
    python3 "$simulation/Native/Fields/MFEM/build_native.py" --platform all
    python3 "$simulation/Native/Fields/MFEM/build_native.py" --package
    python3 "$simulation/Native/Geometry/build_native.py" --platform all
    python3 "$simulation/Native/Geometry/build_native.py" --package
fi
python3 "$simulation/Native/verify_apple.py" --check

canonical_lock="$RUNNER_TEMP/FloeCanonicalPackage.resolved"
git show HEAD:FloeAgent/Package.resolved > "$canonical_lock"
bash scripts/resolve_xcode_dependencies.sh --project FloeAgent.xcodeproj --scheme FloeAgent \
    --configuration Release --destination 'generic/platform=iOS' \
    --package-cache-path "$FLOE_SPM_CACHE_ROOT" --derived-data-path "$RUNNER_TEMP/FloeCloudDeviceDerivedData" \
    --resolved-file Package.resolved --canonical-lock "$canonical_lock" \
    --xcode-lock FloeAgent.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved \
    --project-yml project.yml --log-dir "$RUNNER_TEMP/floe-dependency-diagnostics" --max-attempts 3

xcodebuild -packageCachePath "$FLOE_SPM_CACHE_ROOT" -onlyUsePackageVersionsFromResolvedFile \
    -project FloeAgent.xcodeproj -scheme FloeAgent -configuration Release -sdk iphoneos27.2 \
    -destination 'generic/platform=iOS' -derivedDataPath "$RUNNER_TEMP/FloeCloudDeviceDerivedData" \
    -jobs 6 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' \
    COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf-with-dsym build

python3 "$simulation/Native/verify_apple.py" --check
mkdir "$RUNNER_TEMP/native-input-manifests"
for component in FloeRapierNative FloeFieldsNative FloeMeshingNative; do
    manifest="$simulation/Vendor/$component.manifest.json"
    cp "$manifest" "$RUNNER_TEMP/native-input-manifests/"
    # These build products carry freshly verified fingerprints. Keep them
    # alongside the device receipt and restore the tracked source copy.
    git restore --source=HEAD -- "$manifest"
done
git diff --exit-code HEAD -- .
