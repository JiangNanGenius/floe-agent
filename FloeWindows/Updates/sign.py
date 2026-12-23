#!/usr/bin/env python3
"""Sign (or verify) the Floe Agent Windows preview update feed.

Contract with the macOS keychain controller:
  * The private key is a raw 32-byte Ed25519 seed read from STDIN.
    The seed is never echoed, logged or written anywhere.
  * The pinned public key lives in public.key next to this script
    (base64-encoded raw 32-byte key) unless --public-key overrides it.
  * Signing refuses to produce output when the stdin key does not match the
    pinned public key (exit code 2). Verification failures exit 1.

Envelope format (single signed envelope, deterministic payload):
  {
    "signed":     "<base64 of the canonical UTF-8 feed JSON bytes>",
    "signature":  {"alg": "Ed25519", "keyId": "...",
                   "publicKey": "<base64 32B>", "sig": "<base64 64B>"}
  }
The verifier checks the signature over the exact decoded bytes, so the byte
sequence that is signed is precisely what the client verifies.

Usage:
  python3 sign.py --feed feed.unsigned.json --out preview.json < seed.bin
  python3 sign.py --verify preview.json
"""

import argparse
import base64
import json
import os
import re
import sys
import tempfile

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import (
    Ed25519PrivateKey,
    Ed25519PublicKey,
)

ALG = "Ed25519"
KEY_ID = "floe-windows-preview-1"
IDENTITY = "Floe.Agent"
CHANNEL = "preview"
ARCH = "x64"
SCHEMA = 1
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


class Refusal(Exception):
    """Expected refusal (bad input, mismatch); maps to exit code 2."""


def eprint(message: str) -> None:
    print(message, file=sys.stderr)


def load_pinned_public_key(path: str) -> bytes:
    try:
        with open(path, "r", encoding="utf-8") as handle:
            text = handle.read().strip()
    except OSError as exc:
        raise Refusal(f"cannot read pinned public key '{path}': {exc}") from exc
    try:
        key = base64.b64decode(text, validate=True)
    except ValueError as exc:
        raise Refusal(f"pinned public key in '{path}' is not valid base64") from exc
    if len(key) != 32:
        raise Refusal(f"pinned public key must decode to 32 bytes, got {len(key)}")
    return key


def read_stdin_seed() -> bytes:
    seed = sys.stdin.buffer.read()
    if len(seed) != 32:
        raise Refusal(
            f"stdin must carry the raw 32-byte Ed25519 seed, got {len(seed)} byte(s)"
        )
    return seed


def validate_feed(feed: object) -> dict:
    if not isinstance(feed, dict):
        raise Refusal("feed document must be a JSON object")
    if feed.get("schema") != SCHEMA:
        raise Refusal(f"feed schema must be {SCHEMA}")
    if feed.get("identity") != IDENTITY:
        raise Refusal(f"feed identity must be '{IDENTITY}'")
    if feed.get("channel") != CHANNEL:
        raise Refusal(f"feed channel must be '{CHANNEL}'")
    if feed.get("arch") != ARCH:
        raise Refusal(f"feed arch must be '{ARCH}'")
    releases = feed.get("releases")
    if not isinstance(releases, list) or not releases:
        raise Refusal("feed must contain at least one release")

    builds = set()
    for release in releases:
        if not isinstance(release, dict):
            raise Refusal("each release must be an object")
        version = release.get("version")
        build = release.get("build")
        if not isinstance(version, str) or not version:
            raise Refusal("release version must be a non-empty string")
        if not isinstance(build, int) or build <= 0:
            raise Refusal("release build must be a positive integer")
        if build in builds:
            raise Refusal(f"duplicate release build {build}")
        builds.add(build)
        artifacts = release.get("artifacts")
        if not isinstance(artifacts, dict):
            raise Refusal("release artifacts must be an object")
        for role in ("payload", "installer"):
            artifact = artifacts.get(role)
            if artifact is None:
                if role == "payload":
                    raise Refusal("release is missing the required payload artifact")
                continue
            if not isinstance(artifact, dict):
                raise Refusal(f"artifact '{role}' must be an object")
            name = artifact.get("name")
            url = artifact.get("url")
            size = artifact.get("size")
            sha256 = artifact.get("sha256")
            if not isinstance(name, str) or not name:
                raise Refusal(f"artifact '{role}' name must be a non-empty string")
            if not isinstance(url, str) or not url.lower().startswith("https://"):
                raise Refusal(f"artifact '{role}' url must be https")
            if not isinstance(size, int) or size <= 0:
                raise Refusal(f"artifact '{role}' size must be a positive integer")
            if not isinstance(sha256, str) or not SHA256_RE.match(sha256):
                raise Refusal(f"artifact '{role}' sha256 must be 64 lowercase hex chars")
    return feed


