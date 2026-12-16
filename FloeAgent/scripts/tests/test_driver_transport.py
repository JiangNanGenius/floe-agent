"""DriverKit archive regression checks with no account, distribution keys or device."""
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPTS = Path(__file__).resolve().parents[1]


def load(module):
    spec = importlib.util.spec_from_file_location(module, SCRIPTS / (module + ".py"))
    loaded = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(loaded)
    return loaded


driver = load("verify_driver_transport")
direct = load("verify_direct_unsigned_artifact")
SOURCE = SCRIPTS.parent / "Modules/FloeToolbox/DriverKit/Packaging/Driver-Info.plist"


def fixture():
    """Small structural fixture for non-Apple test runners."""
    platform = struct.pack("<6I", 0x32, 24, 10, 25 << 16, 27 << 16, 0)
    uuid = struct.pack("<II16s", 0x1b, 24, bytes(range(16)))
    section = bytearray(152)
    struct.pack_into("<II", section, 0, 0x19, 152)
    struct.pack_into("<I", section, 64, 1)
    struct.pack_into("<16s16sQQI", section, 72, b"__text", b"__TEXT", 0, 4, 32 + 24 + 24 + 152)
    commands = platform + uuid + section
    return struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 3, len(commands), 0, 0) + commands + b"code"


class DriverTransportTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.app = self.root / "Payload/Floe Agent.app"
        self.bundle = self.app / driver.BUNDLE
        self.bundle.mkdir(parents=True)
        self.binary = self.bundle / driver.NAME
        self.binary.write_bytes(fixture())
        self.binary.chmod(0o755)
        self.host = {"CFBundleIdentifier": "org.floeagent.ios", driver.MARKER: True,
                     "CFBundleVersion": "430", "CFBundleShortVersionString": "1.9.2"}
        self.info = plistlib.loads(SOURCE.read_bytes())
        self.info.update(CFBundleVersion="430", CFBundleShortVersionString="1.9.2",
                         DTPlatformName="driverkit", OSMinimumDriverKitVersion="25.0")
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.host))
        (self.bundle / "Info.plist").write_bytes(plistlib.dumps(self.info))
        self.ipa = self.root / "Floe-unsigned.ipa"

    def verify_public(self):
        with zipfile.ZipFile(self.ipa, "w") as archive:
            for item in self.app.rglob("*"):
                archive.write(item, item.relative_to(self.root))
        sidecar = self.ipa.with_suffix(".ipa.sha256")
        sidecar.write_text(driver.sha(self.ipa.read_bytes()) + "  " + self.ipa.name)
        return direct.verify_ipa(self.ipa, sidecar, {"bundle_id": "org.floeagent.ios",
                                                     "version": "1.9.2", "build": "430"})[1]

    def test_apple_90939_requires_identifier_as_wrapper_name(self):
        self.assertEqual(self.bundle.name, self.info["CFBundleIdentifier"] + ".dext")
        self.bundle.rename(self.bundle.with_name("FloeUSBSerialDriver.dext"))
        with self.assertRaisesRegex(ValueError, "exact driver path"):
            driver.inspect_app(self.app)

    def test_legacy_and_marker_consistency(self):
        del self.host[driver.MARKER]
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.host))
        with self.assertRaisesRegex(direct.VerificationError, "host flag"):
            self.verify_public()
        shutil.rmtree(self.bundle.parent)
        self.assertNotIn("usbSerialDriver", self.verify_public())
        (self.root / "provenance.json").write_text("{}")
        self.assertIsNone(driver.verify_transport(self.root))
        self.host[driver.MARKER] = True
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.host))
        with self.assertRaisesRegex(direct.VerificationError, "host flag"):
            self.verify_public()

    def test_archive_and_reviewed_interfaces(self):
        summary = self.verify_public()["usbSerialDriver"]
        self.assertEqual(summary, driver.inspect_app(self.app))
        self.assertEqual(summary["interfaces"], 21)
        self.assertEqual(summary["executable_sha256"], driver.sha(self.binary.read_bytes()))
        row = next(iter(self.info["IOKitPersonalities"].values()))
        row["bInterfaceNumber"] += 1
        (self.bundle / "Info.plist").write_bytes(plistlib.dumps(self.info))
        with self.assertRaisesRegex(direct.VerificationError, "allowlist"):
            self.verify_public()

    def test_normalization_exempts_only_the_validated_driver(self):
        normalize = load("prepare_app_store_bundle").normalize
        self.host.update(CFBundleExecutable="Floe Agent", MinimumOSVersion="26.0")
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.host))
        (self.app / "Floe Agent").write_bytes(struct.pack(
            "<8I6I", 0xfeedfacf, 0x0100000c, 0, 2, 1, 24, 0, 0, 0x32, 24, 2, 26 << 16, 27 << 16, 0))
        report = self.root / "bundle-normalization.json"
        sys.path.insert(0, str(SCRIPTS))
        self.addCleanup(sys.path.pop, 0)
        result = normalize(self.app, report)
        self.assertEqual(result["validated_bundle_executables"], 2)
        self.assertEqual(result["usb_serial_driver"], driver.inspect_app(self.app))
        (self.app / "Standalone").write_bytes(self.binary.read_bytes())
        with self.assertRaisesRegex(ValueError, "Standalone native binary"):
            normalize(self.app, report)

    def test_identity_and_binary(self):
        for key, value in [("CFBundleIdentifier", "other.driver"), ("CFBundleVersion", "431"),
                           ("CFBundleShortVersionString", "1.9.1"), ("DTPlatformName", "iphoneos"),
                           ("FloeUSBWireVersion", True)]:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                (self.bundle / "Info.plist").write_bytes(plistlib.dumps(dict(self.info, **{key: value})))
                driver.inspect_app(self.app)
        (self.bundle / "Info.plist").write_bytes(plistlib.dumps(self.info))
        for data in (b"bad", fixture()[:-1], fixture()[:40] + struct.pack("<I", 2) + fixture()[44:]):
            with self.assertRaises(ValueError):
                self.binary.write_bytes(data)
                driver.inspect_app(self.app)

    def test_unexpected_bundle_or_signing_material(self):
        for item in ("embedded.provisionprofile", "embedded.mobileprovision", "_CodeSignature",
                     "Private.dSYM", "Another.dext"):
            path = self.bundle / item
            path.write_bytes(b"unexpected")
            with self.subTest(item=item), self.assertRaises(direct.VerificationError):
                self.verify_public()
            path.unlink()
        self.binary.chmod(0o644)
        with self.assertRaisesRegex(direct.VerificationError, "not executable"):
            self.verify_public()

    @unittest.skipUnless(sys.platform == "darwin", "requires DriverKit SDK and local ad-hoc codesign")
    def test_private_dsym_and_adhoc_signed_ipa(self):
        # Compile a standalone program, separate from the App or driver build.
        source = self.root / "probe.c"
        source.write_text("int main(void) { return 0; }\n")
        obj = self.root / "probe.o"
        clang = ["xcrun", "--sdk", "driverkit", "clang", "-target", "arm64-apple-driverkit25.0"]
        subprocess.run([*clang, "-g", "-c", source, "-o", obj], check=True)
        subprocess.run([*clang, obj, "-o", self.binary], check=True)
        symbols = self.root / "symbols"
        symbols.mkdir()
        subprocess.run(["xcrun", "dsymutil", self.binary, "-o", symbols / driver.SYMBOLS], check=True)
        report = driver.bind_symbols(driver.inspect_app(self.app), symbols)
        self.assertEqual(report["uuid"], report["dsym_uuid"])
        metadata = self.root / "provenance.json"
        metadata.write_text(json.dumps({"usb_serial_driver": report}))
        self.assertEqual(driver.verify_transport(self.root), report)
        with tempfile.TemporaryDirectory() as scratch:
            transport = Path(scratch) / "local-device.zip"
            subprocess.run(["ditto", "-c", "-k", ".", transport], cwd=self.root, check=True)
            with zipfile.ZipFile(transport) as archive:
                self.assertEqual(driver.inspect_archive(archive), driver.inspect_app(self.app))
                dwarf = archive.read("symbols/" + driver.SYMBOLS + "/Contents/Resources/DWARF/" + driver.NAME)
                self.assertEqual(report["dsym_sha256"], driver.sha(dwarf))
            subprocess.run(["/usr/bin/zip", "-qry", "-X", self.ipa, "Payload"], cwd=self.root, check=True)
            with zipfile.ZipFile(self.ipa) as archive:
                self.assertEqual(driver.inspect_archive(archive), driver.inspect_app(self.app))
        with self.assertRaisesRegex(ValueError, "UUID mismatch"):
            driver.bind_symbols(dict(report, uuid="incorrect"), symbols)
        with self.assertRaisesRegex(ValueError, "provenance"):
            self.binary.write_bytes(self.binary.read_bytes() + b"tampered")
            driver.verify_transport(self.root)
        self.binary.write_bytes(self.binary.read_bytes()[:-8])
        (self.bundle / "embedded.provisionprofile").write_bytes(b"fixture")
        subprocess.run(["codesign", "--sign", "-", "--timestamp=none", self.bundle], check=True)
        signed = self.root / "Floe.ipa"
        subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", self.app.parent, signed], check=True)
        result = driver.verify_transport(self.root, signed)
        self.assertEqual(result["text_sha256"], report["text_sha256"])
        self.assertEqual(result["dsym_sha256"], report["dsym_sha256"])
        with self.assertRaisesRegex(ValueError, "signature state"):
            driver.executable_info(self.binary.read_bytes(), signed=False)
        for field in ("text_sha256", "dsym_sha256"):
            metadata.write_text(json.dumps({"usb_serial_driver": dict(report, **{field: "bad"})}))
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "provenance"):
                driver.verify_transport(self.root, signed)


if __name__ == "__main__":
    unittest.main()
