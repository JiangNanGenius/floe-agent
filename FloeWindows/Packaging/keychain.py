#!/usr/bin/env python3
"""Create/read the preview OTA identity in macOS Keychain. Never export its secret to a file."""
import argparse
import base64
import ctypes as c
import hmac
import subprocess
import sys
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

ROOT = Path(__file__).resolve().parents[1]
PUBLIC = ROOT / "Updates" / "public.key"
SERVICE = b"org.floeagent.windows.ota"
ACCOUNT = b"preview-ed25519-v1"


def identity(create):
    security = c.CDLL("/System/Library/Frameworks/Security.framework/Security")
    args = (None, len(SERVICE), SERVICE, len(ACCOUNT), ACCOUNT)
    size = c.c_uint32()
    address = c.c_void_p()
    status = security.SecKeychainFindGenericPassword(
        *args, c.byref(size), c.byref(address), None)
    if status == -25300 and create and not PUBLIC.exists():
        key = Ed25519PrivateKey.generate()
        seed = key.private_bytes_raw()
        status = security.SecKeychainAddGenericPassword(*args, len(seed), seed, None)
        if status != 0:
            raise SystemExit(f"Keychain add failed ({status})")
        return key
    if status != 0:
        raise SystemExit(f"Keychain lookup failed ({status}). Refusing to rotate the pinned key.")
    try:
        return Ed25519PrivateKey.from_private_bytes(c.string_at(address, size.value))
    finally:
        security.SecKeychainItemFreeContent(None, address)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["init", "verify", "sign"])
    parser.add_argument("args", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    key = identity(options.action == "init")
    public = key.public_key().public_bytes_raw()
    if options.action == "init" and not PUBLIC.exists():
        with PUBLIC.open("x", encoding="ascii") as out:
            out.write(base64.b64encode(public).decode("ascii") + "\n")
    pin = base64.b64decode(PUBLIC.read_bytes().strip(), validate=True)
    if not hmac.compare_digest(pin, public):
        raise SystemExit("Keychain identity differs from the pinned Windows update key.")
    if options.action == "sign":
        # Invoke only the reviewed signer shipped with this release controller.
        subprocess.run([sys.executable, str(ROOT / "Updates" / "sign.py"), *options.args],
                       input=key.private_bytes_raw(), check=True)
    else:
        print("Windows preview public key matches Keychain.")


if __name__ == "__main__":
    main()
