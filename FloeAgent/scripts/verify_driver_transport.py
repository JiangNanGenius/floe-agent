#!/usr/bin/env python3
"""Check Floe's DriverKit payload at each packaging boundary.

Profiles and dSYMs stay private. The signed IPA check compares code, not
link-edit data or the complete executable hash, which change when signing.
Signature trust and entitlement checks belong to sign_app_store_extensions.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import stat
import struct
import subprocess
import uuid
import zipfile


NAME = "FloeUSBSerialDriver"
IDENTIFIER = "org.floeagent.ios." + NAME
BUNDLE = "SystemExtensions/" + IDENTIFIER + ".dext"
SYMBOLS = NAME + ".dext.dSYM"
MARKER = "FloeUSBSerialDriverEmbedded"
SIGNING = {"embedded.mobileprovision", "embedded.provisionprofile", "_CodeSignature"}
# Pin the complete 21 personalities, not just the VID/PIDs. The unit test
# compares this with Driver-Info.plist from the reviewed source checkout.
PERSONALITIES_SHA256 = "f5b1277cfa3fac9d857aa4f062421917c12c26bc53b62cbafe2e73df43e58c33"


def require(ok, message):
    if not ok:
        raise ValueError("USB DriverKit: " + message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def executable_info(binary, signed):
    """Read a bounded arm64 thin Mach-O on either macOS or the release runner."""
    require(len(binary) >= 32, "truncated Mach-O")
    magic, cpu, _, kind, count, size = struct.unpack_from("<6I", binary)
    require((magic, cpu, kind) == (0xfeedfacf, 0x0100000c, 2), "expected arm64 MH_EXECUTE")
    offset, end = 32, 32 + size
    require(end <= len(binary) and count <= 4096, "invalid load command table")
    ids, platforms, code, signatures = [], [], [], []
    for _ in range(count):
        require(offset + 8 <= end, "truncated load command")
        cmd, length = struct.unpack_from("<II", binary, offset)
        require(length >= 8 and length % 8 == 0 and offset + length <= end, "bad load command size")
        if cmd == 0x1b:  # LC_UUID
            require(length == 24, "bad UUID")
            ids.append(str(uuid.UUID(bytes=binary[offset + 8:offset + 24])).upper())
        elif cmd == 0x32:  # LC_BUILD_VERSION
            require(length >= 24, "bad platform command")
            platforms.append(struct.unpack_from("<II", binary, offset + 8))
        elif cmd == 0x19:  # LC_SEGMENT_64
            require(length >= 72, "truncated segment")
            sections, = struct.unpack_from("<I", binary, offset + 64)
            require(length == 72 + 80 * sections, "bad section count")
            for section in range(offset + 72, offset + length, 80):
                name, segment, _, extent, start = struct.unpack_from("<16s16sQQI", binary, section)
                if segment.rstrip(b"\0") == b"__TEXT" and name.rstrip(b"\0") == b"__text":
                    require(start >= end and extent and start + extent <= len(binary), "bad code section")
                    code.append(sha(binary[start:start + extent]))
        elif cmd == 0x1d:  # LC_CODE_SIGNATURE
            require(length == 16, "bad signature command")
            pos, extent = struct.unpack_from("<II", binary, offset + 8)
            require(pos >= end and extent and pos + extent <= len(binary), "bad signature extent")
            signatures.append(pos)
        offset += length
    require(offset == end and len(ids) == len(code) == 1 and int(ids[0].replace("-", ""), 16), "missing/duplicate code or UUID")
    require(platforms == [(10, 25 << 16)], "expected DriverKit 25.0 deployment target")
    require(len(signatures) == int(signed), "unexpected signature state")
    return {"uuid": ids[0], "text_sha256": code[0], "executable_sha256": sha(binary)}


def inspect(host, paths, read, *, signed=False):
    if not signed:
        require(not any(SIGNING.intersection(path.split("/")) for path in paths), "signing material in unsigned app")
    require(not any(SYMBOLS in path.split("/") for path in paths), "driver symbols in app")
    drivers = set()
    for path in paths:
        for index, component in enumerate(path.split("/")):
            if component.lower().endswith(".dext"):
                drivers.add("/".join(path.split("/")[:index + 1]))
    system = {path for path in paths if path.split("/")[0] == "SystemExtensions"}
    if MARKER not in host and not drivers and not system:
        return None  # pre-DriverKit releases
    require(host.get(MARKER) is True and drivers == {BUNDLE}, "host flag and exact driver path required")
    require(host.get("CFBundleIdentifier") == "org.floeagent.ios", "host identifier mismatch")
    allowed = {"Info.plist", NAME, "en.lproj", "zh-Hans.lproj",
               "en.lproj/InfoPlist.strings", "zh-Hans.lproj/InfoPlist.strings"}
    if signed:
        allowed.update({"embedded.provisionprofile", "_CodeSignature", "_CodeSignature/CodeResources"})
        for name in ("embedded.provisionprofile", "_CodeSignature/CodeResources"):
            require(read(BUNDLE + "/" + name, 8 << 20), "missing signed bundle evidence")
    require(system <= {"SystemExtensions", BUNDLE} | {BUNDLE + "/" + name for name in allowed},
            "unexpected file in SystemExtensions")
    raw = read(BUNDLE + "/Info.plist", 1 << 20)
    info = plistlib.loads(raw)
    require(isinstance(info, dict), "invalid Info.plist")
    for key, value in {
        "CFBundleIdentifier": IDENTIFIER, "CFBundlePackageType": "DEXT",
        "CFBundleExecutable": NAME, "DTPlatformName": "driverkit",
        "OSMinimumDriverKitVersion": "25.0", "FloeUSBMinimumDriverKitVersion": "25.0", "FloeUSBWireVersion": 1,
        "CFBundleVersion": host.get("CFBundleVersion"),
        "CFBundleShortVersionString": host.get("CFBundleShortVersionString"),
    }.items():
        require(value and info.get(key) == value and type(info[key]) is type(value), "mismatched " + key)
    matches = info.get("IOKitPersonalities")
    require(isinstance(matches, dict) and len(matches) == 21 and
            sha(json.dumps(matches, sort_keys=True, separators=(",", ":")).encode()) == PERSONALITIES_SHA256,
            "USB interface allowlist changed")
    binary = read(BUNDLE + "/" + NAME, 64 << 20)
    return {"bundle_id": IDENTIFIER, "path": BUNDLE, "interfaces": len(matches),
            "version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
            "info_sha256": sha(raw), **executable_info(binary, signed)}


def inspect_app(app):
    def read(name, limit):
        path = app / name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size <= limit, "missing or unsafe " + name)
        if name == BUNDLE + "/" + NAME:
            require(path.stat().st_mode & 0o111, "driver not executable")
        return path.read_bytes()

    host = plistlib.loads(read("Info.plist", 1 << 20))
    system = app / "SystemExtensions"
    require(not app.is_symlink() and not system.is_symlink()
            and not any(item.is_symlink() for item in system.rglob("*")), "linked driver")
    return inspect(host, [item.relative_to(app).as_posix() for item in app.rglob("*")], read)


def inspect_archive(archive, *, signed=False):
    names = archive.namelist()
    apps = {name.split("/")[1] for name in names if name.startswith("Payload/") and name.count("/") >= 2
            and name.split("/")[1].endswith(".app")}
    require(len(apps) == 1, "expected exactly one app")
    prefix = "Payload/" + apps.pop() + "/"
    require(not any(".dext/" in item.lower() and not item.startswith((prefix, "__MACOSX/")) for item in names),
            "driver outside app")
    paths = [name[len(prefix):].rstrip("/") for name in names if name.startswith(prefix)]
    require(len(set(paths)) == len(paths), "duplicate archive members")
    require(not any("\\" in path or ".." in path.split("/") for path in paths), "unsafe archive member")
    require(not any(entry.filename.startswith(prefix + "SystemExtensions/") and stat.S_ISLNK(entry.external_attr >> 16)
                    for entry in archive.infolist()), "linked driver member")

    def read(name, limit):
        try:
            entry = archive.getinfo(prefix + name)
        except KeyError:
            raise ValueError("USB DriverKit: missing " + name) from None
        mode = entry.external_attr >> 16
        require(not entry.is_dir() and not stat.S_ISLNK(mode) and entry.file_size <= limit, "unsafe " + name)
        if name == BUNDLE + "/" + NAME:
            require(mode & 0o111, "driver not executable")
        return archive.read(entry)

    host = plistlib.loads(read("Info.plist", 1 << 20))
    return inspect(host, paths, read, signed=signed)


def bind_symbols(report, symbols):
    dwarf = symbols / SYMBOLS / "Contents/Resources/DWARF" / NAME
    require(dwarf.is_file() and dwarf.resolve() == symbols.parent.resolve() / dwarf.relative_to(symbols.parent),
            "missing or linked driver dSYM")
    output = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", str(dwarf)], text=True)
    require(len(output.splitlines()) == 1 and output.startswith("UUID: " + report["uuid"] + " (arm64) "),
            "driver dSYM UUID mismatch")
    return dict(report, dsym_uuid=report["uuid"], dsym_sha256=sha(dwarf.read_bytes()))


def verify_transport(root, signed_ipa=None):
    expected = json.loads((root / "provenance.json").read_text()).get("usb_serial_driver")
    if signed_ipa:
        with zipfile.ZipFile(signed_ipa) as archive:
            actual = inspect_archive(archive, signed=True)
    else:
        apps = list((root / "Payload").glob("*.app"))
        require(len(apps) == 1, "expected exactly one app")
        actual = inspect_app(apps[0])
    if actual:
        actual = bind_symbols(actual, root / "symbols")
        if signed_ipa and expected:
            # Resigning updates link-edit and the plist serialization.
            for key in ("executable_sha256", "info_sha256"):
                actual.pop(key)
                expected.pop(key)
    require(actual == expected, "payload does not match private provenance")
    return actual


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--transport", type=Path)
    mode.add_argument("--unsigned-ipa", type=Path)
    parser.add_argument("--signed-ipa", type=Path)
    args = parser.parse_args()
    if args.signed_ipa and not args.transport:
        parser.error("--signed-ipa requires --transport")
    if args.transport:
        report = verify_transport(args.transport.resolve(), args.signed_ipa)
    else:
        with zipfile.ZipFile(args.unsigned_ipa) as ipa:
            report = inspect_archive(ipa)
    print(json.dumps(report, sort_keys=True))
