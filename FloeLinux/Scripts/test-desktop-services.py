#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise only native workbench paths in private fixtures. No external accounts."""
import os
from pathlib import Path
import runpy
import sys
import threading
import time
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import desktop_ops
import document_review
import models
import native_workspace
import public_web
import skill_hub
import skill_panel
import task_access
import web_scope
import workbench
from store import Reject, decode, encode, uid

ENGINE = base["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r"""
if prompt == "private":
    assert "files.create" in names and "exec.shell" not in names
    assert call(1, "files.read", path="../devices.sqlite3")["error"]
    assert not call(2, "files.create", path="owned.txt", content="private text")["error"]
    assert call(3, "files.read", path="owned.txt")["text"] == "private text"
elif prompt == "again":
    assert call(4, "files.read", path="owned.txt")["text"] == "private text"
elif prompt == "public":
    assert "web.fetch" in names and "web.search" not in names
    assert call(5, "web.fetch", url="https://127.0.0.1")["error"]
    assert call(6, "web.fetch", url="https://example.com", path="read.txt")["error"]
elif prompt == "skill":
    assert "skill.read" in names
    output = json.loads(call(7, "skill.read", id="project-inventory")["text"])
    assert output["untrustedText"].startswith("---")
else:
    assert call(8, "files.read", path="owned.txt")["error"]
event("delta", text="done")
event("done")
"""


class Desktop(unittest.TestCase):
    setUp = base["Modes"].setUp
    native = base["Modes"].native
    start = base["Modes"].start
    call = base["Modes"].call

    def begin(self, prompt, **kw):
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE)
        return desktop_ops.request(self.store, dict(mode="start", ordinary=True, privateFiles=True, projectID=None,
                                                   files=[], operationID=uid(), taskMode="agent", text=prompt) | kw)

    def complete(self, task):
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.native(action="compose", mode="read", task=task["id"])["answer"], "done")

    def test_private_task_files(self):
        for mode in ("chat", "plan"):
            with self.assertRaises(Reject):
                self.begin("private", taskMode=mode)
        first = self.begin("private")
        directory = self.store.root / "PrivateTasks" / first["id"]
        self.assertEqual(directory.stat().st_mode & 0o777, 0o700)
        worker = threading.Thread(target=self.worker.next_task, daemon=True)
        worker.start()
        for _ in range(100):
            card = self.native(action="pending", task=first["id"])
            if card:
                break
            time.sleep(.03)
        self.assertFalse((directory / "owned.txt").exists())
        approval = card["card"]["pendingApproval"]
        workbench.resolve(self.store, dict(task=first["id"], run=first["run"], call=approval["callID"],
                                           decision="allow", id=uid()), None)
        worker.join(5)
        self.assertEqual((directory / "owned.txt").read_text(), "private text")
        second = desktop_ops.request(self.store, dict(mode="follow", projectID=None, task=first["id"],
                                                       run=first["run"], operationID=uid(), text="again"))
        self.assertEqual(second["privateFolder"], first["privateFolder"])
        self.complete(second)
        other = self.begin("other")
        self.assertNotEqual(other["privateFolder"], first["privateFolder"])
        self.complete(other)
        directory.rename(directory.with_name("saved"))
        directory.symlink_to(self.root)
        self.assertIn("failure", self.native(action="compose", mode="read", task=first["id"]))

    def test_revoke_grant(self):
        with self.store.tx() as db:
            web_scope.change(db, self.grant, True, True)
            grant = desktop_ops.binding(self.store, db, self.grant)
            task_access.draft(db, grant, models.current(db)["binding"])
        native_workspace.permission(self.store, self.grant, False)
        with self.store.tx() as db:
            self.assertFalse(desktop_ops.binding(self.store, db, self.grant)["files"])
            self.assertFalse(db.execute("SELECT shared FROM web_projects WHERE grantID=?", (self.grant,)).fetchone()[0])
            self.assertFalse(db.execute("SELECT 1 FROM desktop_pending_consent").fetchone())
        native_workspace.permission(self.store, self.grant, True)
        self.assertFalse(workbench.api(self.store, "GET", "/api/state", {})["projects"])
        self.start()
        with self.assertRaises(Reject):
            native_workspace.permission(self.store, self.grant, False)

    def test_builtin_skill(self):
        for language in (0, 1):
            rows = list(skill_panel.included(lambda *names: names[language]))
            self.assertEqual(len(rows), 3)
        row = rows[0]
        result = self.native(action="skills", mode="import", id=row["id"], revision=None, source=row["source"])
        saved, = result["skills"]
        self.assertFalse(saved["enabled"])
        self.native(action="skills", mode="enable", id=row["id"], revision=saved["revision"], enabled=True)
        self.complete(self.begin("skill"))

    def test_public_policy(self):
        self.assertEqual(public_web.schemas({}), [])
        page = public_web.reader()
        for address in ("https://127.0.0.1", "https://10.0.0.1", "http://example.com", "https://[::1]/"):
            with self.assertRaises(page.Failure):
                page.url(address)
        policy = public_web.save(self.store, "", True, "")
        self.complete(self.begin("public"))
        other = public_web.save(self.store, policy["revision"], True, "https://example.com/search")
        self.assertEqual([x["name"] for x in public_web.schemas(other, "_")], ["web_fetch", "web_search"])
        with self.assertRaises(Reject):
            public_web.execute(self.store, policy, "web.fetch", dict(url="https://example.com"), lambda: None, "")
        with self.assertRaises(Reject):
            public_web.execute(self.store, other, "web.search", dict(query="private"), lambda: None, "private")

    def test_models(self):
        session = self.worker.credentials
        def request(mode, **values):
            return session.request(self.store, dict(mode=mode, **values), self.engine)
        key = uid()
        cfg = dict(provider="chat", baseUrl="https://example.com", model="m", key=key,
                   selectedModels=["m", "r"], reviewer="r", thinking=True)
        with self.assertRaises(Reject):
            request("save", revision=request("read")["revision"], **dict(cfg, reviewer="unknown"))
        with patch.object(models, "credential", side_effect=lambda mode, *_: key if mode == "lookup" else ""):
            request("save", revision=request("read")["revision"], keyring=True, **cfg)
            self.assertTrue(models.Session(self.store).request(self.store, {"mode": "read"}, self.engine)["authenticated"])
            info = request("read")
            self.assertEqual(info["selectedModels"], ["m", "r"])
            self.assertNotIn(key.encode(), encode(info))
            self.assertNotIn(key.encode(), self.store.path.read_bytes())
            with self.assertRaises(Reject):
                request("save", revision=info["revision"], **dict(cfg, key="", reuse=True, baseUrl="https://example.org"))
            request("save", revision=info["revision"], **dict(cfg, key="", reuse=True, model="r"))
        self.assertFalse(models.Session(self.store).request(self.store, {"mode": "read"}, self.engine)["authenticated"])

    @unittest.skipUnless(os.environ.get("FLOE_TEST_HUB"), "requires detached catalog and real engine")
    def test_signed_catalog(self):
        host = Path(os.environ["FLOE_TEST_CORE_HOST"])
        root = Path(os.environ["FLOE_TEST_HUB"])
        data, sig = [(root / ("catalog-full." + s)).read_bytes() for s in ("json", "sig")]
        def load(payload):
            with patch.object(skill_hub, "download", side_effect=[encode(dict(object=dict(sha="a"*40))), payload, sig]):
                return skill_hub.catalog(self.store, host, True)
        rows = load(data)
        self.assertEqual(len(rows), 81)
        with self.assertRaises(Reject):
            load(data + b" ")
        self.assertEqual(skill_hub.catalog(self.store, host), rows)


if __name__ == "__main__":
    unittest.main()
