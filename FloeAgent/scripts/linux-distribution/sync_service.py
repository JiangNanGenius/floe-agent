#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0

"""Trigger a verified import of the current public Floe Linux guest images."""

import argparse
from dataclasses import dataclass
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

REPOSITORY = "JiangNanGenius/floe-agent"
CATALOG_URL = (
    f"https://raw.githubusercontent.com/{REPOSITORY}/main/"
    "FloeAgent/Sources/FloeExecution/Linux/LinuxGuestImageStore.swift"
)
INDEX_URL = "https://www.floe-agent.com/api/v1/distribution"
SYNC_PATH = "/api/v1/distribution/linux-image-sync"
CONTROL_LIMIT = 1024 * 1024
CHUNK_SIZE = 1024 * 1024


class GitHubReleaseRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        target = urlsplit(newurl)
        if (
            urlsplit(req.full_url).hostname != "github.com"
            or target.scheme != "https"
            or target.netloc != "release-assets.githubusercontent.com"
        ):
            raise HTTPError(req.full_url, code, "unexpected redirect", headers, fp)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def public_get(url):
    request = Request(url, headers={"User-Agent": "Floe-Linux-Distribution-Sync"})
    return build_opener(GitHubReleaseRedirect()).open(request, timeout=30)


def read_control(url):
    with public_get(url) as response:
        data = response.read(CONTROL_LIMIT + 1)
    if len(data) > CONTROL_LIMIT:
        raise ValueError("control response exceeds limit")
    return data


@dataclass(frozen=True)
class Image:
    github_asset_id: int
    canonical_url: str
    tag: str
    name: str
    size: int
    sha256: str
    sha512: str

    def index_entry(self):
        return {
            "id": f"{self.sha256}-{self.github_asset_id}",
            "product": "vm",
            "github_asset_id": self.github_asset_id,
            "canonical_url": self.canonical_url,
            "name": self.name,
            "size": self.size,
            "sha256": self.sha256,
            "sha512": self.sha512,
        }


def field(pattern, entry):
    match = re.search(pattern, entry)
    if match is None:
        raise ValueError("incomplete Linux image catalog entry")
    return match[1]


def catalog_images(source):
    catalog = re.search(
        r"(?ms)^    public static let bundled: \[LinuxGuestTrustedImage\] = \[\n(.*?)^    \]$",
        source,
    )
    if catalog is None:
        raise ValueError("missing bundled Linux image catalog")

    entries = re.findall(r"(?ms)^        LinuxGuestTrustedImage\(\n(.*?)^        \),?$", catalog[1])
    if not entries or len(entries) != catalog[1].count("LinuxGuestTrustedImage("):
        raise ValueError("unrecognized Linux image catalog")
    images = []
    for entry in entries:
        if field(r"distributionAllowed: (true|false)\b", entry) == "false":
            continue
        url = field(r'archiveURL: URL\(string: "([^"]+)"\)', entry)
        source_url = re.fullmatch(
            rf"https://github\.com/{REPOSITORY}/releases/download/"
            r"(floe-linux-[A-Za-z0-9._-]+)/(floe-linux-guest-[A-Za-z0-9._-]+\.zip)",
            url,
        )
        if source_url is None:
            raise ValueError("unexpected Linux image release URL")
        images.append(Image(
            github_asset_id=int(field(r"assetPin: LinuxGuestImageAssetPin\(githubAssetID: ([1-9][0-9]*),", entry)),
            canonical_url=url,
            tag=source_url[1],
            name=source_url[2],
            size=int(field(r"assetPin: LinuxGuestImageAssetPin\(githubAssetID: [0-9]+, bytes: ([1-9][0-9]*),", entry)),
            sha256=field(r'sha256: "([a-f0-9]{64})"', entry),
            sha512=field(r'archiveSHA512: "([a-f0-9]{128})"', entry),
        ))
    if not images or len({image.github_asset_id for image in images}) != len(images):
        raise ValueError("missing or duplicate distributable Linux image pins")
    return images


def index_assets(*, allow_stale=False):
    index = json.loads(read_control(f"{INDEX_URL}?sync_check={time.time_ns()}"))
    if index.get("schema_version") != 1 or not isinstance(index.get("assets"), list):
        raise ValueError("unsupported official website distribution index")
    if index.get("stale") is not False:
        if allow_stale:
            return []
        raise ValueError("official website distribution index is stale")
    return index["assets"]


def indexed(assets, image):
    matches = [
        row for row in assets
        if row.get("github_asset_id") == image.github_asset_id or row.get("canonical_url") == image.canonical_url
    ]
    return len(matches) == 1 and all(matches[0].get(key) == value for key, value in image.index_entry().items())


def verify_release(image):
    release = json.loads(read_control(f"https://api.github.com/repos/{REPOSITORY}/releases/tags/{image.tag}"))
    expected = {
        "id": image.github_asset_id,
        "name": image.name,
        "size": image.size,
        "state": "uploaded",
        "browser_download_url": image.canonical_url,
    }
    rows = [row for row in release["assets"] if row["id"] == image.github_asset_id]
    if release["draft"] or release["tag_name"] != image.tag or len(rows) != 1:
        raise ValueError(f"public GitHub release asset missing for {image.github_asset_id}")
    asset = rows[0]
    if any(asset.get(key) != value for key, value in expected.items()):
        raise ValueError(f"GitHub release metadata mismatch for {image.github_asset_id}")
    if asset.get("digest") not in (None, f"sha256:{image.sha256}"):
        raise ValueError(f"GitHub release digest mismatch for {image.github_asset_id}")


