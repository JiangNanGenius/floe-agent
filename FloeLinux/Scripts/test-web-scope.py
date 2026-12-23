#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Local synthetic workspaces, socketpair owner, ephemeral loopback HTTP, JSONL model."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from http.client import HTTPConnection
import runpy
import sys
import time
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
import agent
import browser
import web_scope
import device
import tasks
import workbench
from store import Reject, Store, decode, encode, uid


ENGINE = base["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r'''
assert mode == "agent" and "exec.shell" not in names
if prompt == "text":
    assert names == ["user.question"]
    assert call(1, "files.read", path="read.txt")["error"]
    assert call(2, "files.list")["error"]
    assert call(3, "files.create", path="new.txt", content="output")["error"]
if prompt == "files":
    assert call(1, "files.read", path="read.txt")["text"] == "local text"
    assert call(2, "files.read", path="alias.txt")["error"]
    assert call(3, "files.read", path="other/private.txt")["error"]
    assert call(4, "files.read", path="../read.txt")["error"]
    assert "read.txt" in call(5, "files.list")["text"]
if prompt in ("allow", "deny"):
    assert call(6, "files.create", path="new.txt", content="output")["error"] == (prompt == "deny")
if prompt == "ask":
    assert call(7, "user.question", question="Choice")["text"] == "confirmed"
if prompt == "native":
    assert "files.read" in names
    assert any(m["role"] == "assistant" and m["content"] == "answer text" for m in start["messages"])
event("delta", text="answer " + prompt)
event("done")
'''


class Web(unittest.TestCase):
    native = base["Modes"].native
    read = base["Modes"].read
    call = base["Modes"].call

    def setUp(self):
        base["Modes"].setUp(self)
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE)

    def api(self, path="/api/state", body=None):
        return workbench.api(self.store, "GET" if body is None else "POST", path, body or {})

    def row(self):
        return next(p for p in self.native(action="web-scope", mode="list")["projects"]
                    if p["id"] == self.grant)

    def update(self, shared=True, files=False, old=None):
        data = self.native(action="web-scope", mode="set", projectID=self.grant,
                           revision=(old or self.row())["revision"], shared=shared, files=files)
        self.assertNotIn("failure", data)
        return self.row()

    def create(self, text="text"):
        return self.api("/api/tasks", dict(projectID=self.row()["revision"], text=text, operationID=uid()))

    def cli(self, action, *options):
        with patch.object(sys, "argv", ["device", "--state-root", str(self.store.root), action,
                                       "--project", self.project, *options]):
            return workbench.cli(self.store, device.parse(), None)

    def test_old_local_only_cli_and_draft(self):
        old = workbench.draft(self.store, self.grant, None)
        saved = workbench.draft(self.store, self.grant, None,
                                dict(old, content="private", anchor=2, cursor=2))
        self.assertEqual(self.api()["projects"], [])
        self.assertFalse(self.row()["shared"])
        for access in ("text", "files", "off"):
            self.cli("web-project", "--access", access)
            p = self.row()
            self.assertEqual((p["shared"], p["webFiles"]), (access != "off", access == "files"))
            self.assertEqual(p["id"], self.grant)
            self.assertTrue(p["files"])
            self.assertEqual(workbench.draft(self.store, self.grant, None), saved)
            self.assertNotIn("private", str(self.api()))
        self.assertFalse(self.api()["projects"])

    def test_cli_grant_revoke_and_regrant(self):
        for files in ([], ["--files"]):
            self.grant = self.cli("ui-grant", "--workspace", str(self.root), "--name", "Lab", *files)["grantID"]
            p = self.row()
            self.assertTrue(p["shared"])
            self.assertEqual(p["webFiles"], bool(files))
            self.assertEqual(self.api()["projects"], [dict(id=p["revision"], name="Lab")])
            if not files:
                with self.assertRaises(Reject):
                    self.cli("web-project", "--access", "files")
                self.assertEqual(self.native(action="web-scope", mode="set", projectID=self.grant,
                                             revision=p["revision"], shared=True, files=True)["failure"], "notShared")
                old = self.create()
                self.cli("ui-revoke")
                self.assertFalse(self.api()["projects"])
        with self.assertRaises(Reject):
            self.api("/api/tasks/" + old["id"])

    def test_stale_setting_and_scope_change(self):
        first = self.row()
        p = self.update()
        self.assertEqual(self.update(), p)
        self.assertEqual(self.native(action="web-scope", mode="set", projectID=self.grant,
                                     revision=first["revision"], shared=False, files=False)["failure"], "conflict")
        for shared, files in [(False, True), (1, True), (True, "true")]:
            self.assertIn("failure", self.native(action="web-scope", mode="set", projectID=self.grant,
                                                revision=p["revision"], shared=shared, files=files))
        self.assertEqual(self.row(), p)
        old = self.create()
        self.update(files=True)
        self.assertFalse(self.api()["tasks"])
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(old)["status"], "failed")
        self.assertNotEqual(self.row()["revision"], p["revision"])
        self.update(False)
        self.assertIn("failure", self.native(action="web-scope", mode="set", projectID=self.grant,
                                             revision="", shared=True, files=True))

    def test_desktop_agent_and_receipts_stay_private(self):
        shared = self.update()["revision"]
        op = uid()
        local = self.call("start", operationID=op, text="local message", files=[])
        req = dict(projectID=shared, operationID=op, text="local message")
        with self.assertRaises(Reject):
            self.api("/api/tasks", req)
        self.assertFalse(self.api()["tasks"])
        for body in (None, dict(operationID=uid())):
            with self.assertRaises(Reject):
                self.api("/api/tasks/" + local["id"] + ("/stop" if body else ""), body)
        self.assertTrue(self.read(local)["canStop"])
        self.assertNotIn(self.grant, str(self.api()))
        self.assertNotIn(str(self.root), str(self.api()))
        self.assertNotIn("local message", str(self.api()))
        for invalid in (dict(req, projectID=self.grant), dict(req, files=True), dict(req, native=True)):
            with self.assertRaises(Reject):
                self.api("/api/tasks", invalid)

    def test_web_replay_stop_and_restart(self):
        first = self.update()
        req = dict(projectID=first["revision"], operationID=uid(), text="text")
        t = self.api("/api/tasks", req)
        self.store = Store(self.store.root)
        self.assertEqual(self.api("/api/tasks", req)["id"], t["id"])
        with self.assertRaises(Reject):
            self.call("start", operationID=req["operationID"], text="text", files=[])
        path = "/api/tasks/" + t["id"]
        stop = dict(operationID=uid())
        for _ in range(2):
            self.assertFalse(self.api(path + "/stop", stop)["canStop"])
        self.update(False)
        new = self.update()
        for suffix, body in [(path, None), (path + "/stop", stop), ("/api/tasks", req),
                             ("/api/tasks", dict(req, projectID=new["revision"]))]:
            with self.assertRaises(Reject):
                self.api(suffix, body)
        self.assertFalse(self.api()["tasks"])
        self.assertTrue(self.read(t))

    def test_web_only_limit_and_exact_run(self):
        self.update()
        t = self.create()
        with self.store.tx() as db:
            for _ in range(105):
                local = workbench.queued_task(db, self.project, self.grant, "local", "agent", "model", False)
                tasks.finish(db, local, "completed")
        self.assertEqual([r["id"] for r in self.api()["tasks"]], [t["id"]])
        with self.store.tx() as db:
            old = workbench.get_task(self.store, db, t["id"])
            old.update(run=uid(), output="different run")
            tasks.save(db, old)
        self.assertFalse(self.api()["tasks"])
        with self.assertRaises(Reject):
            self.api("/api/tasks/" + t["id"])

    def test_same_name_two_grants(self):
        other = self.base / "other-root"
        other.mkdir()
        with self.store.tx() as db:
            gid = self.store.grant(db, "workbench", uid(), "Lab", other, False, False, workbench=True)
        self.update()
        t = self.create()
        self.assertEqual(self.api()["projects"], [dict(id=t["projectID"], name="Lab")])
        self.assertEqual(self.row()["webName"], "Lab")
        self.native(action="web-scope", mode="set", projectID=gid, shared=True, files=False, revision="")
        rows = self.api()["projects"]
        self.assertEqual([r["name"] for r in rows], ["1 · Lab", "2 · Lab"])
        labels = {r["revision"]: r["webName"] for r in self.native(action="web-scope", mode="list")["projects"]
                  if r["shared"]}
        self.assertEqual({r["id"]: r["name"] for r in rows}, labels)
        self.assertNotIn(gid, str(rows))
        self.assertNotIn(self.grant, str(rows))
        self.assertNotIn(str(self.base), str(rows))
        self.assertNotEqual(rows[0]["id"], rows[1]["id"])
        key = next(r["id"] for r in rows if r["id"] != t["projectID"])
        second = self.api("/api/tasks", dict(projectID=key, text="text", operationID=uid()))
        self.update(False)
        self.assertEqual([r["id"] for r in self.api()["tasks"]], [second["id"]])
        self.assertEqual(self.api()["projects"], [dict(id=key, name="Lab")])
        with self.assertRaises(Reject):
            self.read(second)
        result = self.native(action="compose", mode="read", projectID=gid, task=second["id"])
        self.assertEqual(result["projectID"], gid)
        with self.assertRaises(Reject):
            self.api("/api/tasks/" + t["id"])

    def test_label_collision_and_unavailable_root(self):
        self.update()
        for i, name in enumerate(["Lab", "1 · Lab"]):
            root = self.base / str(i)
            root.mkdir()
            with self.store.tx() as db:
                gid = self.store.grant(db, "workbench", uid(), name, root, False, False, workbench=True)
                web_scope.change(db, gid, True, False)
        self.assertEqual({p["name"] for p in self.api()["projects"]}, {"1 · Lab", "2 · Lab", "3 · Lab"})
        (self.base / "0").rename(self.base / "absent")
        self.assertEqual({p["name"] for p in self.api()["projects"]}, {"1 · Lab", "Lab"})
        self.assertEqual(self.row()["webName"], "Lab")

    def test_executor_off_and_local_access(self):
        self.update(files=True)
        t = self.create("files")
        with self.store.tx() as db:
            Store.update(db, executor=False)
        self.assertFalse(self.api()["projects"])
        with self.assertRaises(Reject):
            self.api("/api/tasks/" + t["id"])
        self.update(False)
        with self.store.tx() as db:
            Store.update(db, executor=True)
        self.assertFalse(self.api()["tasks"])
        self.assertTrue(self.read(t))

    def test_changed_root(self):
        self.update(files=True)
        t = self.create("files")
        self.root.rename(self.base / "previous")
        self.root.mkdir()
        self.assertFalse(self.api()["projects"])
        self.assertFalse(self.api()["tasks"])
        with self.assertRaises(Reject):
            self.cli("web-project", "--access", "text")
        with self.assertRaises(Reject):
            self.api("/api/tasks/" + t["id"])
        self.assertTrue(self.worker.next_task())
        self.assertFalse(list(self.root.iterdir()))
        self.update(False)

    def test_worker_files_and_native_follow(self):
        self.update()
        web = self.create()
        self.assertTrue(self.worker.next_task())
        item = self.read(web)
        self.assertEqual(item["answer"], "answer text")
        follow = self.call("follow", task=item["id"], run=item["run"], operationID=uid(), text="native")
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(follow)["answer"], "answer native")
        self.assertEqual([row["id"] for row in self.api()["tasks"]], [web["id"]])
        with self.assertRaises(Reject):
            self.api("/api/tasks/" + follow["id"])
        self.update(files=True)
        second = self.create("files")
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.api("/api/tasks/" + second["id"])["answer"], "answer files")
        self.assertFalse((self.root / "new.txt").exists())

    def approval(self, decision, revoke=False, after=False):
        self.update(files=True)
        task = self.create(decision)
        with ThreadPoolExecutor(max_workers=1) as pool:
            job = pool.submit(self.worker.next_task)
            try:
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    pending = self.native(action="pending", task=task["id"])
                    if pending:
                        break
                    time.sleep(.02)
                card = pending["card"]["pendingApproval"]
                self.assertNotIn("card", self.api("/api/tasks/" + task["id"]))
                self.assertFalse((self.root / "new.txt").exists())
                if revoke:
                    self.update(False)
                    self.update(files=True)
                result = self.native(action="resolve", args=dict(task=task["id"], run=pending["run"],
                                     id=uid(), call=card["callID"], decision=decision), answer=None)
                self.assertEqual("failure" in result, revoke)
                self.assertTrue(job.result(timeout=5))
            finally:
                if not job.done():
                    self.stop.set()
        self.assertEqual(self.read(task)["status"], "failed" if revoke or after else "completed")
        self.assertEqual((self.root / "new.txt").exists(), decision == "allow" and not revoke and not after)

    def test_revoked_while_waiting(self):
        self.approval("allow", revoke=True)

    def test_commit_revalidates_after_approval(self):
        # Inject an owner revoke alongside the durable in-flight marker,
        # just before the separate file commit transaction.
        recorded = []
        def save(db, t):
            tasks.save(db, t)
            if t.get("inFlight") and not recorded:
                recorded.append(t["inFlight"]["tool"])
                web_scope.change(db, self.grant, False, False)

        with patch.object(agent, "save", save):
            self.approval("allow", after=True)
        self.assertEqual(recorded, ["files.create"])
        self.assertFalse(self.api()["projects"])

    def test_owner_denies(self):
        self.approval("deny")

    def test_owner_approves(self):
        self.approval("allow")
        self.assertEqual((self.root / "new.txt").read_text(), "output")

    def test_question_answer_after_web_closed(self):
        with patch.object(browser, "assets", return_value=True), patch.object(browser, "display_mode", return_value="headless"):
            srv = browser.Browser(self.store)
        self.addCleanup(srv.close)
        self.update()
        task = self.create("ask")
        with ThreadPoolExecutor(max_workers=1) as pool:
            job = pool.submit(self.worker.next_task)
            try:
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    pending = self.native(action="pending", task=task["id"])
                    if pending:
                        break
                    time.sleep(.02)
                path = "/api/tasks/" + task["id"]
                self.assertEqual(self.api(path)["status"], "waiting")
                self.assertNotIn("pendingQuestion", self.api(path))
                self.assertFalse(srv.status("off")["enabled"])
                q = pending["card"]["pendingQuestion"]
                result = self.native(action="resolve", args=dict(task=task["id"], run=pending["run"],
                                     id=uid(), request=q["requestID"]), answer="confirmed")
                self.assertNotIn("failure", result)
                self.assertTrue(job.result(timeout=5))
            finally:
                if not job.done():
                    self.stop.set()
        self.assertEqual(self.read(task)["status"], "completed")
        self.assertEqual(self.api(path)["answer"], "answer ask")

    def test_http_lifecycle(self):
        with patch.object(browser, "assets", return_value=True), patch.object(browser, "display_mode", return_value="headless"):
            srv = browser.Browser(self.store)
        self.addCleanup(srv.close)

        def http(path, body=None, bearer=None, code=200):
            self.assertEqual(srv.server.server_address[0], "127.0.0.1")
            conn = HTTPConnection("127.0.0.1", srv.server.server_port, timeout=3)
            try:
                headers = {"Content-Type": "application/json"}
                if bearer:
                    headers["Authorization"] = "Bearer " + bearer
                conn.request("GET" if body is None else "POST", path,
                             None if body is None else encode(body), headers)
                response = conn.getresponse()
                self.assertEqual(response.status, code)
                return decode(response.read())
            finally:
                conn.close()

        def pair():
            return http("/api/pair", dict(ticket=srv.status("pair")["ticket"]))["token"]

        self.assertEqual(srv.status("status")["preference"], "auto")
        a, b = pair(), pair()
        self.assertFalse(http("/api/state", bearer=a)["projects"])
        http("/api/web-scope", dict(mode="list"), a, 404)
        p = self.update()
        req = dict(projectID=p["revision"], text="text", operationID=uid())
        t = http("/api/tasks", req, a)
        path = "/api/tasks/" + t["id"]
        self.assertEqual(http("/api/tasks", req, b)["id"], t["id"])
        self.assertFalse(srv.status("off")["enabled"])
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(t)["answer"], "answer text")
        srv.status("on")
        for old in (a, b):
            http(path, bearer=old, code=401)
        a, b = pair(), pair()
        self.assertEqual(http(path, bearer=a)["answer"], "answer text")
        self.update(False)
        for token in (a, b):
            self.assertFalse(http("/api/state", bearer=token)["projects"])
            http(path, bearer=token, code=403)
            http(path + "/stop", dict(operationID=uid()), token, 403)
        self.update()
        http("/api/tasks", req, a, 403)
        self.assertFalse(http("/api/state", bearer=b)["tasks"])


if __name__ == "__main__":
    unittest.main()
