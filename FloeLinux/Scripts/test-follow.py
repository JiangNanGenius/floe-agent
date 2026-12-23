#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""C1 shared frames and read-only scheduling under a simulated UTC clock."""

import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Device"))
import follow
import quote
from network import Network, envelope, payload
from routes import Routes
from store import Store, Reject, decode, encode, uid

A = "a" * 64
B = "b" * 64
CASES = json.loads((ROOT.parent / "docs/vectors/device-network-v2/follow.json").read_bytes())["cases"]


class Follow(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name).resolve()
        self.root = base / "project"
        self.docs = self.root / "notes"
        self.docs.mkdir(parents=True)
        self.s = Store(base / "state", True)
        self.net = Network(self.s)
        self.neg = set()
        info = CASES[0]["response"]["projects"][0]
        self.project = info["projectID"]
        self.grant = info["grantID"]
        with self.s.tx() as db:
            self.s.update(db, executor=True, model="unused", baseUrl="http://127.0.0.1")
            for peer in (A, B):
                db.execute("INSERT INTO peers VALUES(?,?,0,0,0,?)", (peer, b"{}", uid()))
            self.s.grant(db, A, self.project, info["name"], self.root, True, False)
            db.execute("UPDATE grants SET grantID=?", (self.grant,))
        self.start = CASES[1]["request"]
        self.plan = self.start["operationID"]
        self.stop = threading.Event()
        self.now = 1800000000
        clock = patch("follow.time.time", side_effect=lambda: self.now)
        clock.start()
        self.addCleanup(clock.stop)
        self.send(dict(version=1, operation="offers"))

    def send(self, frame, peer=A):
        return decode(self.net.reply(peer, encode(frame), self.neg))

    def run_one(self):
        return follow.run_due(self.s, self.stop, lambda: self.now)

    def do(self, op, **kw):
        return self.net.tasks.handle(
            A, dict(version=2, projectID=self.project, grantID=self.grant, operation=op, **kw)
        )

    def status(self):
        return self.do("followStatus", planID=self.plan)["plan"]

    def test_no_downgrade(self):
        routes = Routes(self.s, None, self.stop)
        self.addCleanup(routes.close)
        item = dict(projectID=self.project, grantID=self.grant, files=True)
        with patch("routes.Channel") as channel:
            request = channel.return_value.request
            request.return_value = dict(projects=[item])
            for version in (None, 0, True, "1", 2):
                if version is not None:
                    item["followVersion"] = version
                with self.assertRaisesRegex(Reject, "unsupportedVersion"):
                    routes.request(A, "deviceTask", self.start)
                request.assert_called_once_with("deviceTask", dict(version=2, operation="directory"))
                request.reset_mock()

    def test_quote_evidence(self):
        for header, valid in (
            ("项目,数量,单价", '"支架,小",3,14'),
            ("| Item | Qty | Unit Price |", "| bracket | 3 | 14 |"),
        ):
            rows, review = quote.priced_rows([header, valid])
            self.assertFalse(review)
            self.assertIn("= 42", rows[0])
        for missing in ("桌子,3,", "桌子,3,1,200", '桌子,3,"1,200"', '桌子,3,"14', "桌子,3,=14"):
            draft = quote.render({"a.csv": ("", "项目,数量,单价\n支架,3,14\n" + missing)}, "quote")
            self.assertIn("= 42", draft)
            self.assertIn("请核对", draft)
            self.assertEqual(draft.count(" × "), 1)

    def test_concurrent_edit_retries_next_check(self):
        source = self.docs / "input.txt"
        source.write_text("original")
        read = quote.read_file

        def change(*args, **kw):
            result = read(*args, **kw)
            source.write_text("corrected")
            return result

        self.net.tasks.handle(A, self.start)
        with patch("quote.read_file", change):
            self.assertTrue(self.run_one())
        self.assertEqual(self.status()["checks"], [dict(at=self.now, outcome="failed")])
        self.now += follow.DAY
        self.assertTrue(self.run_one())
        self.assertIn("corrected", self.status()["checks"][-1]["draft"])

    def test_shared_frames(self):
        (self.docs / "材料.md").write_text("钢材 5 件，单价待确认")
        for c in CASES:
            with self.subTest(case=c["name"]):
                name = c["name"]
                self.assertEqual(decode(payload(c["wireRequest"]["remotePayload"])), c["request"])
                if name == "status":
                    self.assertTrue(self.run_one())
                if name == "resume":
                    self.now = 1800000420
                if name == "onceStopped":
                    self.now = 1800000500
                    self.assertTrue(self.run_one())
                raw = self.send(c["wireRequest"], B if name == "revoked" else A)
                if "failure" in c:
                    self.assertEqual(raw, c["wireResponse"])
                    continue
                expected = decode(payload(c["wireResponse"]["remotePayload"]))
                self.assertEqual(c["response"], expected)
                self.assertNotIn("failure", raw)
                got = decode(payload(raw["remotePayload"]))
                if "plan" in expected:
                    # Rendered wording and opaque cursors are host defined.
                    self.assertTrue(got["nextCursor"])
                    got["nextCursor"] = expected["nextCursor"]
                    for real, sample in zip(got["plan"]["checks"], expected["plan"]["checks"]):
                        if sample["outcome"] == "draft":
                            self.assertIn("钢材 5 件", real["draft"])
                            real["draft"] = sample["draft"]
                self.assertEqual(got, expected)
        print("shared frames", len(CASES))

    def test_authority_and_receipts(self):
        self.neg.clear()
        self.assertEqual(self.send(envelope(self.start, "deviceTask"))["failure"], "unsupportedVersion")
        self.send(dict(version=1, operation="offers"))
        r = self.net.tasks.handle(A, self.start)
        self.assertEqual(self.net.tasks.handle(A, dict(self.start, once=False)), r)
        for bad in [dict(once=1), dict(kind="shell"), dict(extra=True), dict(operationID=uid()), dict(once=True)]:
            with self.assertRaises(Reject):
                self.net.tasks.handle(A, dict(self.start, **bad))
        with self.assertRaises(Reject):
            self.do("create", operationID=self.plan, text="must not run")
        for rev in (True, 0, 2):
            with self.assertRaises(Reject):
                self.do("followControl", operationID=uid(), planID=self.plan, revision=rev, action="pause")
        with self.s.tx() as db:
            new = self.s.grant(db, A, self.project, "Lab", self.root, False, False)
            self.assertFalse(db.execute("SELECT 1 FROM follow_plans").fetchone())
        with self.assertRaises(Reject):
            self.status()
        with self.assertRaises(Reject):
            self.net.tasks.handle(A, dict(self.start, grantID=new))
        item = self.net.tasks.handle(A, dict(version=2, operation="directory"))["projects"][0]
        self.assertNotIn("followVersion", item)

    def test_scope_and_retention(self):
        other = self.root / "second"
        other.mkdir()
        with self.s.tx() as db:
            self.s.grant(db, B, uid(), "Other", other, True, False)
        (self.root / "alias").symlink_to(other)
        for folder in (
            "..",
            "/tmp",
            "alias",
            "second",
            ".hidden",
            "credentials",
            "notes/..",
            "notes/",
            "notes//a",
        ):
            with self.assertRaises(Reject):
                self.net.tasks.handle(A, dict(self.start, folder=folder))
        secret = other / "data.txt"
        secret.write_text("must stay private")
        (self.docs / "link.md").symlink_to(secret)
        os.link(secret, self.docs / "hard.md")
        for name in ("secret.txt", "api_key.csv", "binary.dat", ".hidden.md", "id_dsa.txt"):
            (self.docs / name).write_text("must stay private")
        (self.docs / "nested").mkdir()
        (self.docs / "nested" / "file.md").write_text("must stay private")
        self.net.tasks.handle(A, self.start)
        self.assertTrue(self.run_one())
        self.assertEqual(self.status()["checks"][-1]["outcome"], "empty")
        (self.docs / "price.CSV").write_text("项目,数量,单价\n桌子,3,12.50")
        self.now += 8 * follow.DAY
        self.assertTrue(self.run_one())
        self.assertFalse(self.run_one())
        plan = self.status()
        self.assertEqual(len(plan["checks"]), 2)
        self.assertEqual(plan["nextAt"], self.now + follow.DAY)
        content = plan["checks"][-1]["draft"]
        self.assertIn("37.50", content)
        self.assertNotIn("private", content)
        for _ in range(8):
            self.now += follow.DAY
            self.assertTrue(self.run_one())
        checks = self.status()["checks"]
        self.assertEqual(len(checks), 7)
        self.assertTrue(all(c["outcome"] == "unchanged" and "draft" not in c for c in checks))
        for i in range(4):
            (self.docs / f"{i}.md").write_text("大" * 240 + "\n" + ("新资料" * 90 + "\n") * 35)
        self.now += follow.DAY
        self.assertTrue(self.run_one())
        self.assertLessEqual(len(self.status()["checks"][-1]["draft"].encode()), 8192)

    def test_once_and_failure(self):
        (self.docs / "oversize.txt").write_bytes(b"x" * (quote.MAX_FILE + 1))
        self.net.tasks.handle(A, dict(self.start, once=True))
        with self.assertRaises(Reject):
            self.do("followControl", planID=self.plan, operationID=uid(), revision=1, action="pause")
        self.assertTrue(self.run_one())
        p = self.status()
        self.assertEqual((p["state"], p["revision"], p["checks"][0]["outcome"]), ("stopped", 1, "failed"))
        self.assertNotIn("nextAt", p)
        self.now += follow.DAY
        self.assertFalse(self.run_one())
        with self.assertRaises(Reject):
            self.do("followControl", planID=self.plan, operationID=uid(), revision=1, action="resume")

    def test_stop_or_revoke_during_scan(self):
        (self.docs / "note.md").write_text("new")
        self.net.tasks.handle(A, self.start)
        render = quote.render

        def pause(*args):
            self.do("followControl", planID=self.plan, operationID=uid(), action="pause", revision=1)
            return render(*args)

        with patch("quote.render", pause):
            self.assertFalse(self.run_one())
        self.assertEqual(self.status()["checks"], [])
        self.do("followControl", planID=self.plan, operationID=uid(), action="resume", revision=2)

        def revoke(*args):
            with self.s.tx() as db:
                self.s.revoke(db, A, self.project)
            return render(*args)

        with patch("quote.render", revoke):
            self.assertFalse(self.run_one())
        with self.assertRaises(Reject):
            self.status()
        with self.s.tx() as db:
            self.assertFalse(db.execute("SELECT 1 FROM follow_plans").fetchone())


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
