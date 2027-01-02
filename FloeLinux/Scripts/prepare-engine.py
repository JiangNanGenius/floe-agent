#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Prepare the pinned shared Swift tool engine in a new private staging tree."""

import importlib.util
import shutil
import sys
from pathlib import Path

repo = Path(__file__).resolve().parents[2]
source = (Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else repo) / "FloeWindows/Core"
dest = Path(sys.argv[1]).resolve()
dest.mkdir(parents=True, exist_ok=False)
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("shared", source / "prepare.py")
shared = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shared)
shared.GENERATED = str(dest / "Generated")
if shared.main([]):
    sys.exit(1)
for name in ["Sources", "Tests"]:
    shutil.copytree(source / name, dest / name)
# Linux uses the Linux CLI's toolchain and swift-asn1 pin. Keep the layout
# <stage>/FloeLinux/Engine so the vendored Crypto relative path is unchanged.
manifest = (source / "Package.swift").read_text()
assert manifest.startswith("// swift-tools-version: 6.4")
(dest / "Package.swift").write_text(
    manifest.replace("swift-tools-version: 6.4", "swift-tools-version: 6.2", 1).replace(
        "#if os(Windows)", "#if os(Windows) || os(Linux)"
    )
)
shutil.copyfile(repo / "FloeLinux/Package.resolved", dest / "Package.resolved")


# Apply only to the generated copy, after the shared pin check. Linux has
# no Apple app group. Use the shared bounded delegate for SSE on corelibs.
def patch(path, old, new, count):
    file = dest / "Generated/Sources" / path
    contents = file.read_text()
    if contents.count(old) != count:
        raise RuntimeError(f"Review Linux projection for {path}")
    file.write_text(contents.replace(old, new))


patch("FloeCore/WidgetTaskSnapshot.swift", "#if os(Windows)", "#if os(Windows) || os(Linux)", 1)
provider = "FloeProviders/ProviderAdapter.swift"
patch(provider, "#if os(Linux)", "#if false", 2)
patch(provider, "os(Windows) || os(macOS)", "os(Windows) || os(macOS) || os(Linux)", 4)

# Reuse the shared wire adapters, approval service and swift-crypto trust root.
shutil.copyfile(Path(__file__).with_name("LinuxDesktopServices.swift"),
                dest / "Sources/FloeWindowsCore/LinuxDesktopServices.swift")
package = dest / "Package.swift"
contents = package.read_text()
anchor = '"FloeDesktopResults", "FloeSecurity", "FloeApproval",'
assert contents.count(anchor) == 1
package.write_text(contents.replace(anchor, anchor + ' .product(name: "Crypto", package: "swift-crypto"),'))
main = dest / "Sources/FloeCoreHost/main.swift"
contents = main.read_text()
anchor = "let writer = StdoutWriter()"
assert contents.count(anchor) == 1
main.write_text(contents.replace(anchor, anchor + """
if CommandLine.arguments.count == 2, ["--desktop-models", "--verify-hub"].contains(CommandLine.arguments[1]) {
    let hub = CommandLine.arguments[1] == "--verify-hub"
    let limit = hub ? 4194368 : 65536
    var bytes = Data()
    while bytes.count <= limit {
        let block = FileHandle.standardInput.readData(ofLength: limit + 1 - bytes.count)
        if block.isEmpty { break }
        bytes.append(block)
    }
    guard bytes.count <= limit else { exit(1) }
    do {
        if hub {
            guard try HostRunService.verifyHub(bytes) else { exit(1) }
            writer.writeLine("verified")
        } else {
            writer.writeLine(try await HostRunService.linuxModels(bytes))
        }
        exit(0)
    } catch { exit(1) }
}
"""))

# Linux requires an actual reviewer verdict for every opt-in document review.
# A desktop "routine" classification alone must never authorize a write.
approval = dest / "Sources/FloeWindowsCore/DesktopApproval.swift"
contents = approval.read_text()
assert contents.count('return "routine"') == 1
approval.write_text(contents.replace('return "routine"', 'break'))

# The ASR URLSession lacks the delegate required by StreamingTransport.collect
# on corelibs. Keep bounded reads, ephemeral state and same-origin redirects.
patch("FloeProviders/ModelDiscovery.swift", "private static let session = ASRTransportSecurity.makeHTTPSession()",
      "private static let session = ProviderTransport.streamingEphemeralSession", 1)

# The Linux host names edits and questions differently. Classify completed
# actions as progress without changing how they are authorized or dispatched.
core = dest / "Sources/FloeWindowsCore"
progress = core / "DesktopToolProgress.swift"
contents = progress.read_text()
anchor = "private static let mutations: Set<String> = ["
assert contents.count(anchor) == 1
progress.write_text(contents.replace(anchor, anchor + '\n        "files.create", "files.edit", "user.question",'))

# Each Worker starts its own engine with a host-selected policy. Preserve the
# existing ceilings for goal/review, scheduled turns and manual recovery.
engine = core / "ProviderRunEngine.swift"
contents = engine.read_text()
for anchor, replacement in [
    ("var started = false", """let limited = ProcessInfo.processInfo.environment["FLOE_LIMITED_TURN"] == "1"
        var rounds = 0, reads = 0
        var started = false"""),
    ("started = true", """if limited {
                rounds += 1
                guard rounds <= 32 else { emit(.error("maximum tool rounds exceeded")); return }
            }
            started = true"""),
    ("!seen.contains(call.id),", "(!limited || seen.count < 128), !seen.contains(call.id),"),
    ("result = try await results.read(call)", """if limited {
                        reads += 1
                        guard reads <= 32 else { emit(.error("maximum result reads exceeded")); return }
                    }
                    result = try await results.read(call)"""),
]:
    if contents.count(anchor) != 1:
        raise RuntimeError(f"Review Linux turn policy for {anchor}")
    contents = contents.replace(anchor, replacement)
engine.write_text(contents)
