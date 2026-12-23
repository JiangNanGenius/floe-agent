#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HERE / "Device"))
from files import apply_edit, create_file, prepare_edit, read_file
from network import Network, envelope, payload
from store import Reject, Store, decode, encode, uid
from tasks import finish, load, save

A, B = "a" * 64, "b" * 64


def vectors(key):
    return json.loads((HERE.parent / "docs/vectors/device-network-v2" / (key + ".json")).read_bytes())["cases"]


class DeviceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name).resolve()
        self.work = root / "work"
        self.work.mkdir(mode=0o700)
        self.s = Store(root / "state", True)
        self.ts = 0
        self.net = Network(self.s, clock=lambda: self.ts)
        with self.s.tx() as db:
            self.s.update(db, center=True, forwarder=True, executor=True, model="demo", baseUrl="http://127.0.0.1")
            for p in (A, B):
                db.execute("INSERT INTO peers VALUES(?,?,0,1,1,?)", (p, b"{}", uid()))
            grant = vectors("tasks")[0]["response"]["projects"][0]
            self.project, self.grant = grant["projectID"], grant["grantID"]
            self.s.grant(db, A, self.project, grant["name"], self.work, False, False)
            db.execute("UPDATE grants SET grantID=?", (self.grant,))
        self.neg = set()

    def frame(self, peer, obj):
        return decode(self.net.reply(peer, encode(obj), self.neg))

    def check_case(self, case, peer):
        frame = case["wireRequest"]
        self.assertEqual(decode(payload(frame["remotePayload"])), case["request"])
        reply = self.frame(peer, frame)
        if "failure" in case:
            self.assertEqual(reply, case["wireResponse"])
            return
        self.assertNotIn("failure", reply)
        got = decode(payload(reply["remotePayload"]))
        expected = decode(payload(case["wireResponse"]["remotePayload"]))
        self.assertEqual(expected, case["response"])
        if case["name"] == "snapshot":
            self.assertEqual(got["detail"]["run"]["phase"], "launched")
            self.assertEqual(got["detail"]["conversationID"], expected["detail"]["conversationID"])
            got.pop("detail")
            expected.pop("detail")
        self.assertEqual(got, expected, case["name"])

    def test_tasks(self):
        cases = vectors("tasks")
        self.assertEqual(self.frame(A, cases[0]["wireRequest"])["failure"], "unsupportedVersion")
        self.assertFalse(self.frame(A, dict(version=1, operation="offers"))["remoteControl"])
        self.assertEqual(
            self.frame(A, envelope(dict(version=1, operation="listTasks"), "remoteControl"))["failure"],
            "notShared",
        )
        receipt = cases[1]["response"]["receipt"]

        def fixed(value=None, ids=iter([receipt["conversationID"], receipt["runID"]])):
            return uid(value) if value is not None else next(ids)

        for c in cases:
            if c["name"] == "output":
                with self.s.tx() as db:
                    t = load(db, receipt["conversationID"], A)
                    self.assertEqual(t["phase"], "cancelling")
                    t["output"] = "完成"
                    finish(db, t, "completed")
            if c["name"] == "revoked":
                with self.s.tx() as db:
                    self.s.revoke(db, A, self.project)
            with patch("tasks.uid", fixed):
                self.check_case(c, A)
        self.assertEqual(len(cases), 12)

    def test_network(self):
        with self.s.tx() as db:
            self.s.update(db, executor=False)
        cases = vectors("network")
        self.frame(A, dict(version=1, operation="offers"))
        self.frame(B, dict(version=1, operation="offers"))
        for c in cases:
            if c["name"] == "denied":
                with self.s.tx() as db:
                    db.execute("UPDATE peers SET forward=0 WHERE id=?", (A,))
            self.check_case(c, B if c["name"] in ("members", "receive") else A)
        self.assertEqual(len(cases), 6)

    def test_expiry(self):
        req = [c["request"] for c in vectors("network")]
        self.net.handle(A, req[1])
        self.net.handle(A, req[3])
        self.ts = 4
        self.assertFalse(self.net.handle(B, req[4])["packets"])
        self.ts = 60
        self.assertFalse(self.net.handle(B, req[2])["members"])
        with self.assertRaises(Reject):
            self.net.handle(A, dict(req[1], endpointID=B))

    def test_scope(self):
        with self.s.tx() as db:
            g = self.s.grant(db, A, self.project, "New", self.work, True, False)
            grant = self.s.access(db, A, self.project, g)
            with self.assertRaises(Reject):
                self.s.access(db, A, self.project, self.grant)
            with self.assertRaises(Reject):
                self.s.access(db, B, self.project, g)
        create_file(grant, "a", b"demo")
        self.assertEqual(read_file(grant, "a"), b"demo")
        with self.assertRaises(FileExistsError):
            create_file(grant, "a", b"overwrite")
        (self.work / "link").symlink_to("a")
        os.link(self.work / "a", self.work / "hard")
        for name in (".env", "key.pem", "link", "hard", "../state/devices.sqlite3", "/etc/passwd", "a//b"):
            with self.assertRaises((OSError, Reject)):
                read_file(grant, name)
        self.work.rename(self.work.with_name("old"))
        self.work.mkdir()
        with self.s.tx() as db, self.assertRaises(Reject):
            self.s.access(db, A, self.project, g)

    def editable(self):
        with self.s.tx() as db:
            g = self.s.grant(db, A, self.project, "Draft", self.work, True, False)
            return self.s.access(db, A, self.project, g)

    def test_edit_conflicts_and_recovery(self):
        grant = self.editable()
        path = self.work / "draft.txt"
        path.write_text("草稿")
        path.chmod(0o640)
        call, run = uid(), uid()
        version = prepare_edit(grant, path.name, "修改")

        def write():
            return apply_edit(grant, path.name, "修改", version, self.s.root, call, run)

        path.write_text("outside change")
        with self.assertRaisesRegex(Reject, "conflict"):
            write()
        self.assertEqual(path.read_text(), "outside change")
        path.write_text("草稿")
        version = prepare_edit(grant, path.name, "修改")
        write()
        self.assertEqual(read_file(grant, path.name), "修改".encode())
        self.assertEqual(path.stat().st_mode & 0o777, 0o640)
        record = self.s.root / (call + ".revision.json")
        self.assertEqual(record.stat().st_mode & 0o777, 0o600)
        self.assertEqual(decode(record.read_bytes())["previousText"], "草稿")
        path.write_text("草稿")
        version = prepare_edit(grant, path.name, "修改")
        with self.assertRaises(FileExistsError):
            write()
        self.assertEqual(path.read_text(), "草稿")

    def test_recovery_history_and_stale_reviews(self):
        from types import SimpleNamespace

        from continuation import resume
        from store import digest

        grant = self.editable()
        call = uid()
        t = dict(
            id=uid(),
            run=uid(),
            phase="interrupted",
            peer=A,
            project=self.project,
            grant=grant["grantID"],
            prompt="old task",
            output="partial",
            activities=[],
            queue=[],
            version=0,
            inFlight=dict(tool="files.create", approval=uid(), path="unknown.txt"),
        )
        path = self.work / "draft.txt"
        path.write_text("before")
        after, _ = apply_edit(
            grant, path.name, "after", prepare_edit(grant, path.name, "after"), self.s.root, call, t["run"]
        )
        t["edits"] = [dict(approval=call, path=path.name, before=digest(b"before"), after=after)]
        with self.s.tx() as db:
            save(db, t)

            def review():
                return resume(self.s, db, t, grant, SimpleNamespace(id=None, confirm=None), None)

            preview = review()
            report = preview["review"]
            self.assertEqual(report["unknownEffects"], [t["inFlight"], dict(reason="legacyIncompleteHistory")])
            change = report["changes"][0]
            self.assertEqual(change["version"], "noRecordedIdentity")
            self.assertEqual(change["backup"], "verified")
            self.assertFalse(change["matches"])
            args = SimpleNamespace(id=uid(), confirm=preview["reviewDigest"])
            with patch("continuation.now", return_value=10**10), self.assertRaisesRegex(Reject, "conflict"):
                resume(self.s, db, t, grant, args, "check")
            args.confirm = review()["reviewDigest"]
            backup = self.s.root / (call + ".revision.json")
            backup.write_bytes(b"{}")
            with self.assertRaisesRegex(Reject, "conflict"):
                resume(self.s, db, t, grant, args, "check")
            self.assertEqual(review()["review"]["changes"][0]["backup"], "unverified")
            self.assertEqual(path.read_text(), "after")
            self.assertEqual(backup.read_bytes(), b"{}")
            self.assertEqual(db.execute("SELECT count(*) FROM tasks").fetchone()[0], 1)

    def test_private_stop_and_dispatch_recheck(self):
        from threading import Event
        from types import SimpleNamespace

        from agent import Worker
        from continuation import cancel_private, resume

        worker = Worker(self.s, None, Event())
        grant = self.editable()
        path = self.work / "new.txt"

        def enqueue(db):
            t = dict(
                id=uid(),
                run=uid(),
                phase="interrupted",
                peer=A,
                project=self.project,
                grant=grant["grantID"],
                prompt="goal",
                created=[dict(path=path.name, after="unknown", approval=uid())],
                output="",
                activities=[],
                queue=[],
                version=0,
            )
            save(db, t)
            args = SimpleNamespace(id=None, confirm=None)
            args.confirm = resume(self.s, db, t, grant, args, None)["reviewDigest"]
            args.id = uid()
            rec = resume(self.s, db, t, grant, args, "check")["receipt"]
            with self.assertRaisesRegex(Reject, "notShared"):
                load(db, rec["conversationID"], "local")
            return load(db, rec["conversationID"], "local", local=True)

        with self.s.tx() as db:
            first = enqueue(db)
            op = uid()
            self.assertEqual(cancel_private(db, first, op)["receipt"]["state"], "pending")
            worker.cancel_queued(db)
            self.assertEqual(
                cancel_private(db, first, op)["receipt"]["response"]["stop"]["terminal"]["outcome"], "cancelled"
            )
            self.assertFalse(db.execute("SELECT 1 FROM receipts WHERE id=?", (op,)).fetchone())
        for change in ("file", "provider", "revocation"):
            with self.s.tx() as db:
                task = enqueue(db)
                if change == "file":
                    path.write_text("local")
                elif change == "provider":
                    self.s.update(db, model="different")
                else:
                    self.s.revoke(db, A, self.project)
            with patch.object(worker, "run") as execute:
                self.assertTrue(worker.next_task())
                execute.assert_not_called()
            with self.s.tx() as db:
                blocked = load(db, task["id"], "local", local=True)
                self.assertEqual(blocked["phase"], "blocked")
                self.assertEqual(blocked["reason"], "reviewOrPermissionChanged")

    def test_whole_file_review_without_previous_text(self):
        from agent import edit_review
        from store import digest

        grant = self.editable()
        path = self.work / "draft"
        path.write_bytes(b"")
        args = dict(path=path.name, content="草稿")
        empty = edit_review(prepare_edit(grant, **args), args)
        self.assertIn("原文为空", empty["reason"])
        self.assertIn("6 bytes after", empty["reason"])
        path.write_text("only in the original")
        version = prepare_edit(grant, **args)
        card = edit_review(version, args)
        self.assertEqual(card.pop("previousText"), path.read_text())
        self.assertIn("Replace entire file", card["actionTitle"])
        self.assertIn("执行电脑", card["reason"])
        self.assertIn("Deny if the preview is incomplete", card["reason"])
        self.assertLessEqual(len(card["reason"].encode()), 2048)
        values = decode(payload(card["argumentsJSON"]))
        self.assertEqual(values["originalSHA256"], digest(path.read_bytes()))
        self.assertEqual(values["replacementSHA256"], digest(args["content"].encode()))
        self.assertNotIn(path.read_text(), str(values) + str(card))
        for bad in ("", "  \n", "\u200b", "文" * 10923):
            with self.assertRaises(Reject):
                prepare_edit(grant, path.name, bad)
            with self.assertRaises(Reject):
                apply_edit(grant, path.name, bad, version, self.s.root, uid(), uid())
        with self.assertRaisesRegex(Reject, "tooLarge"):
            edit_review(version, dict(path=path.name, content="x" * 32768))
        self.assertEqual(path.read_text(), "only in the original")
        self.assertFalse(list(self.s.root.glob("*.revision.json")))

    def test_edit_link_boundary_and_race(self):
        grant = self.editable()
        path = self.work / "draft"
        path.write_bytes(b"data")
        version = prepare_edit(grant, path.name, "new")
        (self.work / "symlink").symlink_to(path)
        (self.work / "binary").write_bytes(b"text\0")
        (self.work / "long").write_bytes(b"_" * 32769)
        for rel in ("../draft", "/draft", "binary", "long", "symlink", ".env"):
            with self.assertRaises((Reject, OSError)):
                prepare_edit(grant, rel, "new")
        os.link(path, self.work / "hard")
        with self.assertRaises(Reject):
            prepare_edit(grant, path.name, "new")
        (self.work / "hard").unlink()
        version = prepare_edit(grant, path.name, "new")
        rename = os.rename

        def replace_during_claim(*args, **kw):
            (self.work / "other").write_text("concurrent")
            os.replace(self.work / "other", path)
            rename(*args, **kw)

        with patch("files.os.rename", replace_during_claim), self.assertRaisesRegex(Reject, "conflict"):
            apply_edit(grant, path.name, "new", version, self.s.root, uid(), uid())
        self.assertEqual(path.read_text(), "concurrent")
        self.assertFalse(list(self.work.glob(".floe-*")))

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL"), "requires functioning bubblewrap")
    def test_shell_boundary(self):
        from agent import shell

        with self.s.tx() as db:
            gid = self.s.grant(db, A, self.project, "Shell", self.work, True, True)
            grant = self.s.access(db, A, self.project, gid)
        (self.work / "input").write_text("OK")
        (self.work / ".env").write_text("private")
        result = shell(
            grant,
            "test ! -e /proc && test ! -e .env && test ! -e /root && test ! -e /opt && "
            'test -z "$FLOE_API_KEY" && cat input && printf x > input',
            lambda: None,
            self.s.root,
        )
        self.assertEqual(result.strip(), "exit=0\nOK")
        self.assertEqual((self.work / "input").read_text(), "OK")

    def test_client_reconnect(self):
        from unittest.mock import Mock

        from link import LinkError
        from routes import Routes

        create = vectors("tasks")[1]["request"]
        expected = vectors("tasks")[1]["response"]
        channel = Mock()
        channel.request.side_effect = [LinkError(-13), dict(receipt=expected["receipt"])]
        with patch("routes.Channel", return_value=channel):
            with self.assertRaisesRegex(Reject, "disconnected"):
                Routes(self.s, None, None).request(A, "deviceTask", create)
            routes = Routes(self.s, None, None)
            self.assertEqual(routes.request(A, "deviceTask", create), expected)
            self.assertEqual(
                [c.args[1]["operation"] for c in channel.request.call_args_list], ["create", "receipt"]
            )
            with self.assertRaisesRegex(Reject, "conflict"):
                routes.request(A, "deviceTask", dict(create, text="changed"))
            channel.request.side_effect = [Reject("notShared")]
            with self.assertRaisesRegex(Reject, "notShared"):
                routes.request(A, "deviceTask", dict(create, operationID=uid()))
            self.assertEqual(channel.request.call_count, 3)

    def test_inconsistent_file(self):
        from unittest.mock import Mock

        from client import fetch

        path = self.work / "result"
        call = Mock(
            side_effect=[
                dict(offset=0, size=2, digest="0" * 64, bytes="YQ==", hasMore=True),
                dict(offset=1, size=2, digest="1" * 64, bytes="Yg==", hasMore=False),
            ]
        )
        with self.assertRaisesRegex(Reject, "conflict"):
            fetch(call, {}, path)
        self.assertFalse(list(self.work.iterdir()))
        call = Mock(return_value=dict(offset=0, size=1, digest="0" * 64, bytes="YQ==", hasMore=False))
        with self.assertRaisesRegex(Reject, "conflict"):
            fetch(call, {}, path)
        self.assertFalse(list(self.work.iterdir()))

    def test_expired_edit_approval(self):
        create = vectors("tasks")[1]["request"]
        receipt = self.net.tasks.handle(A, create)["receipt"]
        call = uid()
        with self.s.tx() as db:
            t = load(db, receipt["conversationID"], A)
            t.update(
                phase="waiting", card=dict(pendingApproval=dict(callID=call, toolName="files.edit")), expires=0
            )
            save(db, t)
        op = uid()
        req = dict(
            version=2,
            operation="control",
            operationID=op,
            projectID=self.project,
            grantID=self.grant,
            command=dict(
                version=1,
                operation="resolveApproval",
                operationID=op,
                callID=call,
                decision=dict(allow=True),
                conversationID=t["id"],
                runID=t["run"],
            ),
        )
        with self.assertRaisesRegex(Reject, "conflict"):
            self.net.tasks.handle(A, req)
        self.assertEqual(self.net.tasks.handle(A, req)["receipt"]["state"], "rejected")
        with self.s.tx() as db:
            self.assertNotIn("decision", load(db, t["id"], A))

    def test_stale_question_and_stop(self):
        import threading

        from agent import Worker

        create = vectors("tasks")[1]["request"]
        r = self.net.tasks.handle(A, create)["receipt"]
        with self.s.tx() as db:
            t = load(db, r["conversationID"], A)
            t.update(
                phase="waiting",
                card=dict(
                    pendingQuestion=dict(requestID="request", questions=[dict(questionID="question", revision=2)])
                ),
            )
            save(db, t)
        ref = dict(conversationID=r["conversationID"], runID=r["runID"])
        cmd = dict(
            version=1,
            operation="answerQuestion",
            operationID=uid(),
            target=dict(**ref, requestID="request", questionID="question", expectedRevision=1),
            answer=dict(selectedOptionIDs=[], freeText="hello"),
        )

        def apply(c):
            return self.net.tasks.handle(
                A,
                dict(
                    version=2,
                    operation="control",
                    projectID=self.project,
                    grantID=self.grant,
                    command=c,
                    operationID=c["operationID"],
                ),
            )["receipt"]

        with self.assertRaisesRegex(Reject, "conflict"):
            apply(cmd)
        cmd.update(operationID=uid(), target=dict(cmd["target"], expectedRevision=2))
        self.assertEqual(apply(cmd)["state"], "accepted")
        with self.assertRaisesRegex(Reject, "conflict"):
            apply(dict(cmd, operationID=uid()))
        stop = dict(version=1, operation="stop", operationID=uid(), **ref)
        self.assertEqual(apply(stop)["state"], "pending")
        self.assertTrue(Worker(self.s, None, threading.Event()).next_task())
        self.assertEqual(apply(stop)["response"]["stop"]["terminal"]["outcome"], "cancelled")

    def test_recovery(self):
        import threading

        from agent import Worker

        create = vectors("tasks")[1]["request"]
        receipt = self.net.tasks.handle(A, create)["receipt"]
        cid = receipt["conversationID"]
        with self.s.tx() as db:
            t = load(db, cid, A)
            t["phase"] = "running"
            save(db, t)
        worker = Worker(Store(self.s.root), None, threading.Event())
        worker.recover()
        self.assertFalse(worker.next_task())
        self.assertEqual(self.net.tasks.handle(A, create)["receipt"], receipt)
        with self.s.tx() as db:
            self.assertEqual(load(db, cid, A)["phase"], "interrupted")
            db.execute(
                "UPDATE receipts SET body=? WHERE peer=?",
                (encode(dict(operationID=receipt["operationID"], state="pending")), A),
            )
        self.assertEqual(self.net.tasks.handle(A, create)["receipt"]["state"], "pending")
        self.assertFalse(worker.next_task())

    @unittest.skipUnless(os.environ.get("FLOE_TEST_ENGINE"), "set FLOE_TEST_ENGINE for shared Swift engine")
    def test_engine(self):
        import threading
        import time
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        from agent import Worker

        calls = []
        tools = [
            ("user.question", {"question": "Filename?"}),
            ("files.create", {"path": "answer.txt", "content": "hello"}),
            ("files.edit", {"path": "answer.txt", "content": "revised"}),
            ("files.read", {"path": "answer.txt"}),
        ]

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                req = self.rfile.read(int(self.headers["Content-Length"]))
                i = len(calls)
                calls.append(json.loads(req))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def chunk(delta, reason=None):
                    body = dict(
                        id="demo",
                        object="chat.completion.chunk",
                        created=1,
                        model="demo",
                        choices=[dict(index=0, delta=delta, finish_reason=reason)],
                    )
                    self.wfile.write(b"data: " + encode(body) + b"\n\n")

                chunk(dict(role="assistant", content=""))
                if i < len(tools):
                    name, args = tools[i]
                    chunk(
                        dict(
                            tool_calls=[
                                dict(
                                    index=0,
                                    id="call_" + str(i),
                                    type="function",
                                    function=dict(name=name, arguments=json.dumps(args)),
                                )
                            ]
                        )
                    )
                    chunk({}, "tool_calls")
                else:
                    chunk(dict(content="Done"))
                    chunk({}, "stop")
                self.wfile.write(b"data: [DONE]\n\n")

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stop = threading.Event()
            with self.s.tx() as db:
                self.s.update(db, baseUrl="http://127.0.0.1:" + str(server.server_port))
                g = self.s.grant(db, A, self.project, "Demo", self.work, True, False)

            def task(op, **kw):
                return self.net.tasks.handle(
                    A, dict(operation=op, version=2, projectID=self.project, grantID=g, **kw)
                )

            receipt = task("create", operationID=uid(), text="Make a report")["receipt"]
            ref = {key: receipt[key] for key in ("conversationID", "runID")}
            worker = Worker(self.s, os.environ["FLOE_TEST_ENGINE"], stop, uid())
            thread = threading.Thread(target=worker.next_task)
            thread.start()
            try:
                until = time.monotonic() + 15
                while thread.is_alive() and time.monotonic() < until:
                    d = task("progress", conversationID=ref["conversationID"])["detail"]
                    cmd = dict(version=1, operationID=uid())
                    if "pendingQuestion" in d:
                        q = d["pendingQuestion"]
                        target = dict(
                            **ref,
                            requestID=q["requestID"],
                            questionID=q["questions"][0]["questionID"],
                            expectedRevision=1,
                        )
                        cmd.update(
                            operation="answerQuestion",
                            target=target,
                            answer=dict(selectedOptionIDs=[], freeText="answer.txt"),
                        )
                    elif "pendingApproval" in d:
                        card = d["pendingApproval"]
                        if card["toolName"] == "files.edit":
                            self.assertEqual(card["path"], "answer.txt")
                            self.assertEqual(card["previousText"], "hello")
                            self.assertEqual(card["text"], "revised")
                            self.assertIn("替换整份文件", card["reason"])
                            self.assertEqual((self.work / "answer.txt").read_text(), "hello")
                        else:
                            self.assertFalse((self.work / "answer.txt").exists())
                        cmd.update(
                            **ref,
                            operation="resolveApproval",
                            callID=d["pendingApproval"]["callID"],
                            decision={"allow": True},
                        )
                    else:
                        time.sleep(0.03)
                        continue
                    r = task("control", operationID=cmd["operationID"], command=cmd)
                    self.assertEqual(task("control", operationID=cmd["operationID"], command=cmd), r)
            finally:
                stop.set()
                thread.join(5)
                server.shutdown()
            d = task("progress", conversationID=ref["conversationID"])["detail"]
            self.assertEqual(d["lastTerminal"]["outcome"], "completed", len(calls))
            self.assertEqual(len(calls), 5)
            self.assertIn("revised", json.dumps(calls[-1]))
            self.assertEqual(payload(task("result", offset=0, **ref)["bytes"]), b"Done")
            self.assertEqual(payload(task("result", offset=0, path="answer.txt", **ref)["bytes"]), b"revised")


if __name__ == "__main__":
    unittest.main()
