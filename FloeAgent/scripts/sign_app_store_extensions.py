#!/usr/bin/env python3
"""Validate and sign every embedded, source-declared Floe extension.

Profiles stay in the runner's private temporary directory. Nothing prints
profile contents, certificate identities or entitlement payloads. All profiles
and bundles are checked before the first signature is changed.
"""

import argparse
import base64
import hashlib
import json
import re
import tempfile
from datetime import datetime, timezone
from pathlib import Path
import plistlib
import subprocess
import os


TEAM = "QYL72C43K6"
APP_ID = "org.floeagent.ios"
EXTENSIONS = {
    APP_ID + ".screenshare": ("FloeScreenShare", "FloeScreenShare", "APPLE_SCREENSHARE_PROVISIONING_PROFILE_BASE64"),
    APP_ID + ".share": ("FloeShare", "FloeShare", "APPLE_SHARE_PROVISIONING_PROFILE_BASE64"),
    APP_ID + ".widgets": ("FloeWidgets", "FloeWidgets", "APPLE_WIDGETS_PROVISIONING_PROFILE_BASE64"),
    APP_ID + ".fileprovider": ("FloeFileProvider", "FloeFileProvider", "APPLE_FILEPROVIDER_PROVISIONING_PROFILE_BASE64"),
}


DRIVER = "FloeUSBSerialDriver"
DRIVER_ID = APP_ID + "." + DRIVER
DRIVER_FOLDER = Path("Modules/FloeToolbox/DriverKit/Packaging")
DRIVER_MARKER = DRIVER + "Embedded"
DRIVER_KEY = "com.apple.developer.driverkit"
HOST_USB_KEY = DRIVER_KEY + ".communicates-with-drivers"
TRANSPORT_KEY = DRIVER_KEY + ".transport.usb"
DRIVER_VENDORS = frozenset({0x0403, 0x067B, 0x10C4, 0x1A86})
# SHA256 of canonical JSON for the complete 21 source personalities, including
# the seven descriptor fields, service, provider and user-client classes.
# Do not trust a mutable match manifest supplied alongside a binary.
DRIVER_PERSONALITIES_SHA256 = "f5b1277cfa3fac9d857aa4f062421917c12c26bc53b62cbafe2e73df43e58c33"
DRIVER_ENTITLEMENTS = {DRIVER_KEY, TRANSPORT_KEY}
DRIVER_PROFILE_KEYS = DRIVER_ENTITLEMENTS | {
    "application-identifier", "com.apple.developer.team-identifier", "keychain-access-groups",
    "get-task-allow", "beta-reports-active",
}


ICLOUD_SERVICES_KEY = "com.apple.developer.icloud-services"
# Concrete values documented by Apple's Entitlement Key Reference for a
# non-App-Clip bundle (CloudKit-Anonymous is App Clip only and refused here).
ICLOUD_SERVICE_GRANTS = frozenset({"CloudKit", "CloudDocuments"})


class SigningInputError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise SigningInputError(message)


def read_plist(path):
    require(path.is_file() and not path.is_symlink(), "Missing or unsafe signing input")
    with path.open("rb") as stream:
        result = plistlib.load(stream)
    require(isinstance(result, dict), "Invalid signing input")
    return result


def allows(granted, requested):
    """Capabilities are subsets; no wildcard substitutes for exact identities."""
    if isinstance(requested, bool):
        return isinstance(granted, bool) and granted == requested
    if isinstance(requested, list):
        return isinstance(granted, list) and all(value in granted for value in requested)
    if isinstance(requested, dict):
        return isinstance(granted, dict) and all(
            key in granted and allows(granted[key], value) for key, value in requested.items()
        )
    return type(granted) is type(requested) and granted == requested


def profile_allows(granted, requested, key):
    """Subset check, plus Apple's one documented profile-grant wildcard.

    TN2415 documents that a provisioning profile may carry
    com.apple.developer.icloud-services as the string "*" while the app must
    be signed with the concrete source-declared array. This wildcard is
    honoured for that field only, for recognized concrete service values
    only, and never expands into the signed entitlements. All other fields
    keep the fail-closed generic subset rule; identities, App Groups, iCloud
    containers, keychain scopes and other wildcard-shaped grants stay denied.
    """
    if key == ICLOUD_SERVICES_KEY and granted == "*":
        return (isinstance(requested, list) and bool(requested)
                and all(isinstance(item, str) and item in ICLOUD_SERVICE_GRANTS
                        for item in requested))
    return allows(granted, requested)


