#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
import json
import os
import re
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


# ProviderAdapter.cacheContext attaches the dispatch clock to the final
# user/tool message. Keep the preceding bytes exact, including a final newline.
LIVE = "\n\n[Floe runtime context; current app state, separate from the preceding user text or tool output]\n"
CLOCK = re.compile(
    r"Runtime clock at dispatch: \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ; timeZone=[^;\r\n]{1,128}; "
    r"utcOffsetSeconds=-?\d{1,6}; locale=[^\r\n]{0,128}\. "
    r"Use this clock instead of older timestamps when answering about now\.")


def fixture_content(messages, role, expected=None):
    """Validate only the last dispatch envelope. Never edit the recorded request."""
    if not messages or role not in ("user", "tool") or messages[-1].get("role") != role:
        raise ValueError("unexpected final role")
    raw = messages[-1].get("content")
    if not isinstance(raw, str):
        raise ValueError("expected text at dispatch")
    content, marker, live = raw.rpartition(LIVE)
    clocks = live.split("\n\n")
    if not marker or len(clocks) != 2 or not all(CLOCK.fullmatch(line) for line in clocks):
        raise ValueError("unexpected runtime context")
    if expected is not None and content.encode() != expected:
        raise ValueError("unexpected fixture payload")
    return content


class ResultWireTests(unittest.TestCase):
    def test_result_cli_publication_boundary(self):
        """Pure in-memory source check. The isolated filesystem cases cover actual hard links."""
        import base64
        import hashlib
        import io
        from types import SimpleNamespace
        from unittest.mock import Mock

        import client
        import device

        data = b"one\x00result\r\n"
        receipt = dict(size=len(data), digest=hashlib.sha256(data).hexdigest())
        packet = dict(receipt, offset=0, hasMore=False, bytes=base64.b64encode(data).decode())
        info = SimpleNamespace(st_dev=2, st_ino=3, st_size=len(data))
        for stage in ("exists", "cleanup", "read", "stat", "success"):
            with self.subTest(stage=stage):
                output, temp, filesystem = Mock(), Mock(), Mock()
                filesystem.path.lexists.return_value = False
                filesystem.path.samestat = os.path.samestat
                temp.lstat.return_value = output.lstat.return_value = filesystem.fstat.return_value = info
                stream = io.BytesIO()
                stream.name, stream.fileno = "synthetic", lambda: 42
                if stage == "exists":
                    filesystem.link.side_effect = FileExistsError("synthetic")
                elif stage == "cleanup":
                    temp.unlink.side_effect = OSError("synthetic")
                elif stage == "read":
                    stream.read = Mock(side_effect=OSError("synthetic"))
                elif stage == "stat":
                    output.lstat.side_effect = OSError("synthetic")
                request = Mock(return_value=packet)
                stdout, stderr = io.StringIO(), io.StringIO()
                with patch.object(client, "os", filesystem), patch.object(client, "Path", return_value=temp), \
                        patch.object(client.tempfile, "NamedTemporaryFile", return_value=stream), \
                        patch.object(device, "main", lambda: client.fetch(request, {}, output)), \
                        patch.object(sys, "stdout", stdout), patch.object(sys, "stderr", stderr):
                    if stage == "success":
                        device.entrypoint()
                        self.assertEqual(json.loads(stdout.getvalue()), receipt)
                        self.assertEqual(stderr.getvalue(), "")
                    else:
                        with self.assertRaises(SystemExit) as stopped:
                            device.entrypoint()
                        self.assertEqual(stopped.exception.code, 2)
                        self.assertEqual(stdout.getvalue(), "")
                        error = json.loads(stderr.getvalue())
                        if stage != "exists":
                            message = error.pop("message")
                            self.assertIn("Check the destination file first", message)
                            self.assertIn("请先检查目标文件", message)
                            self.assertNotIn("synthetic", message)
                        self.assertEqual(error, {"failure": "unavailable"})
                request.assert_called_once_with("result", offset=0)
                filesystem.link.assert_called_once_with(temp, output, follow_symlinks=False)
                output.unlink.assert_not_called()
                temp.unlink.assert_called_once_with()

    def test_dispatch_envelope(self):
        clock = ("Runtime clock at dispatch: 2026-01-01T00:00:00Z; timeZone=UTC; "
                 "utcOffsetSeconds=0; locale=en_US. "
                 "Use this clock instead of older timestamps when answering about now.")
        suffix = LIVE + clock + "\n\n" + clock.replace("00:00:00Z", "00:00:01Z")
        for role, other in (("user", "tool"), ("tool", "user")):
            for payload in ("Check one result", " \t中🙂 \r\n\n", "before" + LIVE + "literal\n"):
                with self.subTest(role=role, size=len(payload)):
                    raw = payload + suffix
                    messages = [{"role": role, "content": raw}, {"role": role, "content": raw}]
                    self.assertEqual(fixture_content(messages, role), payload)
                    self.assertEqual(messages[-1]["content"], raw)
                    with self.assertRaises(ValueError):
                        fixture_content(messages, other)
                    for bad in (raw + "x", raw + "\n", "changed" + suffix, raw + suffix,
                                raw.replace("dispatch:", "send:", 1), payload,
                                payload + LIVE + clock, payload + "\n" + suffix,
                                payload + suffix.replace("runtime context", "runtime status")):
                        messages[-1]["content"] = bad
                        with self.assertRaises(ValueError):
                            fixture_content(messages, role, payload.encode())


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

    @staticmethod
    def tool_vector():
        from hashlib import sha256

        raw = Path(os.environ["FLOE_TOOL_RESULT_VECTORS"]).read_bytes()
        if sha256(raw).hexdigest() != "56de0cd7d0a1b67ee655a1117593dd16c8cc69293cc8d257111f1e651869ffc0":
            raise ValueError("unexpected shared tool-result vector")
        spec = json.loads(raw)
        data = "".join(part * count for part, count in spec["text"]).encode(spec["encoding"])
        return spec, data

    @unittest.skipUnless(os.environ.get("FLOE_TOOL_RESULT_VECTORS"), "requires shared vector")
    def test_workbench_result_transport(self):
        """Actual Worker and database, synthetic Swift peer. This does not implement paging."""
        import agent
        import runpy
        from hashlib import sha256

        fixture = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
        base = fixture["Modes"]
        case = base()
        self.addCleanup(case.doCleanups)
        case.setUp()
        _, data = self.tool_vector()
        engine = fixture["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r'''
from hashlib import sha256
assert "tools.readResult" not in names
result = call(1, "files.read", path="read.txt")
assert result["id"] == rid and result["v"] == 1 and not result["error"]
assert sha256(result["text"].encode()).hexdigest() == prompt
if mode == "plan":
    assert not call(2, "plan.submit", plan="Review only.")["error"]
event("delta", text=mode+" reply")
event("done")
'''
        case.engine.write_text("#!/usr/bin/env python3\n" + engine)
        (case.root / "read.txt").write_bytes(data)
        for mode in ("chat", "plan", "agent"):
            with self.subTest(mode=mode), patch.object(agent, "read_tool_file", wraps=agent.read_tool_file) as read:
                task = case.start(mode, sha256(data).hexdigest())
                received = case.run_one(task, mode)
                self.assertEqual(read.call_count, 1)
                self.assertNotIn("中段唯一", str(received))

    def test_edit_after_same_bytes_replacement(self):
        import agent
        import runpy

        fixture = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
        case = fixture["Modes"]()
        self.addCleanup(case.doCleanups)
        case.setUp()
        engine = fixture["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r'''
assert call(1, "files.read", path="read.txt")["text"] == "local text"
reply = call(2, "files.edit", path="read.txt", content="not authorized")
assert reply["error"] and reply["text"] == "conflict"
event("delta", text=mode+" reply")
event("done")
'''
        case.engine.write_text("#!/usr/bin/env python3\n" + engine)
        path = case.root / "read.txt"

        def replace(grant, name, content):
            other = case.root / "another"
            other.write_bytes(path.read_bytes())
            other.replace(path)
            return prepare_edit(grant, name, content)

        with patch.object(agent, "prepare_edit", side_effect=replace) as change, \
                patch.object(agent, "edit_review", side_effect=Reject("unexpected review")) as approval:
            case.run_one(case.start(), "agent")
            self.assertEqual(change.call_count, 1)
            approval.assert_not_called()
        self.assertEqual(path.read_text(), "local text")

    def test_file_result_identity(self):
        from files import check_tool_version, read_tool_file

        grant = self.editable()
        path = self.work / "result"
        data = b"\xef\xbb\xbf" + b"x" * 65536 + "尾".encode()
        path.write_bytes(data)
        content, stamp = read_tool_file(grant, path.name, len(data))
        self.assertEqual(content, data)
        with self.assertRaisesRegex(Reject, "tooLarge"):
            read_tool_file(grant, path.name, len(data) - 1)
        replacement = self.work / "replacement"
        replacement.write_bytes(data)
        replacement.replace(path)
        with self.assertRaisesRegex(Reject, "conflict"):
            check_tool_version(grant, path.name, stamp)
        os.link(path, replacement)
        with self.assertRaisesRegex(Reject, "notShared"):
            read_tool_file(grant, path.name, len(data))

    def test_no_partial_result_on_loss(self):
        import agent

        for content in [b"end\xef", b"a\0b", b"password: synthetic", b"x" * 65535 + b"session-value"]:
            with self.assertRaisesRegex(Reject, "No source bytes retained"):
                agent.safe_tool_text(content, "session-value")
        # Revocation after writing the body but before committing the line.
        read, write = os.pipe()
        with os.fdopen(read, "rb") as source, os.fdopen(write, "wb") as sink:
            def validate():
                import select
                if select.select([source], [], [], 0)[0]:
                    raise Reject("cancelled")

            with self.assertRaisesRegex(Reject, "cancelled"):
                agent.send_capture(sink, b'{"op":"result"}', validate)
            self.assertTrue(os.get_blocking(write))
            sink.close()
            self.assertEqual(source.read(), b'{"op":"result"}')

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL") and os.environ.get("FLOE_TOOL_RESULT_VECTORS"),
                         "requires functioning bubblewrap and the common vector")
    def test_shell_result_bytes(self):
        import agent

        _, raw = self.tool_vector()
        with self.s.tx() as db:
            gid = self.s.grant(db, A, self.project, "Shell", self.work, True, True)
            grant = self.s.access(db, A, self.project, gid)
        self.assertTrue(agent.sandbox_binary())
        data = self.work / "result"
        for content in (raw, b"x" * 65537 + b"\r\n", b"x" * 65537, b""):
            data.write_bytes(content)
            with patch.object(agent.subprocess, "Popen", wraps=agent.subprocess.Popen) as spawn:
                result = agent.shell(grant, "cat result", lambda: None, self.s.root)
                self.assertEqual(spawn.call_count, 1)
            self.assertEqual(result.encode(), b"exit=0\n" + content)
        data.write_bytes(raw)
        with patch.object(agent, "TOOL_SOURCE_LIMIT", len(raw) - 1), \
                patch.object(agent.subprocess, "Popen", wraps=agent.subprocess.Popen) as spawn:
            with self.assertRaisesRegex(Reject, "No output bytes retained"):
                agent.shell(grant, "cat result", lambda: None, self.s.root)
            self.assertEqual(spawn.call_count, 1)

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

    def test_result_current_path_across_packets(self):
        """Use the real v2 handler and client. Only the transport is in memory."""
        from hashlib import sha256
        from types import SimpleNamespace
        import client

        grant = self.editable()["grantID"]
        source = self.work / "report.bin"
        source.write_bytes(b"at completion")
        create = dict(vectors("tasks")[1]["request"], grantID=grant)
        receipt = self.net.tasks.handle(A, create)["receipt"]
        with self.s.tx() as db:
            task = load(db, receipt["conversationID"], A, grant)
            finish(db, task, "completed")
        self.frame(A, dict(version=1, operation="offers"))
        dest = self.work.parent / "received"
        dest.mkdir()
        args = SimpleNamespace(action="result", peer=A, project=self.project, grant=grant,
                               task=task["id"], run=task["run"], path=source.name, output=dest / source.name)
        first = b"a" * 393216 + b"\x00one"
        second = b"b" * 393216 + b"\xfftwo"

        def replace(data):
            tmp = self.work / "new"
            tmp.write_bytes(data)
            tmp.replace(source)

        def download(change=None, expected_offsets=(0, 393216)):
            offsets = []

            def exchange(store, *, action, peer, operation, request):
                self.assertIs(store, self.s)
                self.assertEqual((action, peer, operation), ("request", A, "deviceTask"))
                self.assertEqual(request, dict(version=2, operation="result", projectID=self.project,
                                              grantID=grant, conversationID=task["id"], runID=task["run"],
                                              path=source.name, offset=len(offsets) * 393216))
                offsets.append(request["offset"])
                reply = self.frame(peer, envelope(request, operation))
                if "failure" in reply:
                    self.assertNotIn("remotePayload", reply)
                    raise Reject(reply["failure"])
                if change and len(offsets) == 1:
                    change()
                return decode(payload(reply["remotePayload"]))

            with patch.object(client, "query", exchange):
                try:
                    return client.run(self.s, args)
                finally:
                    self.assertEqual(tuple(offsets), expected_offsets)

        # Results describe the current authorised path, not a historical file snapshot.
        source.unlink()
        with self.assertRaisesRegex(Reject, "^notShared$"):
            download(expected_offsets=(0,))
        self.assertEqual(list(dest.iterdir()), [])
        # The file denial alone does not mean that the project was revoked.
        with self.s.tx() as db:
            self.assertTrue(self.s.access(db, A, self.project, grant)["files"])
        replace(first)
        with self.assertRaisesRegex(Reject, "^conflict$"):
            download(lambda: replace(second))
        self.assertEqual(list(dest.iterdir()), [])
        self.assertEqual(download(), dict(size=len(second), digest=sha256(second).hexdigest()))
        self.assertEqual(args.output.read_bytes(), second)
        args.output = dest / "another.bin"

        def revoke():
            with self.s.tx() as db:
                self.s.revoke(db, A, self.project)

        with self.assertRaisesRegex(Reject, "^notShared$"):
            download(revoke)
        self.assertEqual(list(dest.iterdir()), [dest / source.name])
        self.assertEqual((dest / source.name).read_bytes(), second)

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

    @staticmethod
    def model_server(calls, tools):
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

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
                    if callable(args):
                        args = args(calls)
                        if args is None:  # No actual hit. Fail the expected round count without a fallback call.
                            chunk({}, "stop")
                            self.wfile.write(b"data: [DONE]\n\n")
                            return
                    if name == "tools.readResult":
                        names = [tool["function"]["name"] for tool in calls[-1].get("tools", [])]
                        if "tools_readResult" in names:
                            name = "tools_readResult"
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

        return ThreadingHTTPServer(("127.0.0.1", 0), Handler)

    @unittest.skipUnless(os.environ.get("FLOE_TEST_ENGINE"), "set FLOE_TEST_ENGINE for shared Swift engine")
    def test_engine(self):
        import threading
        import time

        from agent import Worker

        calls = []
        tools = [
            ("user.question", {"question": "Filename?"}),
            ("files.create", {"path": "answer.txt", "content": "hello"}),
            ("files.edit", {"path": "answer.txt", "content": "revised"}),
            ("files.read", {"path": "answer.txt"}),
        ]

        with self.model_server(calls, tools) as server:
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

    # Only the private fixture commands below can be approved. No command from
    # the tool response, project path, provider or environment enters this map.
    _diagnostics = {
        "exit1": "printf 'exit=0\\n'; cat result >&2; exit 1",
        "exit124": "printf 'exit=0\\n'; cat result >&2; exit 124",
        "signal": "printf 'signal-body'; exec sleep 8",
        "limit": "cat result; head -c 1048569 result",
        "excess": "cat result; head -c 1048570 result",
        "timeout": "printf 'before-timeout'; exec sleep 45",
        "capture_pipe": "printf 'partial-body'; exec sleep 8",
        "delivery_pipe": "printf 'verified-local'; exit 1",
    }

    def _result_exchange(self, tools, allow_shell=False, *, boundary=None):
        """Only the provider is synthetic. Refuse any unexpected external operation."""
        import agent
        import threading
        import time

        calls = []
        with self.model_server(calls, tools) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stop = threading.Event()
            with self.s.tx() as db:
                self.s.update(db, baseUrl="http://127.0.0.1:" + str(server.server_port))
                gid = self.s.grant(db, A, self.project, "Results", self.work, True, allow_shell)

            def task(op, **kw):
                return self.net.tasks.handle(
                    A, dict(operation=op, version=2, projectID=self.project, grantID=gid, **kw)
                )

            opid = uid()
            receipt = task("create", operationID=opid, text="Check one result")["receipt"]
            if boundary:
                self.assertTrue(allow_shell)
                self.boundary_task = gid, opid, receipt
            ref = {key: receipt[key] for key in ("conversationID", "runID")}
            worker = agent.Worker(self.s, os.environ["FLOE_TEST_ENGINE"], stop, uid())
            thread = threading.Thread(target=worker.next_task)
            approvals = 0
            thread.start()
            try:
                # Only the timeout fixture must outlive the unmodified 30 s shell cutoff.
                until = time.monotonic() + (50 if boundary == "timeout" else 30)
                while thread.is_alive() and time.monotonic() < until:
                    detail = task("progress", conversationID=ref["conversationID"])["detail"]
                    self.assertNotIn("pendingQuestion", detail)
                    card = detail.get("pendingApproval")
                    if card:
                        self.assertTrue(allow_shell and not approvals)
                        self.assertEqual(card["toolName"], "exec.shell")
                        expected = self._diagnostics[boundary] if boundary else "cat result"
                        self.assertEqual(decode(payload(card["argumentsJSON"])), {"command": expected})
                        if boundary:
                            self.boundary_approval = card["callID"]
                        cmd = dict(version=1, operationID=uid(), operation="resolveApproval", **ref,
                                   callID=card["callID"], decision={"allow": True})
                        approvals += 1
                        task("control", operationID=cmd["operationID"], command=cmd)
                    time.sleep(0.03)
            finally:
                stop.set()
                thread.join(5)
                server.shutdown()
            self.assertFalse(thread.is_alive())
            self.assertEqual(approvals, int(allow_shell))
            for index, request in enumerate(calls):
                if index == 0:
                    fixture_content(request["messages"], "user", b"Check one result")
                else:
                    self._tool_response(request)
            if boundary in ("timeout", "delivery_pipe"):
                self.assertEqual(len(calls), 1)
                self.assertFalse(self._advertised_read(calls[0]))
                return calls
            self.assertEqual(len(calls), len(tools) + 1)
            self.assertEqual(payload(task("result", offset=0, **ref)["bytes"]), b"Done")
            self.assertFalse(self._advertised_read(calls[0]))
            return calls

    @staticmethod
    def _advertised_read(req):
        return any(tool["function"]["name"] in ("tools.readResult", "tools_readResult")
                   for tool in req.get("tools", []))

    @staticmethod
    def _tool_response(req):
        return fixture_content(req["messages"], "tool")

    def _check_result_paths(self, command):
        import agent
        import re

        spec, data = self.tool_vector()
        (self.work / "result").write_bytes(data)
        entry = ("exec.shell", {"command": "cat result"}) if command else ("files.read", {"path": "result"})
        expected = (b"exit=0\n" if command else b"") + data
        source = "shell" if command else "read_tool_file"
        read = "tools.readResult"
        with patch.object(agent, source, wraps=getattr(agent, source)) as original:
            calls = self._result_exchange([entry], command)
            self.assertEqual(original.call_count, 1)
        preview = self._tool_response(calls[1])
        self.assertTrue(self._advertised_read(calls[1]))
        self.assertIn(spec["text"][0][0].strip(), preview)
        self.assertIn("ref=tr_", preview)
        self.assertIn("tools.readResult", preview)
        self.assertNotIn(spec["text"][2][0].strip(), preview)
        self.assertLess(len(preview.encode()), 65536)

        for query in (op for op in spec["operations"] if "query" in op):
            token = query["query"].encode()
            selected = {}

            def read_hit(requests):
                # A scripted provider replies to the Swift tool's actual hit, never to a local index.
                hit = re.search(r"ref=(tr_\S+)[^\n]* matchOffset=(\d+)", self._tool_response(requests[-1]))
                if not hit:
                    return None
                selected.update(ref=hit[1], offset=int(hit[2]), length=len(token))
                return selected

            with patch.object(agent, source, wraps=getattr(agent, source)) as original:
                calls = self._result_exchange([entry, (read, query), (read, read_hit)], command)
                self.assertEqual(original.call_count, 1)
            self.assertTrue(selected)
            self.assertEqual(selected["offset"], expected.index(token))
            self.assertIn("status=ok mode=search", self._tool_response(calls[2]))
            self.assertIn("capture=complete", self._tool_response(calls[2]))
            self.assertIn(selected["ref"], self._tool_response(calls[1]))
            header, separator, body = self._tool_response(calls[3]).partition("\n--- output ---\n")
            self.assertTrue(separator)
            self.assertIn("ref=" + selected["ref"], header)
            self.assertIn("capture=complete", header)
            self.assertIn("persistence=memory-only-", header)
            self.assertIn(f"totalBytes={len(expected)}", header)
            end = selected["offset"] + len(token)
            self.assertIn("nextOffset=" + ("none" if end == len(expected) else str(end)), header)
            self.assertEqual(body.encode(), token)

        # A fresh task may have its own capture, never the preceding run's ref.
        (self.work / "result").write_bytes(b"another task")
        calls = self._result_exchange([("files.read", {"path": "result"}), (read, selected)])
        self.assertIn("status=missing", self._tool_response(calls[2]))
        self.assertNotIn(query["query"], self._tool_response(calls[2]))

    @unittest.skipUnless(os.environ.get("FLOE_TEST_ENGINE") and os.environ.get("FLOE_TOOL_RESULT_VECTORS"),
                         "requires the common host and vector")
    def test_engine_file_results(self):
        import agent

        self._check_result_paths(False)
        path = self.work / "result"
        for content, denial in [(b"x" * (agent.TOOL_SOURCE_LIMIT + 1), "No file bytes retained"),
                                (b"x" * 65536 + b"password: synthetic", "No source bytes retained")]:
            path.write_bytes(content)
            with patch.object(agent, "read_tool_file", wraps=agent.read_tool_file) as original:
                calls = self._result_exchange([("files.read", {"path": "result"})])
                self.assertEqual(original.call_count, 1)
            self.assertFalse(self._advertised_read(calls[1]))
            self.assertIn(denial, self._tool_response(calls[1]))
            self.assertNotIn("synthetic", self._tool_response(calls[1]))

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL") and os.environ.get("FLOE_TEST_ENGINE")
                         and os.environ.get("FLOE_TOOL_RESULT_VECTORS"), "requires bubblewrap, host and vector")
    def test_engine_shell_results(self):
        self._check_result_paths(True)

    def _diagnostic_round(self, case, expected, *, tail=None):
        """Use the real Device approval and child. Only the HTTP provider is scripted."""
        import agent
        import errno
        import signal
        from hashlib import sha256

        binary = agent.sandbox_binary()
        self.assertTrue(binary, "requires functional bubblewrap")
        cmd = self._diagnostics[case]
        tools = [("exec.shell", {"command": cmd})]
        if tail is not None:
            self.assertTrue(expected.endswith(tail))
            tools.append(("tools.readResult", {"callID": "call_0", "offset": len(expected) - len(tail),
                                               "length": len(tail)}))
        children, frames, faults = [], [], []
        chunks, send, serialize = agent.output_chunks, agent.send_capture, agent.encode

        def observe(proc, poll, timeout):
            if proc.args[0] != binary:
                yield from chunks(proc, poll, timeout)
                return
            self.assertEqual(proc.args[-3:], ["/bin/sh", "-c", cmd])
            self.assertEqual(timeout, 30)
            self.assertFalse(children)
            children.append(proc)
            with self.s.tx() as db:
                gid, _, receipt = self.boundary_task
                row = load(db, receipt["conversationID"], A, gid)
                self.assertEqual(row["run"], receipt["runID"])
                self.assertEqual(row["inFlight"]["approval"], self.boundary_approval)
                self.assertEqual(row["inFlight"]["tool"], "exec.shell")
            received = 0
            for chunk in chunks(proc, poll, timeout):
                received += len(chunk)
                yield chunk
                if case == "capture_pipe":
                    # Controlled read failure after actual data, while the effect is pending.
                    faults.append(case)
                    raise BrokenPipeError(errno.EPIPE, "synthetic capture loss")
                if case == "signal" and received == len(b"signal-body") and not faults:
                    # Only the verified bubblewrap child created for this fixture.
                    self.assertIsNone(proc.poll())
                    self.assertEqual(os.getpgid(proc.pid), proc.pid)
                    proc.kill()
                    faults.append(case)

        def watch(obj):
            if isinstance(obj, dict) and obj.get("op") == "result":
                raw = obj["text"].encode()
                frames.append((obj["callId"], obj["error"], len(raw), sha256(raw).digest()))
            return serialize(obj)

        def transport(pipe, frame, validate):
            if case != "delivery_pipe":
                return send(pipe, frame, validate)
            # Reproduce a real EPIPE in the original writer, without killing a host.
            reader, writer = os.pipe()
            os.close(reader)
            with os.fdopen(writer, "wb") as closed:
                try:
                    return send(closed, frame, validate)
                except BrokenPipeError:
                    faults.append(case)
                    raise

        with patch.object(agent, "output_chunks", observe), patch.object(agent, "encode", watch), \
                patch.object(agent, "send_capture", transport):
            calls = self._result_exchange(tools, True, boundary=case)
        self.assertEqual(len(children), 1)
        code = children[0].returncode
        self.assertIsNotNone(code)
        self.assertEqual(faults, [case] if case in ("signal", "capture_pipe", "delivery_pipe") else [])
        if case == "timeout":
            self.assertEqual(frames, [])
        elif expected is None:
            self.assertEqual(len(frames), 1)
            self.assertEqual(frames[0][:2], ("call_0", True))
            self.assertFalse(self._advertised_read(calls[1]))
            diagnostic = self._tool_response(calls[1])
            self.assertIn("No output bytes retained.", diagnostic)
            self.assertNotIn("partial-body", diagnostic)
            self.assertNotIn("ref=tr_", diagnostic)
        else:
            self.assertEqual(frames, [("call_0", False, len(expected), sha256(expected).digest())])
            self.assertTrue(expected.startswith(f"exit={code}\n".encode()))
            if case != "delivery_pipe":
                self.assertTrue(self._advertised_read(calls[1]))
                self.assertIn(f"exit={code}\n", self._tool_response(calls[1]))
            if tail is not None:
                header, sep, body = self._tool_response(calls[2]).partition("\n--- output ---\n")
                self.assertTrue(sep)
                self.assertIn(f"totalBytes={len(expected)}", header)
                self.assertIn(f"offset={len(expected) - len(tail)}", header)
                self.assertIn(f"returnedBytes={len(tail)}", header)
                self.assertIn("capture=complete", header)
                self.assertIn("nextOffset=none", header)
                self.assertEqual(body.encode(), tail)
        if case == "signal":
            self.assertEqual(code, -signal.SIGKILL)
        if case == "excess":
            self.assertEqual(code, 0)  # The exit header, not process failure, crosses the limit.
        self._check_diagnostic_restart(case)

    def _check_diagnostic_restart(self, case):
        import agent
        import threading
        from continuation import inventory

        gid, opid, receipt = self.boundary_task
        cid = receipt["conversationID"]
        stopped = case in ("timeout", "delivery_pipe")
        failed = case in ("capture_pipe", "excess")

        def snapshot(store):
            with store.tx() as db:
                g = store.access(db, A, self.project, gid)
                t = load(db, cid, A, gid)
                self.assertEqual(t["run"], receipt["runID"])
                self.assertEqual(t["phase"], "failed" if stopped else "completed")
                if stopped:
                    self.assertEqual(t["reason"], "timeout" if case == "timeout" else "executionFailed")
                    self.assertFalse(t["output"])
                self.assertEqual(bool(t.get("inFlight")), case == "timeout")
                self.assertEqual(len(t.get("uncertain", [])), int(failed))
                effects = inventory(store, g, t)["unknownEffects"]
                self.assertEqual(len(effects), int(failed or case == "timeout"))
                if effects:
                    self.assertEqual(effects[0], dict(tool="exec.shell", approval=self.boundary_approval, path=None))
                self.assertEqual(t["activities"], [] if case == "timeout" else [
                    dict(id="call_0", toolName="exec.shell", state="failed" if failed else "completed")
                ])
                return t

        before = snapshot(self.s)
        reopened = Store(self.s.root)
        worker = agent.Worker(reopened, os.environ["FLOE_TEST_ENGINE"], threading.Event(), uid())
        with patch.object(worker, "run", side_effect=AssertionError("unexpected redelivery")) as dispatch:
            worker.recover()
            self.assertFalse(worker.next_task())
            dispatch.assert_not_called()
        self.assertTrue(snapshot(reopened) == before)
        readback = Network(reopened).tasks.handle(A, dict(
            version=2, projectID=self.project, grantID=gid, operation="receipt", operationID=opid))
        self.assertEqual(readback["receipt"], receipt)

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL") and os.environ.get("FLOE_TEST_ENGINE")
                         and os.environ.get("FLOE_TOOL_RESULT_VECTORS"), "requires E2, bubblewrap and vector")
    def test_device_exit_diagnostics(self):
        spec, vector = self.tool_vector()
        tail = spec["text"][-1][0].encode() + b"\nstdoutTruncated=true"
        flags = (b"stdoutBytes=32 stderrBytes=1 stdoutTruncated=true stderrTruncated=true timedOut=true\n"
                 b'{"stdoutTruncated":true,"timedOut":true}\n')
        for case, code in (("exit1", 1), ("exit124", 124)):
            with self.subTest(case=case):
                data = flags + vector + b"\nstdoutTruncated=true"
                (self.work / "result").write_bytes(data)
                expected = f"exit={code}\nexit=0\n".encode() + data
                self._diagnostic_round(case, expected, tail=tail if code == 1 else None)
        self._diagnostic_round("signal", b"exit=-9\nsignal-body")

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL") and os.environ.get("FLOE_TEST_ENGINE"),
                         "requires E2 and bubblewrap")
    def test_device_exit_header_limit(self):
        (self.work / "result").write_bytes(b"x" * 1048576)
        self._diagnostic_round("limit", b"exit=0\n" + b"x" * (2097152 - 7), tail=b"x" * 13)
        self._diagnostic_round("excess", None)

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL") and os.environ.get("FLOE_TEST_ENGINE"),
                         "requires E2 and bubblewrap")
    def test_device_capture_and_delivery_loss(self):
        self._diagnostic_round("capture_pipe", None)
        self._diagnostic_round("delivery_pipe", b"exit=1\nverified-local")

    @unittest.skipUnless(os.environ.get("FLOE_TEST_SHELL") and os.environ.get("FLOE_TEST_ENGINE"),
                         "requires E2 and bubblewrap")
    def test_device_shell_timeout(self):
        self._diagnostic_round("timeout", None)


if __name__ == "__main__":
    unittest.main()
