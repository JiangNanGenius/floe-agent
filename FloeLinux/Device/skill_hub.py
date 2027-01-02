# SPDX-License-Identifier: MPL-2.0
"""Public metadata only. Detached signature is verified again on every cache read."""
import base64
import http.client
import re
import subprocess

from store import Reject, check, decode, digest, encode, text

REPO = "JiangNanGenius/floe-skill-hub"


def download(host, path, maximum):
    client = http.client.HTTPSConnection(host, timeout=6)
    try:
        client.request("GET", path, headers={"User-Agent": "Floe-Linux"})
        response = client.getresponse()
        check(response.status == 200, "unavailable")
        data = response.read(maximum + 1)
        check(0 < len(data) <= maximum)
        return data
    finally:
        client.close()


def verified(engine, data, signature):
    proof = decode(signature)
    check(proof["keyID"] == "official-2026-09")
    sig = base64.b64decode(proof["signature"], validate=True)
    check(len(sig) == 64 and len(data) <= 4194304)
    result = subprocess.run([engine, "--verify-hub"], input=sig + data, timeout=4,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd="/")
    check(result.returncode == 0 and result.stdout.strip() == b"verified")
    payload = decode(data)
    check(payload["schemaVersion"] == 3 and payload["channel"] == "ios"
          and payload["publisher"] == "JiangNanGenius" and payload["hubRepository"] == REPO
          and payload["feedStatus"] == "production" and type(payload["entries"]) is list)
    rows = []
    seen = set()
    for entry in payload["entries"]:
        if entry["status"].get("published") is not True:
            continue
        identifier = text(entry["id"], 128)
        check(identifier not in seen)
        seen.add(identifier)
        def localized(key):
            value = entry[key]
            default = text(value["en"], 4096)
            return [default, text(value.get("zh-Hans") or default, 4096)]
        platforms = ", ".join(text(p, 40) for p in entry["runtime"]["installPlatforms"])
        rows.append(dict(id="hub/" + identifier, title=localized("name"), description=localized("description"),
                         version=text(entry["version"], 64), source=REPO + " · " + platforms))
    check(rows and len(encode(rows)) < 750000)
    return rows


def catalog(store, engine, refresh=False):
    with store.tx() as db:
        db.execute("CREATE TABLE IF NOT EXISTS skill_catalog(id INTEGER PRIMARY KEY,sha TEXT,data BLOB,sig BLOB)")
        old = db.execute("SELECT sha,data,sig FROM skill_catalog WHERE id=1").fetchone()
    if not refresh:
        return verified(engine, old[1], old[2]) if old else []
    try:
        sha = decode(download("api.github.com", f"/repos/{REPO}/git/ref/heads/main", 16384))["object"]["sha"]
        check(re.fullmatch("[a-f0-9]{40}", sha))
    except (OSError, Reject, http.client.HTTPException):
        # Anonymous API quota is shared. A moving branch is safe only after signature verification.
        sha = "main"
    def read(ext, limit):
        return download("raw.githubusercontent.com", f"/{REPO}/{sha}/catalog-full.{ext}", limit)
    data, sig = read("json", 4194304), read("sig", 2048)
    rows = verified(engine, data, sig)
    if sha == "main":
        sha = digest(data)
    with store.tx() as db:
        current = db.execute("SELECT sha FROM skill_catalog WHERE id=1").fetchone()
        check((current[0] if current else None) == (old[0] if old else None), "conflict")
        db.execute("INSERT OR REPLACE INTO skill_catalog VALUES(1,?,?,?)", (sha, data, sig))
    return rows
