#!/usr/bin/env python3
"""One tag policy for the Gitee refs, release selection and asset upload steps."""
import argparse
import json
import re
import sys

TAG_PATTERN = re.compile(
    r"(?:v[0-9A-Za-z._-]{1,120}|floe-linux-(?:guest|template)-[0-9A-Za-z._-]{1,120}"
    r"|floe-linux-v[0-9]+\.[0-9]+\.[0-9]+(?:-r[0-9]+)?)"
)


def supported(tag):
    return isinstance(tag, str) and len(tag) <= 140 and TAG_PATTERN.fullmatch(tag) is not None


def latest(releases):
    return next((r["tag_name"] for r in releases
                 if not r.get("draft") and supported(r.get("tag_name"))), "")


def destination(tag, requested):
    if not supported(tag):
        raise ValueError("Unsupported release tag")
    if requested == "auto":
        return "floe-linux-images" if tag.startswith("floe-linux-v") else "floe-agent"
    if requested == "floe-agent" or (requested == "floe-linux-images" and tag.startswith("floe-linux-")):
        return requested
    raise ValueError("Unsupported repository for this release")


def main():
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--latest", action="store_true")
    mode.add_argument("--filter", action="store_true")
    mode.add_argument("--tag")
    parser.add_argument("--repository", choices=("auto", "floe-agent", "floe-linux-images"))
    args = parser.parse_args()
    if args.latest:
        print(latest(json.load(sys.stdin)))
    elif args.filter:
        for line in sys.stdin:
            tag = line.rstrip("\n")
            if supported(tag):
                print(tag)
    elif not supported(args.tag):
        return 1
    elif args.repository:
        try:
            print(destination(args.tag, args.repository))
        except ValueError as exc:
            parser.error(str(exc))
    return 0


if __name__ == "__main__":
    sys.exit(main())