def download_verified(image, path):
    sha256 = hashlib.sha256()
    sha512 = hashlib.sha512()
    received = 0
    with public_get(image.canonical_url) as response, path.open("xb") as destination:
        if response.status != 200:
            raise ValueError("GitHub returned an incomplete image response")
        while chunk := response.read(CHUNK_SIZE):
            received += len(chunk)
            if received > image.size:
                raise ValueError("GitHub image exceeds its pinned size")
            sha256.update(chunk)
            sha512.update(chunk)
            destination.write(chunk)
    if (received, sha256.hexdigest(), sha512.hexdigest()) != (image.size, image.sha256, image.sha512):
        raise ValueError(f"downloaded image failed pin verification for {image.github_asset_id}")


def sync_images(importer, staging):
    images = catalog_images(read_control(CATALOG_URL).decode("utf-8"))
    assets = index_assets(allow_stale=True)
    importer_env = dict(os.environ)
    importer_env.pop("FLOE_WEBSITE_VM_SYNC_TOKEN", None)
    for image in images:
        if indexed(assets, image):
            continue
        verify_release(image)
        with tempfile.TemporaryDirectory(prefix="vm-", dir=staging) as work:
            archive = Path(work) / image.name
            metadata = Path(work) / "asset.json"
            download_verified(image, archive)
            metadata.write_text(json.dumps(image.index_entry()) + "\n", encoding="utf-8")
            subprocess.run(
                [str(importer), str(metadata), str(archive)],
                check=True, timeout=180, stdin=subprocess.DEVNULL, env=importer_env,
            )
        for attempt in range(12):
            try:
                assets = index_assets()
            except (OSError, ValueError):
                assets = []
            if indexed(assets, image):
                break
            if attempt < 11:
                time.sleep(5)
        else:
            raise ValueError(f"official website index did not publish verified asset {image.github_asset_id}")
    if not all(indexed(assets, image) for image in images):
        raise ValueError("official website index is missing one or more current Linux images")
    return [image.github_asset_id for image in images]


class SyncJob:
    def __init__(self, run):
        self.run = run
        self.lock = threading.Lock()
        self.pending = False
        self.active = False
        self.status = {"state": "idle"}

    def start(self):
        with self.lock:
            self.pending = True
            if not self.active:
                self.active = True
                self.status = {"state": "queued"}
                threading.Thread(target=self._work, daemon=True).start()
            return self.status

    def snapshot(self):
        with self.lock:
            return self.status

    def _work(self):
        while True:
            with self.lock:
                self.pending = False
                self.status = {"state": "running"}
            try:
                result = {"state": "succeeded", "github_asset_ids": self.run()}
            except Exception as error:
                # HTTP exceptions can include signed redirect URLs.
                logging.error("VM synchronization failed (%s): %s", type(error).__name__,
                              str(error) if isinstance(error, ValueError) else "see importer and service logs")
                result = {"state": "failed"}
            with self.lock:
                if not self.pending:
                    self.status = result
                    self.active = False
                    return


def handler(token, job):
    class SyncHandler(BaseHTTPRequestHandler):
        def do_GET(self):
            self._respond("GET")

        def do_POST(self):
            self._respond("POST")

        def _respond(self, method):
            if self.path != SYNC_PATH:
                self.send_error(404)
                return
            authorization = self.headers.get("Authorization", "").encode("utf-8")
            if not hmac.compare_digest(authorization, token):
                self.send_error(401)
                return
            if method == "POST":
                if self.headers.get("Transfer-Encoding") or self.headers.get("Content-Length", "0") != "0":
                    self.send_error(400)
                    return
                status, payload = 202, job.start()
            else:
                status, payload = 200, job.snapshot()
            data = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, _format, *_args):
            pass

    return SyncHandler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--importer", type=Path, required=True)
    parser.add_argument("--staging", type=Path, required=True)
    args = parser.parse_args()

    secret = os.environ.get("FLOE_WEBSITE_VM_SYNC_TOKEN", "")
    if re.fullmatch(r"[!-~]{32,}", secret) is None:
        parser.error("FLOE_WEBSITE_VM_SYNC_TOKEN must contain at least 32 printable non-space characters")
    if not args.importer.is_absolute() or not args.importer.is_file() or not os.access(args.importer, os.X_OK):
        parser.error("--importer must be an absolute path to an executable file")
    if not args.staging.is_absolute() or not args.staging.is_dir():
        parser.error("--staging must be an absolute path to an existing private directory")

    logging.basicConfig(level=logging.INFO)
    job = SyncJob(lambda: sync_images(args.importer, args.staging))
    token = f"Bearer {secret}".encode("ascii")
    # Only the website reverse proxy should expose this loopback service.
    with ThreadingHTTPServer(("127.0.0.1", args.port), handler(token, job)) as server:
        server.serve_forever()


if __name__ == "__main__":
    main()