def production_host_entitlements(declared, bundle_info):
    """Resolve the one source build variable against the actual upload bundle."""
    declared = dict(declared)
    if DRIVER_MARKER in bundle_info:
        require(bundle_info[DRIVER_MARKER] is True and declared.get(HOST_USB_KEY) is True,
                "Driver host communication entitlement required")
    else:
        # An earlier five-bundle host may be signed from a newer checkout.
        declared.pop(HOST_USB_KEY, None)
    if "aps-environment" in declared:
        require(bundle_info.get("FloeAPNsEnvironment") == "production",
                "Upload bundle must select production push")
        require(declared["aps-environment"] in ("production", "$(FLOE_APNS_ENVIRONMENT)"),
                "Unexpected source push environment")
        declared["aps-environment"] = "production"
    return declared


def check_driver_grant(values):
    require(values.get(DRIVER_KEY) is True, "DriverKit grant required")
    usb = values.get(TRANSPORT_KEY)
    require(isinstance(usb, list) and len(usb) == len(DRIVER_VENDORS)
            and all(isinstance(row, dict) and set(row) == {"idVendor"}
                    and type(row["idVendor"]) is int for row in usb)
            and {row["idVendor"] for row in usb} == DRIVER_VENDORS,
            "Driver vendor scope mismatch")


def check_certificate(profile, identity):
    # The workflow passes the SHA-1 identifier produced by security find-identity.
    certificates = profile.get("DeveloperCertificates")
    require(re.fullmatch(r"[0-9a-fA-F]{40}", identity) and isinstance(certificates, list)
            and any(isinstance(cert, bytes) and cert and hashlib.sha1(cert).hexdigest() == identity.lower()
                    for cert in certificates), "Profile distribution certificate mismatch")


def validated_entitlements(profile, declared, bundle_id, now=None):
    now = now or datetime.now(timezone.utc)
    expiration = profile.get("ExpirationDate")
    require(isinstance(expiration, datetime), "Profile has no expiration")
    if expiration.tzinfo is None:
        expiration = expiration.replace(tzinfo=timezone.utc)
    require(expiration > now, "Profile expired")
    require(profile.get("TeamIdentifier") == [TEAM], "Profile team mismatch")
    require(not profile.get("ProvisionedDevices") and not profile.get("ProvisionsAllDevices"),
            "App Store distribution profile required")
    entitlements = profile.get("Entitlements", {})
    require(isinstance(entitlements, dict), "Invalid profile entitlements")
    identifier = TEAM + "." + bundle_id
    require(entitlements.get("application-identifier") == identifier, "Profile application mismatch")
    require(entitlements.get("get-task-allow") is False, "Development profile refused")
    require(entitlements.get("beta-reports-active") is True, "TestFlight profile required")
    if bundle_id == DRIVER_ID:
        require(set(declared) == DRIVER_ENTITLEMENTS and set(entitlements) == DRIVER_PROFILE_KEYS,
                "Unexpected driver capability")
        require(entitlements.get("com.apple.developer.team-identifier") == TEAM,
                "Driver profile team mismatch")
        check_driver_grant(declared)
        check_driver_grant(entitlements)
        # Preserve the provisioned order after validating BOTH exact sets.
        declared = {DRIVER_KEY: True, TRANSPORT_KEY: entitlements[TRANSPORT_KEY]}
    else:
        require(declared.get("com.apple.security.application-groups") == ["group." + APP_ID],
                "Source App Group mismatch")
    for key, value in declared.items():
        require(key in entitlements and profile_allows(entitlements[key], value, key),
                "Profile does not grant a declared capability")
    signed = dict(declared)
    signed.update({
        "application-identifier": identifier,
        "com.apple.developer.team-identifier": TEAM,
        "get-task-allow": False,
        "beta-reports-active": True,
        "keychain-access-groups": [identifier],
    })
    groups = entitlements.get("keychain-access-groups", [])
    require(isinstance(groups, list) and (identifier in groups or TEAM + ".*" in groups),
            "Profile keychain scope mismatch")
    return signed


