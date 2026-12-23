#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Local socket, SQLite and Worker. Only the model is synthetic."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
import runpy
import socket
import sys
import threading
import time
import unittest
from unittest.mock import patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import local_reading
import agent
import host
import tasks
import temporary
import workbench
from store import Reject, Store, encode, uid


ENGINE = base["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r'''
if mode == "plan":
    assert "files.create" not in names
    proposal = "长"*10000 if prompt == "long" else "Approved body"
    assert not call(15,"plan.submit",plan=proposal)["error"]
    event("delta",text="Summary only")
else:
    assert mode == "agent" and "plan.submit" not in names
    for forbidden in ("UNSENT","Summary only","local text","read.txt","initial request"):
        assert forbidden not in json.dumps(start["messages"])
    if prompt != "next":
        assert prompt.endswith("Approved body") or prompt.endswith("长"*10000)
    if "No project" in start["messages"][0]["content"]:
        assert names == ["user.question"]
        assert call(18,"files.create",path="review.txt",content="x")["error"]
    elif REVIEW:
        assert "files.create" in names
        assert call(17,"files.create",path="review.txt",content="x")["error"]
    event("delta",text="done")
event("done")
'''


class Plans(unittest.TestCase):
    def native(self, **req):
        # Drain concurrently, like the actual client. A plan may exceed the Unix socket buffer.
        server = object.__new__(host.Host)
        server.store = self.store
        server.temporary_epoch = uid()
        left, right = socket.socketpair()
        with left, right, ThreadPoolExecutor(max_workers=1) as pool:
            left.settimeout(5)
            response = pool.submit(server.local_request, right, threading.Semaphore())
            left.sendall(encode(req))
            left.shutdown(socket.SHUT_WR)
            data = host.read_local(left)
            response.result(timeout=5)
            return data

    def setUp(self):
        base["Modes"].setUp(self)
        self.native(action="web-scope", mode="set", projectID=self.grant, revision="", shared=True, files=True)
        self.assertEqual(len(workbench.api(self.store, "GET", "/api/state", {})["projects"]), 1)
        self.model()

    def model(self, review=False):
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE.replace("REVIEW", str(review)))

    def start(self, **kw):
        req = dict(action="compose", mode="start", taskMode="plan", projectID=self.grant,
                   operationID=uid(), files=[], text="initial request")
        req.update(kw)
        t = self.native(**req)
        self.assertEqual(t["status"], "queued", t)
        self.assertFalse(t["canExecutePlan"])
        return t

    def read(self, t):
        return self.native(action="compose", mode="read", task=t["id"])

    def finish(self, t):
        self.assertTrue(self.worker.next_task())
        out = self.read(t)
        self.assertEqual(out.get("status"), "completed", str(out)[:400])
        return out

    def confirmation(self, t):
        self.assertTrue(t["canExecutePlan"])
        return dict(action="compose", mode="executePlan", task=t["id"], run=t["run"],
                    projectID=t["projectID"], planRevision=t["planRevision"], operationID=uid(),
                    confirmed=True)

    def restart(self):
        self.store = Store(self.store.root)
        self.worker = agent.Worker(self.store, self.engine, self.stop)
        self.worker.recover()

    def test_lost_response_restart(self):
        self.assertTrue(self.native(action="desktop")["planExecution"])
        t = self.finish(self.start())
        req = self.confirmation(t)
        server = object.__new__(host.Host)
        server.store = self.store
        left, right = socket.socketpair()
        with left, right:
            left.sendall(encode(req))
            left.close()
            server.local_request(right, threading.Semaphore())
        self.restart()
        orig = self.read(t)
        self.assertEqual(orig["plan"], "Approved body")
        self.assertFalse(orig["canExecutePlan"])
        self.assertTrue(orig["executionTask"])
        child = self.native(**req)
        self.assertEqual(child["id"], orig["executionTask"])
        self.assertEqual(child["sourcePlan"], t["id"])
        self.assertEqual(child["taskMode"], "agent")
        self.assertEqual(child["prompt"], t["plan"])
        self.assertNotEqual(child["thread"], t["thread"])
        self.assertEqual(self.finish(child)["answer"], "done")
        self.restart()
        self.assertEqual(self.native(**req)["status"], "completed")
        self.assertIn("failure", self.native(**dict(req, operationID=uid())))
        self.assertFalse(self.worker.next_task())

    def follow(self, t):
        return self.native(action="compose", mode="follow", task=t["id"], run=t["run"],
                           projectID=t["projectID"], operationID=uid(), text="next")

    def organize(self, t, change):
        reply = self.native(action="compose", mode="organize", task=t["id"], run=t["run"],
                            projectID=t["projectID"], thread=t["thread"], metadata=t["metadata"],
                            change=change, confirmed=True)
        self.assertEqual(reply, dict(ok=True))

    def denied(self, req):
        self.assertIn("failure", self.native(**req))

    def revoke(self):
        workbench.cli(self.store, SimpleNamespace(action="ui-revoke", project=self.project), None)

    def test_confirmation_scope_and_revision(self):
        t = self.finish(self.start())
        req = self.confirmation(t)
        for k, v in dict(confirmed=False, task=uid(), run=uid(), projectID=uid(), planRevision="old",
                         operationID="bad", text="UNSENT", files=[], taskMode="plan", ordinary=True).items():
            with self.subTest(field=k):
                self.denied(dict(req, **{k: v}))
        self.denied(dict(req, confirmed=1))
        for k in ("projectID", "confirmed", "planRevision", "operationID", "run"):
            self.denied({key: value for key, value in req.items() if key != k})
        self.organize(t, "archive")
        self.assertFalse(self.read(t)["canExecutePlan"])
        self.denied(req)
        self.organize(self.read(t), "restore")
        self.denied(req)
        self.assertFalse(self.worker.next_task())
        self.assertEqual(self.native(**self.confirmation(self.read(t)))["status"], "queued")

    def test_stale_turn_and_execution_follow(self):
        old = self.finish(self.start())
        stale = self.confirmation(old)
        plan = self.finish(self.follow(old))
        self.assertFalse(self.read(old)["canExecutePlan"])
        self.denied(stale)
        req = self.confirmation(plan)
        root = self.finish(self.native(**req))
        follow = self.finish(self.follow(root))
        self.restart()
        self.assertEqual(self.read(plan)["executionTask"], root["id"])
        self.assertEqual(self.read(root)["nextTask"], follow["id"])
        self.assertEqual(self.read(follow)["sourcePlan"], plan["id"])
        self.assertEqual(self.read(follow)["thread"], root["id"])
        self.assertEqual(self.native(**req)["id"], root["id"])
        self.assertEqual([p["id"] for p in self.read(plan)["history"]], [old["id"]])
        self.assertEqual([p["id"] for p in self.read(follow)["history"]], [root["id"]])
        self.assertEqual(workbench.api(self.store, "GET", "/api/state", {})["tasks"], [])
        with self.store.tx() as db:
            for turn, ids in ((plan, [old["id"], plan["id"]]), (follow, [root["id"], follow["id"]])):
                turns, _ = local_reading.thread(db, self.store, self.grant, turn["id"], lambda: True)
                self.assertEqual([row["id"] for row in turns], ids)
        new_plan = self.finish(self.follow(plan))
        self.assertIsNone(new_plan["executionTask"])
        self.assertTrue(new_plan["canExecutePlan"])
        self.assertEqual(self.read(follow)["sourcePlan"], plan["id"])
        self.denied(dict(self.confirmation(new_plan), operationID=req["operationID"]))

    def test_concurrent_confirmations(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        gate = threading.Barrier(6)

        def send(i):
            gate.wait(timeout=5)
            return self.native(**(req if i < 3 else dict(req, operationID=uid())))

        with ThreadPoolExecutor(max_workers=6) as pool:
            replies = list(pool.map(send, range(6)))
        target = self.read(plan)["executionTask"]
        self.assertTrue(target)
        self.assertEqual({r["id"] for r in replies if "id" in r}, {target})
        self.assertTrue(all("id" in r or r.get("failure") == "conflict" for r in replies))
        with self.store.tx() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM tasks").fetchone()[0], 2)
        self.finish(dict(id=target))
        self.assertFalse(self.worker.next_task())

    def test_no_draft_or_attachment_sent(self):
        attached = self.native(action="compose", mode="attach", projectID=self.grant, path="read.txt")
        plan = self.finish(self.start(files=[attached]))
        change = dict(revision=None, content="UNSENT", anchor=1, cursor=4, operationID=uid())
        home = workbench.draft(self.store, self.grant, None, dict(change, project=self.grant, files=[attached]))
        own = workbench.draft(self.store, self.grant, plan["id"], change)
        (self.root / "read.txt").unlink()
        child = self.finish(self.native(**self.confirmation(plan)))
        self.assertEqual(child["attachments"], [])
        self.assertEqual(child["history"], [])
        self.assertEqual(self.read(plan)["attachments"], [attached])
        self.assertEqual(workbench.draft(self.store, self.grant, plan["id"]), own)
        self.assertEqual(workbench.draft(self.store, self.grant, None), home)

    def test_long_plan_not_truncated(self):
        t = self.finish(self.start(text="long"))
        self.assertEqual(t["plan"], "长" * 10000)
        child = self.finish(self.native(**self.confirmation(t)))
        self.assertEqual(child["prompt"], t["plan"])

    def test_no_project_retains_ceiling(self):
        t = self.finish(self.start(projectID=None, ordinary=True))
        req = self.confirmation(t)
        self.denied(dict(req, projectID=self.grant))
        out = self.finish(self.native(**req))
        self.assertIsNone(out["projectID"])
        self.assertEqual(out["sourcePlan"], t["id"])
        self.assertFalse((self.root / "review.txt").exists())
        self.assertEqual(self.native(**req)["id"], out["id"])
        self.assertEqual(self.read(t)["executionTask"], out["id"])

    def test_approval_was_not_granted_by_confirmation(self):
        self.model(review=True)
        plan = self.finish(self.start())
        child = self.native(**self.confirmation(plan))
        worker = threading.Thread(target=self.worker.next_task, daemon=True)
        worker.start()
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                card = self.native(action="pending", task=child["id"])
                if card:
                    break
                time.sleep(.03)
            self.assertFalse((self.root / "review.txt").exists())
            call = card["card"]["pendingApproval"]["callID"]
            workbench.resolve(self.store, dict(task=child["id"], run=child["run"], id=uid(),
                                               call=call, decision="deny"), None)
            worker.join(5)
            self.assertFalse(worker.is_alive())
            self.assertEqual(self.read(child)["status"], "completed")
            self.assertFalse((self.root / "review.txt").exists())
        finally:
            if worker.is_alive():
                self.stop.set()
                worker.join(3)

    def test_revoked_then_new_grant_cannot_resume_old_plan(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        child = self.native(**req)
        self.revoke()
        self.denied(req)
        self.assertIn("failure", self.read(child))
        with self.store.tx() as db:
            grant = self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        self.assertNotEqual(self.grant, grant)
        self.restart()
        self.denied(req)
        self.denied(dict(req, projectID=grant, operationID=uid()))
        self.assertIn("failure", self.read(plan))
        self.assertIn("failure", self.follow(child))
        with self.store.tx() as db:
            for turn in (plan, child):
                with self.assertRaises(Reject):
                    local_reading.thread(db, self.store, grant, turn["id"], lambda: True)
        with patch.object(self.worker, "run") as run:
            self.assertTrue(self.worker.next_task())
            run.assert_not_called()
        with self.store.tx() as db:
            prior = tasks.load(db, child["id"], "workbench", local=True)
            self.assertEqual(prior["phase"], "blocked")

    def test_replaced_root(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        self.root.rename(self.base / "original")
        self.root.mkdir()
        self.denied(req)
        self.assertIn("failure", self.read(plan))
        self.assertFalse(self.worker.next_task())

    def test_changed_model_or_older_task(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        with self.store.tx() as db:
            Store.update(db, model="different")
        self.assertFalse(self.read(plan)["canExecutePlan"])
        self.denied(req)
        with self.store.tx() as db:
            Store.update(db, model="synthetic")
            legacy = workbench.get_task(self.store, db, plan["id"])
            legacy.pop("modelBinding")
            tasks.save(db, legacy)
        self.assertFalse(self.read(plan)["canExecutePlan"])
        self.denied(dict(req, planRevision=self.read(plan)["planRevision"]))
        self.assertFalse(self.worker.next_task())

    def test_deleted_execution_is_not_replaced(self):
        t = self.finish(self.start())
        req = self.confirmation(t)
        child = self.finish(self.native(**req))
        self.organize(child, "delete")
        self.restart()
        self.assertIsNone(self.read(t)["executionTask"])
        self.assertFalse(self.read(t)["canExecutePlan"])
        self.denied(req)
        self.denied(dict(req, operationID=uid(), planRevision=self.read(t)["planRevision"]))
        self.assertFalse(self.worker.next_task())

    def test_deleted_plan_does_not_publish_execution(self):
        t = self.finish(self.start())
        req = self.confirmation(t)
        child = self.finish(self.native(**req))
        self.organize(t, "delete")
        self.restart()
        self.denied(req)
        self.assertIsNone(self.read(child)["sourcePlan"])
        self.assertEqual(self.read(child)["status"], "completed")
        self.assertEqual(workbench.api(self.store, "GET", "/api/state", {})["tasks"], [])
        self.assertFalse(self.worker.next_task())

    def test_interrupted_after_dispatch_is_not_restarted(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        child = self.native(**req)
        with self.store.tx() as db:
            current = workbench.get_task(self.store, db, child["id"])
            current["phase"] = "running"
            tasks.save(db, current)
        self.restart()
        self.assertEqual(self.native(**req)["status"], "interrupted")
        self.assertEqual(self.read(plan)["executionTask"], child["id"])
        self.assertFalse(self.worker.next_task())

    def test_temporary_web_and_authorized_device_cannot_execute(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        with self.assertRaises(Reject):
            temporary.respond(self.store, None, dict(req, action="temporary"), self.stop, uid())
        with self.assertRaises(Reject):
            workbench.api(self.store, "POST", "/api/tasks", req)
        peer = "b" * 64
        with self.store.tx() as db:
            db.execute("INSERT INTO peers(id,address) VALUES(?,?)", (peer, b"{}"))
            grant = self.store.grant(db, peer, self.project, "Peer", self.root, True, False)
        remote = tasks.Tasks(self.store)
        scope = dict(version=2, projectID=self.project, grantID=grant)
        with self.assertRaises(Reject):
            remote.handle(peer, dict(req, operation="executePlan", **scope))
        self.assertFalse(self.worker.next_task())
        child = self.native(**req)
        state = workbench.api(self.store, "GET", "/api/state", {})
        self.assertNotIn("planExecution", state)
        self.assertEqual(state["tasks"], [])
        for t in (plan, child):
            path = "/api/tasks/" + t["id"]
            with self.assertRaises(Reject):
                workbench.api(self.store, "GET", path, {})
            with self.assertRaises(Reject):
                workbench.api(self.store, "POST", path + "/stop", dict(operationID=uid()))
            with self.assertRaises(Reject):
                remote.handle(peer, dict(scope, operation="progress", conversationID=t["id"]))
        result = self.native(action="ui", method="POST", path=path + "/stop", body=dict(operationID=uid()))
        self.assertNotIn("failure", result)
        self.worker.next_task()
        self.assertEqual(self.read(child)["status"], "cancelled")
        self.assertEqual(self.native(**req)["id"], child["id"])

    def test_transaction_rollback(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        with self.store.tx() as db:
            db.execute("CREATE TRIGGER fail_receipt BEFORE INSERT ON local_ops "
                       "BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")
        self.denied(req)
        self.assertEqual(self.read(plan)["planRevision"], req["planRevision"])
        self.assertTrue(self.read(plan)["canExecutePlan"])
        self.assertFalse(self.worker.next_task())
        with self.store.tx() as db:
            db.execute("DROP TRIGGER fail_receipt")
        self.assertEqual(self.finish(self.native(**req))["sourcePlan"], plan["id"])

    def test_revocation_before_confirm_no_ordinary_fallback(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        self.revoke()
        self.denied(req)
        self.denied(dict(req, projectID=None))
        self.denied(dict(req, projectID=None, ordinary=True))
        self.assertFalse(self.worker.next_task())

    def test_queue_and_both_thread_roots(self):
        plan = self.finish(self.start())
        initial = self.native(**self.confirmation(plan))
        queued = self.native(action="compose", mode="enqueue", task=initial["id"], run=initial["run"],
                             projectID=self.grant, text="next", operationID=uid())
        next_id = queued["backlog"][0]["id"]
        head = self.finish(initial)
        self.assertEqual(head["nextTask"], next_id)
        tail = self.finish(dict(id=next_id))
        self.assertEqual(tail["sourcePlan"], plan["id"])
        self.assertEqual(self.read(plan)["executionTask"], initial["id"])
        self.assertEqual(workbench.api(self.store, "GET", "/api/state", {})["tasks"], [])

    def test_stale_content_incomplete_and_wrong_mode(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        with self.store.tx() as db:
            current = workbench.get_task(self.store, db, plan["id"])
            current["plan"] = "Replacement"
            tasks.save(db, current)
        self.denied(req)
        for phase in ("running", "interrupted", "failed", "cancelled"):
            with self.store.tx() as db:
                current["phase"] = phase
                tasks.save(db, current)
            seen = self.read(plan)
            self.assertFalse(seen["canExecutePlan"])
            self.denied(dict(req, planRevision=seen["planRevision"]))
        for mode in ("agent", "chat"):
            t = self.start(taskMode=mode)
            self.denied(dict(req, task=t["id"], run=t["run"]))
            with self.store.tx() as db:
                tasks.finish(db, workbench.get_task(self.store, db, t["id"]), "cancelled")
        self.assertFalse(self.worker.next_task())

    def test_broken_reverse_link_cannot_be_followed_or_reused(self):
        plan = self.finish(self.start())
        req = self.confirmation(plan)
        child = self.finish(self.native(**req))
        with self.store.tx() as db:
            t = workbench.get_task(self.store, db, child["id"])
            t["sourcePlan"] = uid()
            tasks.save(db, t)
        self.assertIsNone(self.read(plan)["executionTask"])
        self.assertIsNone(self.read(child)["sourcePlan"])
        self.assertFalse(self.read(plan)["canExecutePlan"])
        self.denied(req)
        self.assertFalse(self.worker.next_task())


if __name__ == "__main__":
    unittest.main()
