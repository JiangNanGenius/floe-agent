# Mac and iPad sync probe

Run with XcodeGen, the local iOS Simulator runtime and the pinned simulator config.
This probe uses two isolated processes and only synthetic data. It never installs the production app.
Public loopback endpoints and readiness markers are exchanged through the test container.
The transport must carry both history payloads and all file data.

From the repository root, create the generated project in an ignored build directory.

```sh
export PAIR_DERIVED_DATA="$(mktemp -d "$PWD/Local/Artifacts/mac-ipad-pair.XXXXXX")"
xcodegen generate --spec FloeMac/Tests/SyncPair/project.yml --project "$PAIR_DERIVED_DATA" --use-cache
for target in MacPeer PadPeer; do
  destination='platform=macOS,arch=arm64'
  if [ "$target" = PadPeer ]; then destination='generic/platform=iOS Simulator'; fi
  xcodebuild -project "$PAIR_DERIVED_DATA/Pair.xcodeproj" -scheme "$target" -jobs 2 \
    -configuration Debug -derivedDataPath "$PAIR_DERIVED_DATA" -destination "$destination" ARCHS=arm64 build || exit 1
done
python3 FloeAgent/scripts/select_test_simulator.py --canonical --with-lock bash FloeMac/Tests/SyncPair/run.sh
```

Expected receipts are `mac passed` and `pad passed`. The driver removes its probe and only shuts down the simulator if the driver booted it.
