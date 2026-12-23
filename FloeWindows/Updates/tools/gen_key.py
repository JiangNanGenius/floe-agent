#!/usr/bin/env python3
"""Generate an ephemeral Ed25519 keypair for OFFLINE TESTS ONLY.

This is test infrastructure: it lets the PowerShell test suite build the
update library against a throwaway pinned key. The production pinned key and
its private counterpart are owned by the coordinator and must never pass
through this script.

Usage:
  python3 gen_key.py --seed-out <path> --public-key-out <path>

The seed is written with 0o600 permissions and never printed.
"""

import argparse
import base64
import os
import sys

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed-out", required=True,
                        help="path for the raw 32-byte private seed (mode 0600)")
    parser.add_argument("--public-key-out", required=True,
                        help="path for the base64 raw 32-byte public key")
    args = parser.parse_args()

    seed = Ed25519PrivateKey.generate().private_bytes_raw()
    public = Ed25519PrivateKey.from_private_bytes(seed).public_key().public_bytes_raw()

    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    fd = os.open(args.seed_out, flags, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(seed)

    with open(args.public_key_out, "w", encoding="utf-8") as handle:
        handle.write(base64.b64encode(public).decode("ascii") + "\n")

    print(f"ephemeral keypair written (seed: {args.seed_out}, "
          f"public: {args.public_key_out})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
