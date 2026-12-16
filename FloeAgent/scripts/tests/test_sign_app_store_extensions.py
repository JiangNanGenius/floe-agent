"""Prepared signing contracts; no certificate, profile or Apple access."""
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from pathlib import Path
import plistlib
import hashlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from sign_app_store_extensions import (APP_ID, EXTENSIONS, TEAM, inventory,
    production_host_entitlements, validated_entitlements)
from ensure_apns_profile import exact_bundle_id, SigningAPIError, ensure_profile
import ensure_apns_profile
import sign_app_store_extensions as signer


class ExtensionSigningTests(unittest.TestCase):
    def test_profile_preparation_uses_supported_relationship_query_and_same_certificate(self):
        import base64
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary); profile = root / "host.mobileprovision"; profile.write_bytes(b"original-profile")
            declared = {"com.apple.security.application-groups": ["group." + APP_ID], "aps-environment": "production"}
            old = {"TeamIdentifier": [TEAM], "ExpirationDate": datetime.now(timezone.utc) + timedelta(days=30),
                   "DeveloperCertificates": [b"fixture-certificate"], "Entitlements": {
                       "com.apple.security.application-groups": ["group." + APP_ID],
                       "application-identifier": TEAM + "." + APP_ID, "get-task-allow": False,
                       "beta-reports-active": True, "keychain-access-groups": [TEAM + ".*"]}}
            new = {**old, "Entitlements": {**old["Entitlements"], "aps-environment": "production"}}
            calls = []
            class API:
                def rows(self, path):
                    calls.append(("GET", path))
                    if path.startswith("/v1/bundleIds?"):
                        return [{"id": "app", "attributes": {"identifier": APP_ID}},
                                {"id": "extension", "attributes": {"identifier": APP_ID + ".share"}}]
                    if path == "/v1/bundleIds/app/bundleIdCapabilities":
                        return [{"attributes": {"capabilityType": "PUSH_NOTIFICATIONS"}}]
                    if path == "/v1/certificates":
                        return [{"id": "cert", "attributes": {"certificateContent": base64.b64encode(b"fixture-certificate").decode()}}]
                    raise AssertionError("Unsupported relationship query: " + path)
                def call(self, method, path, body=None):
                    calls.append((method, path))
                    if (method, path) != ("POST", "/v1/profiles"): raise AssertionError((method, path))
                    self.request = body
                    return {"data": {"type": "profiles", "id": "new-profile", "attributes": {
                        "profileContent": base64.b64encode(b"replacement-profile").decode()}}}
            api = API(); report = {}
            with mock.patch.object(ensure_apns_profile, "decode_profile", side_effect=lambda p: old if p == profile else new):
                ensure_profile(api, profile, declared, report)
            self.assertEqual(profile.read_bytes(), b"replacement-profile")
            self.assertEqual(report["state"], "production-profile-verified")
            self.assertEqual(api.request["data"]["relationships"]["certificates"]["data"], [{"type": "certificates", "id": "cert"}])
            self.assertFalse(any(method == "POST" and path == "/v1/certificates" for method, path in calls))

    def test_private_api_failure_is_saved_without_entering_public_report(self):
        import json
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "FloeApp/Entitlements").mkdir(parents=True)
            (root / "FloeApp/Entitlements/Floe.entitlements").write_bytes(
                plistlib.dumps({"aps-environment": "production"}))
            app = root / "Floe.app"; app.mkdir()
            (app / "Info.plist").write_bytes(plistlib.dumps({"FloeAPNsEnvironment": "production"}))
            report, private = root / "report.json", root / "private.json"
            payload = {"errors": [{"code": "ENTITY_ERROR", "detail": "PRIVATE_ONLY"}]}
            error = SigningAPIError("POST", "/v1/bundleIdCapabilities", 400, payload)
            args = ["ensure_apns_profile.py", "--profile", str(root / "host.mobileprovision"),
                    "--app", str(app), "--source-root", str(root), "--report", str(report)]
            with mock.patch.object(sys, "argv", args), mock.patch.object(ensure_apns_profile, "decode_profile", return_value={"Entitlements": {}}), \
                 mock.patch.object(ensure_apns_profile, "AppleAPI"), mock.patch.object(ensure_apns_profile, "ensure_profile", side_effect=error), \
                 mock.patch.dict("os.environ", {"FLOE_SIGNING_PRIVATE_DIAGNOSTIC_PATH": str(private)}):
                with self.assertRaises(SystemExit): ensure_apns_profile.main()
            self.assertEqual(json.loads(private.read_text()), payload)
            self.assertEqual(private.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("PRIVATE_ONLY", report.read_text())
            self.assertEqual(json.loads(report.read_text())["apiFailure"]["status"], 400)

    def test_signing_api_failure_summary_omits_account_ids_and_raw_details(self):
        error = SigningAPIError("POST", "/v1/bundleIds/private-resource/bundleIdCapabilities?limit=200", 400,
            {"errors": [{"code": "PARAMETER_ERROR.INVALID", "detail": "PRIVATE_DETAIL_VALUE",
                         "source": {"parameter": "limit", "pointer": "/data/attributes/settings"}}]})
        import json
        serialized = str(error) + json.dumps(error.summary)
        self.assertNotIn("private-resource", serialized)
        self.assertNotIn("PRIVATE_DETAIL_VALUE", serialized)
        self.assertEqual(error.summary["codes"], ["PARAMETER_ERROR.INVALID"])
        self.assertEqual(error.summary["parameters"], ["limit"])

    def test_profile_lookup_ignores_nonexact_server_candidates(self):
        exact = {"id": "expected-resource", "attributes": {"identifier": APP_ID}}
        extras = [{"id": "extension", "attributes": {"identifier": APP_ID + ".share"}},
                  {"id": "other", "attributes": {"identifier": "org.example.app"}}]
        self.assertEqual(exact_bundle_id([*extras, exact]), "expected-resource")

    def test_profile_lookup_keeps_zero_and_duplicate_exact_records_denied(self):
        exact = {"id": "expected-resource", "attributes": {"identifier": APP_ID}}
        for rows in ([], [{"id": "extension", "attributes": {"identifier": APP_ID + ".share"}}],
                     [exact, exact], [exact, {**exact, "id": "second-resource"}]):
            with self.subTest(rows=rows):
                with self.assertRaises(ValueError): exact_bundle_id(rows)

    def test_push_variable_requires_actual_production_bundle(self):
        declared = {"aps-environment": "$(FLOE_APNS_ENVIRONMENT)"}
        self.assertEqual(production_host_entitlements(declared, {"FloeAPNsEnvironment": "production"}),
                         {"aps-environment": "production"})
        self.assertEqual(declared["aps-environment"], "$(FLOE_APNS_ENVIRONMENT)")
        for actual in ({}, {"FloeAPNsEnvironment": "development"}):
            with self.assertRaises(ValueError): production_host_entitlements(declared, actual)
        with self.assertRaises(ValueError):
            production_host_entitlements({"aps-environment": "development"}, {"FloeAPNsEnvironment": "production"})

    def test_push_grant_is_checked_after_variable_resolution(self):
        declared = production_host_entitlements({**self.declared, "aps-environment": "$(FLOE_APNS_ENVIRONMENT)"},
                                               {"FloeAPNsEnvironment": "production"})
        with self.assertRaises(ValueError): self.validate(declared=declared)
        self.profile["Entitlements"]["aps-environment"] = "development"
        with self.assertRaises(ValueError): self.validate(declared=declared)
        self.profile["Entitlements"]["aps-environment"] = "production"
        self.assertEqual(self.validate(declared=declared)["aps-environment"], "production")

    def setUp(self):
        self.now = datetime(2026, 10, 22, tzinfo=timezone.utc)
        self.identifier = APP_ID + ".widgets"
        self.declared = {"com.apple.security.application-groups": ["group." + APP_ID]}
        self.profile = {
            "TeamIdentifier": [TEAM], "ExpirationDate": self.now + timedelta(days=2),
            "Entitlements": {
                **self.declared, "application-identifier": TEAM + "." + self.identifier,
                "keychain-access-groups": [TEAM + ".*"],
                "get-task-allow": False, "beta-reports-active": True,
            },
        }

    def validate(self, profile=None, declared=None):
        return validated_entitlements(profile or self.profile, declared or self.declared,
                                      self.identifier, self.now)

    def test_only_declared_capabilities_and_exact_identity_are_signed(self):
        self.profile["Entitlements"]["unrequested-capability"] = True
        result = self.validate()
        self.assertNotIn("unrequested-capability", result)
        self.assertEqual(result["application-identifier"], TEAM + "." + self.identifier)
        self.assertEqual(result["keychain-access-groups"], [TEAM + "." + self.identifier])

    def test_wrong_app_wildcard_team_expiry_and_development_refused(self):
        variants = [
            ("application-identifier", TEAM + ".*"),
            ("get-task-allow", True), ("beta-reports-active", False),
            ("com.apple.security.application-groups", ["group.other"]),
            ("keychain-access-groups", ["OTHER.*"]),
        ]
        for key, value in variants:
            with self.subTest(key=key):
                profile = deepcopy(self.profile)
                profile["Entitlements"][key] = value
                with self.assertRaises(ValueError): self.validate(profile)
        for patch in ({"TeamIdentifier": ["OTHER"]}, {"ExpirationDate": self.now},
                      {"ProvisionedDevices": ["device"]}, {"ProvisionsAllDevices": True}):
            with self.subTest(patch=patch):
                with self.assertRaises(ValueError): self.validate({**self.profile, **patch})

    def test_new_host_capabilities_must_be_granted_not_assumed(self):
        requested = {**self.declared, "com.apple.developer.healthkit": True,
                     "com.apple.developer.nfc.readersession.formats": ["NDEF"]}
        with self.assertRaises(ValueError): self.validate(declared=requested)
        self.profile["Entitlements"].update({
            "com.apple.developer.healthkit": True,
            "com.apple.developer.nfc.readersession.formats": ["NDEF", "TAG"],
        })
        self.assertEqual(self.validate(declared=requested)[
            "com.apple.developer.nfc.readersession.formats"], ["NDEF"])

    def test_icloud_service_profile_wildcard_signs_only_declared_concrete_services(self):
        requested = {**self.declared,
                     "com.apple.developer.icloud-services": ["CloudKit"],
                     "com.apple.developer.icloud-container-identifiers": ["iCloud." + APP_ID]}
        self.profile["Entitlements"].update({
            "com.apple.developer.icloud-services": "*",
            "com.apple.developer.icloud-container-identifiers": ["iCloud." + APP_ID],
            "com.apple.developer.healthkit": True,
            "com.apple.developer.healthkit.background-delivery-allowed": True,
            "com.apple.developer.nfc.readersession.formats": ["NDEF", "TAG"],
        })
        signed = self.validate(declared=requested)
        self.assertEqual(signed, {
            **requested,
            "application-identifier": TEAM + "." + self.identifier,
            "com.apple.developer.team-identifier": TEAM,
            "get-task-allow": False,
            "beta-reports-active": True,
            "keychain-access-groups": [TEAM + "." + self.identifier],
        })

    def test_icloud_wildcard_refuses_unsupported_or_invalid_service_requests(self):
        self.profile["Entitlements"]["com.apple.developer.icloud-services"] = "*"
        for value in (["CloudKit", "Bogus"], ["CloudKit-Anonymous"], ["*"],
                      ["CloudKit", "*"], "CloudKit", [], True):
            with self.subTest(value=value):
                with self.assertRaises(ValueError): self.validate(declared={
                    **self.declared, "com.apple.developer.icloud-services": value})
        profile = deepcopy(self.profile)
        profile["Entitlements"]["com.apple.developer.icloud-services"] = ["CloudKit"]
        with self.assertRaises(ValueError): self.validate(
            profile=profile, declared={**self.declared,
                                       "com.apple.developer.icloud-services": ["CloudDocuments"]})

    def test_wildcards_outside_the_icloud_services_field_stay_denied(self):
        base = deepcopy(self.profile)
        base["Entitlements"].update({
            "com.apple.developer.icloud-services": "*",
            "com.apple.developer.icloud-container-identifiers": ["iCloud." + APP_ID],
            "com.apple.developer.nfc.readersession.formats": ["NDEF"],
        })
        requested = {**self.declared,
                     "com.apple.developer.icloud-services": ["CloudKit"],
                     "com.apple.developer.icloud-container-identifiers": ["iCloud." + APP_ID],
                     "com.apple.developer.nfc.readersession.formats": ["NDEF"]}
        self.validate(base, requested)
        for key in ("com.apple.developer.icloud-container-identifiers",
                    "com.apple.security.application-groups",
                    "com.apple.developer.nfc.readersession.formats",
                    "keychain-access-groups"):
            with self.subTest(key=key):
                profile = deepcopy(base)
                profile["Entitlements"][key] = "*"
                with self.assertRaises(ValueError): self.validate(profile, requested)

    def test_source_group_is_not_optional_or_foreign(self):
        with self.assertRaises(ValueError): self.validate(declared={"other": True})
        with self.assertRaises(ValueError): self.validate(declared={
            "com.apple.security.application-groups": ["group." + APP_ID, "group.other"]})

    def test_inventory_requires_all_four_unique_matching_extensions(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = Path(temporary) / "Floe.app"
            plugins = app / "PlugIns"
            plugins.mkdir(parents=True)
            host = {"CFBundleIdentifier": APP_ID, "CFBundleShortVersionString": "1.8.0",
                    "CFBundleVersion": "999"}
            (app / "Info.plist").write_bytes(plistlib.dumps(host))
            for identifier, (name, _, _) in EXTENSIONS.items():
                extension = plugins / (name + ".appex")
                extension.mkdir()
                (extension / "Info.plist").write_bytes(plistlib.dumps({
                    **host, "CFBundleIdentifier": identifier}))
            self.assertEqual(set(inventory(app)), set(EXTENSIONS))
            info_path = plugins / "FloeShare.appex/Info.plist"
            original = info_path.read_bytes()
            info_path.write_bytes(plistlib.dumps({**host,
                "CFBundleIdentifier": APP_ID + ".share", "CFBundleVersion": "998"}))
            with self.assertRaises(ValueError): inventory(app)
            info_path.write_bytes(original)
            info_path.unlink()
            with self.assertRaises(ValueError): inventory(app)


class USBDriverSigningTests(unittest.TestCase):
    """Exercise the full preflight and mock only platform signing/CMS operations."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app = self.root / "Floe.app"
        self.driver = self.app / "SystemExtensions/org.floeagent.ios.FloeUSBSerialDriver.dext"
        self.driver.mkdir(parents=True)
        self.profiles = self.root / "profiles"
        self.profiles.mkdir()
        self.source = self.root / "Source"
        self.certificate = b"synthetic developer certificate"
        self.identity = hashlib.sha1(self.certificate).hexdigest().upper()
        self.host = {"CFBundleIdentifier": APP_ID, "CFBundleShortVersionString": "1.9.2",
                     "CFBundleVersion": "430", signer.DRIVER_MARKER: True}
        self.write(self.app / "Info.plist", self.host)
        folder = Path(__file__).resolve().parents[2] / signer.DRIVER_FOLDER
        self.info = signer.read_plist(folder / "Driver-Info.plist")
        self.info.update(CFBundleVersion="430", CFBundleShortVersionString="1.9.2",
                         OSMinimumDriverKitVersion="25.0", DTPlatformName="driverkit")
        self.write(self.driver / "Info.plist", self.info)
        binary = self.driver / signer.DRIVER
        binary.write_bytes(bytes.fromhex("cffaedfe0c0000010000000002000000"))
        binary.chmod(0o755)
        group = {"com.apple.security.application-groups": ["group." + APP_ID]}
        self.decoded = {}
        self.profile("Floe", APP_ID, "FloeApp/Entitlements/Floe.entitlements",
                     {**group, signer.HOST_USB_KEY: True})
        for identifier, (stem, folder_name, _) in EXTENSIONS.items():
            self.write(self.app / "PlugIns" / (stem + ".appex") / "Info.plist",
                       {"CFBundleIdentifier": identifier, "CFBundleShortVersionString": "1.9.2",
                        "CFBundleVersion": "430"})
            self.profile(stem, identifier, Path(folder_name) / (stem + ".entitlements"), group)
        self.declared = signer.read_plist(folder / "Driver.entitlements")
        self.profile(signer.DRIVER, signer.DRIVER_ID, signer.DRIVER_FOLDER / "Driver.entitlements", self.declared)
        self.driver_profile = self.decoded[signer.DRIVER]
        self.grants = self.driver_profile["Entitlements"]
        self.grants[signer.TRANSPORT_KEY].reverse()  # Grant order has no authority.
        self.signed = []
        self.wrong_leaf = False
        self.wrong_entitlement = False

    @staticmethod
    def write(path, contents):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps(contents))

    def profile(self, stem, bundle_id, relative_path, capabilities):
        self.write(self.source / relative_path, capabilities)
        (self.profiles / (stem + ".mobileprovision")).write_bytes(stem.encode())
        self.decoded[stem] = {"ExpirationDate": datetime.now(timezone.utc) + timedelta(days=2),
            "TeamIdentifier": [TEAM], "DeveloperCertificates": [self.certificate], "Entitlements": {
                **deepcopy(capabilities), "com.apple.developer.team-identifier": TEAM,
                "application-identifier": TEAM + "." + bundle_id, "beta-reports-active": True,
                "get-task-allow": False, "keychain-access-groups": [TEAM + ".*"]}}

    def codesign(self, command, **kwargs):
        self.assertEqual(command[0], "codesign")
        if "--force" in command:
            self.assertEqual(command[command.index("--sign") + 1], self.identity)
            self.signed.append(Path(command[-1]))
        elif "--display" in command:
            self.assertEqual(command[-1], str(self.driver))
            [prefix] = [arg.split("=", 1)[1] for arg in command if arg.startswith("--extract-certificates=")]
            Path(prefix + "0").write_bytes(b"foreign" if self.wrong_leaf else self.certificate)
            values = signer.read_plist(self.profiles / (signer.DRIVER + ".entitlements"))
            if self.wrong_entitlement:
                values["get-task-allow"] = True
            return subprocess.CompletedProcess(command, 0, stdout=plistlib.dumps(values))
        else:
            self.assertIn("--verify", command)
            self.assertIn("--strict", command)
        return subprocess.CompletedProcess(command, 0)

    def run_signer(self):
        argv = ["sign", "--app", str(self.app), "--profiles-dir", str(self.profiles),
                "--source-root", str(self.source)]
        with mock.patch.object(sys, "argv", argv), mock.patch.dict(signer.os.environ, {"SIGN_IDENTITY": self.identity}), \
             mock.patch.object(signer, "decode_profile", side_effect=lambda p: self.decoded[p.stem]), \
             mock.patch.object(signer.subprocess, "run", side_effect=self.codesign), mock.patch("builtins.print"):
            signer.main()

    def test_six_bundle_signing_keeps_driver_profile_and_no_app_group(self):
        self.run_signer()
        self.assertEqual(len(self.signed), 5)
        self.assertEqual(self.signed[-1], self.driver)
        self.assertEqual((self.driver / "embedded.provisionprofile").read_bytes(), signer.DRIVER.encode())
        self.assertFalse((self.driver / "embedded.mobileprovision").exists())
        signed = signer.read_plist(self.profiles / (signer.DRIVER + ".entitlements"))
        self.assertEqual(set(signed), signer.DRIVER_PROFILE_KEYS)
        self.assertEqual(signed[signer.TRANSPORT_KEY], self.grants[signer.TRANSPORT_KEY])
        self.assertEqual(signed["keychain-access-groups"], [TEAM + "." + signer.DRIVER_ID])
        self.assertNotIn("com.apple.security.application-groups", signed)

    def test_extra_vendor_missing_vendor_duplicate_or_wildcard_refused_on_both_sides(self):
        valid = self.grants[signer.TRANSPORT_KEY]
        for invalid in [valid + [{"idVendor": 999}], valid[:3], valid[:3] + valid[:1],
                        valid[:3] + [{"idVendor": "*"}], valid[:3] + [{"idVendor": 1027.0}],
                        valid[:3] + [{"idVendor": 1027, "idProduct": 0x6001}]]:
            profile = deepcopy(self.driver_profile)
            profile["Entitlements"][signer.TRANSPORT_KEY] = invalid
            with self.assertRaises(ValueError):
                validated_entitlements(profile, self.declared, signer.DRIVER_ID)
            with self.assertRaises(ValueError):
                validated_entitlements(self.driver_profile, {**self.declared, signer.TRANSPORT_KEY: invalid}, signer.DRIVER_ID)

    def test_extra_privilege_missing_team_and_missing_host_grant_are_rejected_before_signing(self):
        for extra in ({"other": True}, {"com.apple.security.application-groups": ["group." + APP_ID]},
                      {signer.DRIVER_KEY: 1}, {"com.apple.developer.team-identifier": "OTHER"}):
            with mock.patch.dict(self.grants, extra), self.assertRaises(ValueError):
                self.run_signer()
            with self.assertRaises(ValueError):
                validated_entitlements(self.driver_profile, {**self.declared, **extra}, signer.DRIVER_ID)
        self.decoded["Floe"]["Entitlements"].pop(signer.HOST_USB_KEY)
        with self.assertRaises(ValueError):
            self.run_signer()
        self.assertFalse(self.signed)

    def test_wrong_certificate_fails_before_signing_any_extension(self):
        for profile in self.decoded.values():
            with mock.patch.dict(profile, {"DeveloperCertificates": [b"foreign"]}), self.assertRaises(ValueError):
                self.run_signer()
        self.assertFalse(self.signed)

    def test_signed_leaf_and_entitlements_are_verified(self):
        self.wrong_leaf = True
        with self.assertRaises(ValueError):
            self.run_signer()
        self.wrong_leaf = False
        self.wrong_entitlement = True
        with self.assertRaises(ValueError):
            self.run_signer()

    def test_driver_personality_edit_and_metadata_drift_rejected(self):
        for patch in [{"idVendor": 123}, {"bInterfaceClass": 1}, {"bInterfaceNumber": True},
                      {"bInterfaceSubClass": "*"}, {"bInterfaceProtocol": 0.5}, {"extra": True}]:
            info = deepcopy(self.info)
            next(iter(info["IOKitPersonalities"].values())).update(patch)
            self.write(self.driver / "Info.plist", info)
            with self.assertRaises(ValueError):
                inventory(self.app)
        for patch in [{"CFBundleVersion": "429"}, {"CFBundleIdentifier": APP_ID}, {"DTPlatformName": "iphoneos"},
                      {"CFBundleExecutable": "../other"}, {"FloeUSBWireVersion": True}]:
            self.write(self.driver / "Info.plist", {**self.info, **patch})
            with self.assertRaises(ValueError):
                inventory(self.app)

    def test_reject_driver_named_after_executable(self):
        self.driver.rename(self.driver.with_name("FloeUSBSerialDriver.dext"))
        with self.assertRaisesRegex(ValueError, "driver inventory"):
            inventory(self.app)

    def test_legacy_host_marker_presence_and_driver_path(self):
        self.host.pop(signer.DRIVER_MARKER)
        self.write(self.app / "Info.plist", self.host)
        with self.assertRaises(ValueError):
            inventory(self.app)
        parked = self.root / "parked"
        self.driver.parent.rename(parked)
        self.run_signer()
        self.assertEqual(len(self.signed), 4)
        self.write(self.app / "Info.plist", {**self.host, signer.DRIVER_MARKER: True})
        with self.assertRaises(ValueError):
            inventory(self.app)
        self.driver.parent.symlink_to(parked)
        with self.assertRaises(ValueError):
            inventory(self.app)

    def test_reject_misplaced_nested_driver_and_symlink(self):
        rogue = self.app / "Frameworks/extra.dext"
        rogue.mkdir(parents=True)
        with self.assertRaises(ValueError):
            inventory(self.app)
        rogue.rmdir()
        (self.driver / "embedded.provisionprofile").symlink_to(self.profiles / "Floe.mobileprovision")
        with self.assertRaises(ValueError):
            self.run_signer()
        self.assertFalse(self.signed)


if __name__ == "__main__":
    unittest.main()
