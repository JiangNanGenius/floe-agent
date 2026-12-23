"""Decode Windows remote-control samples with the repository's actual Swift v1 codecs."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

source = Path(__file__).resolve().parents[2] / "FloeDeviceLink/Sources/FloeDeviceSync"
wire = (source / "DeviceRemoteControl.swift").read_text(encoding="utf-8")
domain = wire.split("/// Mac host boundary", 1)[0].replace("import FloeDeviceLink\n", "")
error = (source / "DeviceHistorySync.swift").read_text(encoding="utf-8").split("public enum DeviceHistorySyncError:", 1)[1].split("\n}", 1)[0]
codec = domain + "\npublic enum DeviceHistorySyncError:" + error + "\n}\nenum DeviceRemoteWire {" + wire.split("enum DeviceRemoteWire {", 1)[1]
check = """
struct Sample: Decodable {
    let request: DeviceRemoteControlRequest
    let response: DeviceRemoteControlResponse
}
let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
guard samples.count >= 8 else { fatalError("Incomplete remote-control coverage") }
for sample in samples {
    let request = try sample.request.validated()
    _ = try sample.response.validated(for: request)
}
print("Swift DeviceRemoteControl v1 accepted", samples.count, "Windows exchanges")
"""
with tempfile.TemporaryDirectory() as scratch:
    main = Path(scratch) / "main.swift"
    main.write_text(codec + "\n" + check, encoding="utf-8")
    binary = Path(scratch) / ("codec.exe" if os.name == "nt" else "codec")
    subprocess.run(["swiftc", "-module-cache-path", str(Path(scratch) / "cache"), str(main), "-o", str(binary)], check=True)
    subprocess.run([str(binary), sys.argv[1]], check=True)