def validate_driver(bundle, host):
    require(bundle.is_dir() and not bundle.is_symlink(), "Missing driver bundle")
    allowed = {"Info.plist", DRIVER, "en.lproj", "zh-Hans.lproj",
               "en.lproj/InfoPlist.strings", "zh-Hans.lproj/InfoPlist.strings",
               "_CodeSignature", "_CodeSignature/CodeResources", "embedded.provisionprofile"}
    for entry in bundle.rglob("*"):
        require(not entry.is_symlink() and entry.relative_to(bundle).as_posix() in allowed
                and (entry.is_dir() or (entry.is_file() and entry.stat().st_nlink == 1)),
                "Unexpected driver content or link")
    info = read_plist(bundle / "Info.plist")
    require(info.get("CFBundleIdentifier") == DRIVER_ID and info.get("CFBundleExecutable") == DRIVER
            and info.get("CFBundlePackageType") == "DEXT" and info.get("DTPlatformName") == "driverkit"
            and info.get("OSMinimumDriverKitVersion") == info.get("FloeUSBMinimumDriverKitVersion") == "25.0"
            and type(info.get("FloeUSBWireVersion")) is int and info["FloeUSBWireVersion"] == 1,
            "Driver package identity mismatch")
    for key in ("CFBundleShortVersionString", "CFBundleVersion"):
        require(info.get(key) == host.get(key), "Driver version mismatch")
    personalities = info.get("IOKitPersonalities")
    require(isinstance(personalities, dict) and len(personalities) == 21
            and hashlib.sha256(json.dumps(personalities, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
            == DRIVER_PERSONALITIES_SHA256, "Driver personality mismatch")
    executable = bundle / DRIVER
    require(executable.is_file() and os.access(executable, os.X_OK), "Missing driver executable")
    with executable.open("rb") as stream:
        header = stream.read(16)
    require(header[:8] == bytes.fromhex("cffaedfe0c000001") and header[12:16] == bytes.fromhex("02000000"),
            "Expected arm64 driver executable")


def inventory(app):
    require(app.is_dir() and not app.is_symlink(), "Invalid host path")
    host = read_plist(app / "Info.plist")
    require(host.get("CFBundleIdentifier") == APP_ID, "Host application mismatch")
    plugins = app / "PlugIns"
    require(plugins.is_dir() and not plugins.is_symlink(), "Embedded extensions missing")
    found = {}
    for extension in plugins.iterdir():
        require(extension.suffix == ".appex" and extension.is_dir() and not extension.is_symlink(),
                "Unexpected embedded extension input")
        info = read_plist(extension / "Info.plist")
        identifier = info.get("CFBundleIdentifier")
        require(identifier in EXTENSIONS and identifier not in found, "Unknown or duplicate embedded extension")
        for key in ("CFBundleShortVersionString", "CFBundleVersion"):
            require(isinstance(host.get(key), str) and info.get(key) == host[key], "Extension version mismatch")
        found[identifier] = extension
    require(set(found) == set(EXTENSIONS), "Required embedded extension missing")
    system = app / "SystemExtensions"
    expected = system / (DRIVER_ID + ".dext")
    drivers = [path for path in app.rglob("*") if path.suffix.lower() == ".dext"]
    require(not system.is_symlink(), "Unsafe driver directory")
    if DRIVER_MARKER in host:
        require(host[DRIVER_MARKER] is True and system.is_dir() and list(system.iterdir()) == [expected]
                and drivers == [expected], "Unexpected driver inventory")
        validate_driver(expected, host)
        found[DRIVER_ID] = expected
    else:
        require(not drivers and not system.exists(), "Driver present without host marker")
    return found


def decode_profile(path):
    require(path.is_file() and not path.is_symlink(), "Required profile missing")
    result = subprocess.run(["security", "cms", "-D", "-i", str(path)],
                            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    profile = plistlib.loads(result.stdout)
    require(isinstance(profile, dict), "Invalid profile")
    return profile


def install_profile_inputs(directory):
    directory.mkdir(parents=True, exist_ok=True)
    # Existing Screen Share input is installed by the established workflow.
    for _, (stem, _, key) in EXTENSIONS.items():
        path = directory / (stem + ".mobileprovision")
        if path.exists():
            require(path.is_file() and not path.is_symlink(), "Unsafe profile input")
            continue
        encoded = os.environ.get(key)
        require(bool(encoded), "Required extension profile is not configured")
        data = base64.b64decode(encoded, validate=True)
        with path.open("xb") as stream:
            os.chmod(path, 0o600)
            stream.write(data)


def verify_driver_signature(bundle, identity, expected):
    # Ask codesign for the signed data. Never echo credentials or entitlement contents.
    with tempfile.TemporaryDirectory() as temporary:
        prefix = Path(temporary) / "cert"
        # The prefix is an optional argument. With a separate token codesign
        # interprets the prefix as another binary to inspect.
        result = subprocess.run(["codesign", "--display", f"--extract-certificates={prefix}",
                                 "--entitlements", "-", "--xml", str(bundle)], check=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        actual = plistlib.loads(result.stdout)
        require(isinstance(actual, dict) and plistlib.dumps(actual) == plistlib.dumps(expected),
                "Driver signed entitlements mismatch")
        certificate = (prefix.parent / "cert0").read_bytes()
        require(hashlib.sha1(certificate).hexdigest() == identity.lower(), "Driver signed certificate mismatch")


def write_atomic(path, data, mode=0o600):
    if path.exists() or path.is_symlink():
        require(path.is_file() and not path.is_symlink() and path.stat().st_nlink == 1,
                "Unsafe signing output")
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(data)
            stream.close()
            temporary.chmod(mode)
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--profiles-dir", type=Path, required=True)
    parser.add_argument("--source-root", type=Path, default=Path("."))
    args = parser.parse_args()
    identity = os.environ.get("SIGN_IDENTITY")
    require(bool(identity), "Distribution identity missing")
    bundles = inventory(args.app)
    require(not args.profiles_dir.is_symlink() and not args.profiles_dir.resolve().is_relative_to(args.app.resolve()),
            "Unsafe profile directory")
    install_profile_inputs(args.profiles_dir)
    with_driver = DRIVER_ID in bundles

    def decode(path):
        profile = decode_profile(path)
        if with_driver:
            check_certificate(profile, identity)
        return profile

    host_info = read_plist(args.app / "Info.plist")
    validated_entitlements(
        decode(args.profiles_dir / "Floe.mobileprovision"),
        production_host_entitlements(
            read_plist(args.source_root / "FloeApp/Entitlements/Floe.entitlements"), host_info), APP_ID
    )
    sources = {identifier: (stem, Path(folder) / (stem + ".entitlements"))
               for identifier, (stem, folder, _) in EXTENSIONS.items()}
    if with_driver:
        sources[DRIVER_ID] = (DRIVER, DRIVER_FOLDER / "Driver.entitlements")
    prepared = []
    for identifier, (stem, source) in sources.items():
        bundle = bundles[identifier]
        profile = args.profiles_dir / (stem + ".mobileprovision")
        entitlement_path = args.profiles_dir / (stem + ".entitlements")
        declared_path = args.source_root / source
        require(declared_path.resolve().is_relative_to(args.source_root.resolve()), "Unsafe declaration path")
        signed = validated_entitlements(decode(profile), read_plist(declared_path), identifier)
        embedded = bundle / ("embedded.provisionprofile" if identifier == DRIVER_ID else "embedded.mobileprovision")
        require(not embedded.is_symlink() and (not embedded.exists() or
                (embedded.is_file() and embedded.stat().st_nlink == 1)), "Unsafe embedded profile path")
        write_atomic(entitlement_path, plistlib.dumps(signed))
        prepared.append((bundle, profile.read_bytes(), embedded, entitlement_path, signed))
    for bundle, profile, embedded, entitlements, signed in prepared:
        write_atomic(embedded, profile, mode=0o644)
        subprocess.run(["codesign", "--force", "--sign", identity, "--entitlements", str(entitlements),
                        "--generate-entitlement-der", str(bundle)], check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        subprocess.run(["codesign", "--verify", "--strict", str(bundle)], check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if bundle == bundles.get(DRIVER_ID):
            validate_driver(bundle, host_info)
            require(embedded.read_bytes() == profile, "Embedded driver profile mismatch")
            verify_driver_signature(bundle, identity, signed)
    print("Validated and signed all required embedded extensions")


if __name__ == "__main__":
    try:
        main()
    except (TypeError, ValueError, OSError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        # Suppress subprocess/profile payloads, paths and signing identities.
        raise SystemExit("Extension signing failed: " + (
            str(error) if isinstance(error, SigningInputError) else type(error).__name__
        ))
