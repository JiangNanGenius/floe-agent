# SPDX-License-Identifier: MPL-2.0
"""Discover stable Linux desktop releases, independently of the repository latest pointer."""
import json
import re
from skill_hub import download

REPO = "JiangNanGenius/floe-agent"
CURRENT = (1, 1, 8)


def _api():
    for page in range(1, 5):
        body = download("api.github.com", f"/repos/{REPO}/releases?per_page=30&page={page}", 4194304)
        rows = json.loads(body)
        found = []
        for release in rows:
            tag = release["tag_name"]
            match = re.fullmatch(r"floe-linux-v(\d+\.\d+\.\d+)(-r\d+)?", tag)
            if not match or release["draft"] or release["prerelease"]:
                continue
            version = match[1]
            package = f"floe-linux-desktop-{version}-x86_64.tar.gz"
            assets = {a["name"] for a in release["assets"] if a["state"] == "uploaded" and a["size"] > 0}
            if {package, package + ".sha256"} <= assets:
                found.append((tuple(map(int, version.split("."))), tag))
        if found:
            version, tag = max(found)
            return dict(newer=version > CURRENT, tag=tag, url=f"https://github.com/{REPO}/releases/tag/{tag}")
        if len(rows) < 30:
            break
    raise ValueError("No published Linux desktop release")


def latest():
    try:
        return _api()
    except Exception:
        # Public release pages remain available when the anonymous API quota runs out.
        html = download("github.com", f"/{REPO}/releases?q=Floe+Linux", 2097152).decode()
        candidates = []
        for section in html.split('<section id="release-')[1:]:
            tag = section.split('"', 1)[0]
            match = re.fullmatch(r"floe-linux-v(\d+\.\d+\.\d+)(-r\d+)?", tag)
            if match and "Pre-release" not in section.split("</section>", 1)[0]:
                candidates.append((tuple(map(int, match[1].split("."))), tag, match[1]))
        version, tag, name = max(candidates)
        files = download("github.com", f"/{REPO}/releases/expanded_assets/{tag}", 1048576).decode()
        prefix = f'/{REPO}/releases/download/{tag}/floe-linux-desktop-{name}-x86_64.tar.gz'
        if not all(f'href="{prefix}{ext}"' in files for ext in ("", ".sha256")):
            raise ValueError("Incomplete release")
        return dict(newer=version > CURRENT, tag=tag, url=f"https://github.com/{REPO}/releases/tag/{tag}")