def canonical_bytes(feed: dict) -> bytes:
    """Deterministic JSON: sorted keys, tight separators, UTF-8."""
    return json.dumps(feed, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False).encode("utf-8")


def atomic_write(path: str, data: str) -> None:
    directory = os.path.dirname(os.path.abspath(path)) or "."
    fd, temp_path = tempfile.mkstemp(prefix=".sign-", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(data)
        os.replace(temp_path, path)
    except BaseException:
        try:
            os.unlink(temp_path)
        except OSError:
            pass
        raise


def cmd_sign(args: argparse.Namespace) -> int:
    pinned = load_pinned_public_key(args.public_key)
    seed = read_stdin_seed()
    private_key = Ed25519PrivateKey.from_private_bytes(seed)
    derived_public = private_key.public_key().public_bytes_raw()
    if derived_public != pinned:
        raise Refusal(
            "refusing to sign: the stdin private key does not match the pinned "
            "public key in " + args.public_key
        )

    try:
        with open(args.feed, "r", encoding="utf-8") as handle:
            feed = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        raise Refusal(f"cannot read unsigned feed '{args.feed}': {exc}") from exc
    feed = validate_feed(feed)

    signed = canonical_bytes(feed)
    signature = private_key.sign(signed)
    envelope = {
        "signed": base64.b64encode(signed).decode("ascii"),
        "signature": {
            "alg": ALG,
            "keyId": KEY_ID,
            "publicKey": base64.b64encode(pinned).decode("ascii"),
            "sig": base64.b64encode(signature).decode("ascii"),
        },
    }
    atomic_write(args.out, json.dumps(envelope, indent=2) + "\n")
    builds = ", ".join(
        f"{r['version']}+{r['build']}" for r in feed["releases"]
    )
    print(f"signed feed written to {args.out} (key matches pinned public key; "
          f"releases: {builds})")
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    pinned = load_pinned_public_key(args.public_key)
    try:
        with open(args.verify, "r", encoding="utf-8") as handle:
            envelope = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        eprint(f"verify: cannot read envelope: {exc}")
        return 1

    try:
        signed = base64.b64decode(envelope["signed"], validate=True)
        signature_block = envelope["signature"]
        envelope_key = base64.b64decode(signature_block["publicKey"], validate=True)
        sig = base64.b64decode(signature_block["sig"], validate=True)
    except (KeyError, ValueError, TypeError) as exc:
        eprint(f"verify: malformed envelope: {exc}")
        return 1

    if envelope_key != pinned:
        eprint("verify: envelope key does not match the pinned public key")
        return 1
    if signature_block.get("alg") != ALG:
        eprint("verify: unsupported signature algorithm")
        return 1

    public_key = Ed25519PublicKey.from_public_bytes(pinned)
    try:
        public_key.verify(sig, signed)
    except InvalidSignature:
        eprint("verify: signature invalid")
        return 1

    try:
        feed = validate_feed(json.loads(signed.decode("utf-8")))
    except (UnicodeDecodeError, json.JSONDecodeError, Refusal) as exc:
        eprint(f"verify: feed document invalid: {exc}")
        return 1

    builds = ", ".join(f"{r['version']}+{r['build']}" for r in feed["releases"])
    print(f"verify: OK ({args.verify}; releases: {builds})")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--feed", help="unsigned feed JSON to sign")
    parser.add_argument("--out", help="where to write the signed envelope")
    parser.add_argument("--verify", help="verify an existing signed envelope")
    default_key = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                               "public.key")
    parser.add_argument("--public-key", default=default_key,
                        help="pinned public key file (default: public.key "
                             "next to this script)")
    args = parser.parse_args()

    try:
        if args.verify:
            return cmd_verify(args)
        if not args.feed or not args.out:
            parser.error("--feed and --out are required when signing")
        return cmd_sign(args)
    except Refusal as exc:
        eprint(f"refused: {exc}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
