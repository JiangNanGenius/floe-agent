#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""C1 shared frames and read-only scheduling under a simulated UTC clock."""

import json
import os
import sys
import tempfile
import threading
import unittest
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace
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
            self.epochs = {A: uid(), B: uid()}
            for peer in (A, B):
                db.execute("INSERT INTO peers VALUES(?,?,0,0,0,?)", (peer, b"{}", self.epochs[peer]))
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
        return decode(self.net.reply(peer, encode(frame), self.neg, connection_epoch=self.epochs[peer]))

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

    def test_quote_embedded_header_is_part_of_one_item(self):
        # The old physical-line parser re-detected the embedded header and priced 3 x 14.
        value = ('项目,数量,单价\r\n"套件 ""A"",说明\r\n项目,数量,单价\r\n'
                 '配件,3,14\r\n尾",2,5\r\n正常,4,1.25\r\n')
        source = self.docs / "items.CSV"
        raw = value.encode("utf-8-sig")
        source.write_bytes(raw)
        self.net.tasks.handle(A, self.start)
        self.assertTrue(self.run_one())
        report = self.status()["checks"][-1]
        self.assertEqual(report["outcome"], "draft")
        draft = report["draft"]
        self.assertEqual([s for s in draft.splitlines() if s.startswith("- ")], [
            '- 套件 "A",说明  项目,数量,单价  配件,3,14  尾 · 2 × 5 = 10',
            "- 正常 · 4 × 1.25 = 5.00",
        ])
        self.assertNotIn("3 × 14", draft)
        self.assertNotIn("Check items", draft)
        self.assertEqual(source.read_bytes(), raw)

    def test_quote_multiline_preserves_next_row_and_whitespace(self):
        for newline in ("\n", "\r", "\r\n"):
            with self.subTest(newline=newline):
                value = newline.join(("Item,Qty,Price", '"First ', "", "  Part,3,14", 'End",2,6',
                                      "", "Last,3,7"))
                draft = quote.render({"list.csv": ("", value)}, "quote")
                gap = " " * len(newline)
                self.assertIn(f"- First {gap}{gap}  Part,3,14{gap}End · 2 × 6 = 12", draft)
                self.assertIn("- Last · 3 × 7 = 21", draft)
                self.assertEqual(draft.count(" × "), 2)
                self.assertNotIn("Check items", draft)

    def test_quote_unclosed_record_cannot_restart_table(self):
        value = '项目,数量,单价\n原行,1,9\n"未闭合\n项目,数量,单价\n配件,3,14\n'
        draft = quote.render({"broken.csv": ("", value), "next.csv": ("", "名称,数量,单价\n下份,2,4")}, "quote")
        self.assertEqual([s for s in draft.splitlines() if s.startswith("- ")],
                         ["- 原行 · 1 × 9 = 9", "- 下份 · 2 × 4 = 8"])
        self.assertIn("请核对品项、数量和价格 / Check items", draft)

    def test_quote_pipe_tab_and_item_limit(self):
        table = ("说明\n\n| Item | Qty | Unit Price | Note, optional |\n"
                 "|:---|---:|---:|---|\n| bracket | 3 | 14 | steel |")
        tab = "品名\t数量\t单价\n支架\t2\t3"
        csv_text = 'Item,Qty,Price,"Notes | tax"\nClamp,2,7,"brass, steel"'
        draft = quote.render({"table.md": ("", table), "items.txt": ("", tab), "items.csv": ("", csv_text)}, "quote")
        self.assertIn("- bracket · 3 × 14 = 42", draft)
        self.assertIn("- 支架 · 2 × 3 = 6", draft)
        self.assertIn("- Clamp · 2 × 7 = 14", draft)
        self.assertNotIn("Check items", draft)
        value = "Item,Qty,Price\n" + "".join(f'"Item {i}\nPart",1,2\n' for i in range(21))
        draft = quote.render({"limit.csv": ("", value)}, "quote")
        self.assertEqual(draft.count(" × "), 20)
        self.assertNotIn("- Item 20 ", draft)
        self.assertIn("Check items", draft)
        self.assertLessEqual(len(draft.encode()), 8192)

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

    def _plan_row(self):
        with self.s.tx() as db:
            return dict(follow.get(db, A, self.plan, self.grant))

    def _start_note(self):
        source = self.docs / "note.md"
        source.write_text("original")
        self.net.tasks.handle(A, self.start)
        return source

    def _control(self, action, revision, oid=None):
        return self.do("followControl", planID=self.plan, operationID=oid or uid(),
                       action=action, revision=revision)

    @staticmethod
    def _before_receipt_peer():
        # Old execution peer: a missing or replaced folder failed before reserving the ID.
        bound = follow.bound_folder

        def legacy(db, grant, row, *, status=False):
            if not bound(db, grant, row):
                raise Reject("notShared")
            return True

        return patch("follow.bound_folder", side_effect=legacy)

    def test_rebound_folder_masks_status_and_blocks_resume_until_original_returns(self):
        self._start_note()
        self.assertTrue(self.run_one())
        self._control("pause", 1)
        old = self._plan_row()
        expected = self.status()
        self.assertIn("original", expected["checks"][0]["draft"])
        args = SimpleNamespace(action="follow-show", peer=A, plan=self.plan)
        saved = self.root / "held"
        self.docs.rename(saved)
        retry = uid()
        for link in (False, True):
            with self.subTest(link=link):
                if link:
                    self.docs.symlink_to(saved, target_is_directory=True)
                else:
                    self.docs.mkdir()
                for cursor in ({}, dict(after="a" + str(old["seq"]))):
                    masked = self.do("followStatus", planID=self.plan, **cursor)
                    self.assertTrue(masked["changed"])
                    self.assertEqual(masked["plan"], dict(expected, checks=[]))
                with self.assertRaisesRegex(Reject, "notShared"):
                    follow.local(self.s, args)
                with self._before_receipt_peer(), self.assertRaisesRegex(Reject, "notShared"):
                    self._control("resume", 2, retry)
                self.assertEqual(self._plan_row(), old)
                with self.s.tx() as db:
                    self.assertIsNone(db.execute("SELECT 1 FROM receipts WHERE peer=? AND id=?",
                                                 (A, retry)).fetchone())
                if link:
                    self.docs.unlink()
                else:
                    self.docs.rmdir()
        saved.rename(self.docs)
        self.s = Store(self.s.root)
        self.net = Network(self.s)
        self.assertEqual(follow.local(self.s, args), expected)
        self.assertEqual(self.status(), expected)
        receipt = self._control("resume", 2, retry)
        self.assertEqual(self._control("resume", 2, retry), receipt)
        self.assertTrue(self.run_one())
        self.assertFalse(self.run_one())
        self.assertEqual([v["outcome"] for v in self.status()["checks"]], ["draft", "unchanged"])

    def test_missing_folder_allows_manual_stop_without_returning_draft(self):
        self._start_note()
        self.assertTrue(self.run_one())
        original = self.status()["checks"]
        self.docs.rename(self.root / "held")
        self._control("pause", 1)
        result = follow.local(self.s, SimpleNamespace(action="follow-stop", peer=A, plan=self.plan, revision=2))
        self.assertEqual(result["state"], "stopped")
        self.assertNotIn("draft", result["checks"][0])
        self.assertEqual(decode(self._plan_row()["body"])["checks"], original)
        self.assertFalse(self.run_one())

    def test_remote_stop_after_folder_replacement(self):
        self._start_note()
        self.assertTrue(self.run_one())
        before = self.status()["checks"]
        self.docs.rename(self.root / "held")
        self.docs.mkdir()
        result = self._control("stop", 1)
        self.assertEqual(set(result["receipt"]), {"planID", "operationID", "state"})
        self.assertEqual(result["receipt"]["state"], "accepted")
        stored = decode(self._plan_row()["body"])
        self.assertEqual((stored["state"], stored["checks"]), ("stopped", before))

    @staticmethod
    def _reads(events, during=None):
        # Count the actual unbuffered read, not path lookups or successful drafts.
        fdopen = os.fdopen

        def opened(fd, *args, **kwargs):
            raw = fdopen(fd, *args, **kwargs)

            class Watched:
                def __enter__(self):
                    return self

                def __exit__(self, *exc):
                    raw.close()

                def fileno(self):
                    return raw.fileno()

                def read(self, limit):
                    st = os.fstat(raw.fileno())
                    events.append((st.st_dev, st.st_ino))
                    if during is not None:
                        during()
                    return raw.read(limit)

            return Watched()

        return patch("quote.os.fdopen", opened)

    @staticmethod
    def _key(path):
        st = path.stat()
        return st.st_dev, st.st_ino

    def _assert_scan_failed(self):
        row = self._plan_row()
        self.assertEqual(decode(row["body"])["checks"], [dict(at=self.now, outcome="failed")])
        self.assertEqual(decode(row["seen"]), {})

    def test_readdir_entry_replaced_before_stat_never_reads(self):
        source = self._start_note()
        new = self.root / "incoming"
        new.write_text("new")
        incoming = self._key(new)
        scan = os.scandir
        calls, entries = [], []

        def swap_before_stat(fd):
            with scan(fd) as it:
                for entry in it:
                    if entry.name == source.name:
                        entries.append(entry.inode())
                        new.replace(source)
                        self.assertNotEqual(entries[-1], source.stat().st_ino)
                    yield entry

        with self._reads(calls), patch("quote.os.scandir", lambda fd: closing(swap_before_stat(fd))):
            self.assertTrue(self.run_one())
        self.assertEqual(len(entries), 1)
        self.assertEqual(self._key(source), incoming)
        self.assertNotEqual(entries[0], incoming[1])
        self.assertEqual(calls, [])
        self._assert_scan_failed()

    def test_same_name_substitution_before_open_only_valid_next_scan(self):
        source = self._start_note()
        new = self.root / "incoming"
        new.write_text("next generation")
        incoming = self._key(new)
        read = quote.read_file
        calls = []

        def replace(*args, **kwargs):
            new.replace(source)
            return read(*args, **kwargs)

        with self._reads(calls), patch("quote.read_file", side_effect=replace) as hook:
            self.assertTrue(self.run_one())
            hook.assert_called_once()
        self.assertEqual(calls, [])
        self._assert_scan_failed()
        self.assertEqual(self._key(source), incoming)
        self.assertFalse(new.exists())
        self.now += follow.DAY
        with self._reads(calls):
            self.assertTrue(self.run_one())
        self.assertEqual(calls, [incoming])
        self.assertIn("next generation", self.status()["checks"][-1]["draft"])

    def test_link_substitution_before_open_never_reads(self):
        source = self._start_note()
        other = self.root / "another.md"
        other.write_text("other")
        read = quote.read_file
        calls = []

        def link(*args, **kwargs):
            source.unlink()
            source.symlink_to(other)
            return read(*args, **kwargs)

        with self._reads(calls), patch("quote.read_file", side_effect=link) as hook:
            self.assertTrue(self.run_one())
            hook.assert_called_once()
        self.assertTrue(source.is_symlink())
        self.assertEqual(calls, [])
        self._assert_scan_failed()

    def test_handle_disagrees_even_when_name_still_matches(self):
        source = self._start_note()
        other = self.root / "another.md"
        other.write_text("original")
        self.assertNotEqual(self._key(source), self._key(other))
        real_open = os.open
        calls, opened = [], []

        def redirect(name, flags, *args, **kwargs):
            if name == source.name:
                fd = kwargs["dir_fd"]
                parent = os.fstat(fd)
                self.assertEqual((parent.st_dev, parent.st_ino), self._key(self.docs))
                opened.append(name)
                return real_open(other, flags)
            return real_open(name, flags, *args, **kwargs)

        with self._reads(calls), patch("quote.os.open", redirect):
            self.assertTrue(self.run_one())
        self.assertEqual(opened, [source.name])
        self.assertEqual(calls, [])
        self._assert_scan_failed()

    def test_rebound_parent_before_open_never_reads(self):
        source = self._start_note()
        held = self.root / "held"
        read = quote.read_file
        calls = []

        def move(grant, fd, name, *rest):
            self.docs.rename(held)
            self.docs.mkdir()
            source.write_text("replacement")
            self.assertEqual(os.fstat(fd).st_ino, held.stat().st_ino)
            return read(grant, fd, name, *rest)

        with self._reads(calls), patch("quote.read_file", side_effect=move) as hook:
            self.assertTrue(self.run_one())
            hook.assert_called_once()
        self.assertEqual(calls, [])
        self._assert_scan_failed()
        self.assertEqual(self.status(), dict(decode(self._plan_row()["body"]), checks=[]))

    def test_swap_during_read_consumes_only_already_open_original(self):
        source = self._start_note()
        new = self.root / "incoming"
        new.write_text("other")
        original, incoming = self._key(source), self._key(new)
        calls = []
        with self._reads(calls, lambda: new.replace(source)):
            self.assertTrue(self.run_one())
        self.assertEqual(self._key(source), incoming)
        self.assertEqual(calls, [original])
        self.assertNotIn(incoming, calls)
        self._assert_scan_failed()

    def test_change_after_render_before_commit_never_publishes_stale_text(self):
        source = self._start_note()
        render = quote.render
        calls = []

        def change(*args):
            result = render(*args)
            source.write_text("now different")
            os.utime(source, ns=(1000000000, 1000000000))
            return result

        with self._reads(calls), patch("quote.render", side_effect=change) as hook:
            self.assertTrue(self.run_one())
            hook.assert_called_once()
        self.assertEqual(calls, [self._key(source)])
        self._assert_scan_failed()
        self.now += follow.DAY
        self.assertTrue(self.run_one())
        self.assertIn("now different", self.status()["checks"][-1]["draft"])

    def test_same_root_regrant_before_read_discards_scan(self):
        self._start_note()
        read = quote.read_file
        calls = []

        def regrant(*args, **kwargs):
            with self.s.tx() as db:
                new = self.s.grant(db, A, self.project, "Lab", self.root, True, False)
                self.assertNotEqual(new, self.grant)
            return read(*args, **kwargs)

        with self._reads(calls), patch("quote.read_file", side_effect=regrant) as hook:
            self.assertFalse(self.run_one())
            hook.assert_called_once()
        self.assertEqual(calls, [])
        with self.assertRaises(Reject):
            self.status()
        with self.s.tx() as db:
            self.assertIsNone(db.execute("SELECT 1 FROM follow_plans").fetchone())

    def test_pause_then_revoke_during_reads_cannot_commit(self):
        source = self._start_note()
        calls = []
        with self._reads(calls, lambda: self._control("pause", 1)):
            self.assertFalse(self.run_one())
        paused = self.status()
        self.assertEqual((paused["state"], paused["checks"]), ("paused", []))
        self._control("resume", 2)

        def revoke():
            with self.s.tx() as db:
                self.s.revoke(db, A, self.project)

        with self._reads(calls, revoke):
            self.assertFalse(self.run_one())
        self.assertEqual(calls, [self._key(source)] * 2)
        with self.assertRaises(Reject):
            self.status()
        with self.s.tx() as db:
            self.assertIsNone(db.execute("SELECT 1 FROM follow_plans").fetchone())

    def test_parent_replaced_before_commit_keeps_prior_draft(self):
        source = self._start_note()
        self.assertTrue(self.run_one())
        before = self._plan_row()
        saved = self.root / "held"
        source.write_text("second change")
        original = self._key(source)
        render = quote.render
        calls = []

        def move(*args):
            result = render(*args)
            self.docs.rename(saved)
            self.docs.mkdir()
            source.write_text("other folder")
            return result

        self.now += follow.DAY
        with self._reads(calls), patch("quote.render", side_effect=move) as hook:
            self.assertTrue(self.run_one())
            hook.assert_called_once()
        self.assertEqual(calls, [original])
        self.assertNotIn(self._key(source), calls)
        row = self._plan_row()
        self.assertEqual(row["seen"], before["seen"])
        self.assertEqual(decode(row["body"])["checks"],
                         [*decode(before["body"])["checks"], dict(at=self.now, outcome="failed")])
        self.assertEqual(self.status(), dict(decode(row["body"]), checks=[]))

    def _wire_status(self, plan=None, after=None, *, failure=None):
        req = dict(version=2, operation="followStatus", projectID=self.project,
                   grantID=self.grant, planID=plan or self.plan)
        if after is not None:
            req["after"] = after
        wire = self.send(envelope(req, "deviceTask"))
        if failure:
            self.assertEqual(wire, dict(version=1, failure=failure))
            return
        self.assertEqual(set(wire), {"version", "remotePayload"})
        result = decode(payload(wire["remotePayload"]))
        cursor = result["nextCursor"]
        self.assertIsInstance(cursor, str)
        self.assertTrue(0 < len(cursor.encode()) <= 160)
        self.assertIs(result["changed"], cursor != after)
        self.assertIs(result["changed"], "plan" in result)
        self.assertEqual(set(result), {"version", "operation", "changed", "nextCursor"} |
                         ({"plan"} if result["changed"] else set()))
        return result

    def test_wire_sibling_and_original_return(self):
        # C1 01–06, 10, 13, 20. Compare complete decoded snapshots.
        self.start = dict(self.start, kind="brief")
        self._start_note().write_text("交期周五")
        self.assertTrue(self.run_one())
        self._control("pause", 1)
        sibling = uid()
        (self.root / "list.csv").write_text("项目,数量,单价\n支架,3,14")
        self.net.tasks.handle(A, dict(self.start, operationID=sibling, folder=".", kind="quote"))
        self.assertTrue(self.run_one())
        a, b = self._wire_status(), self._wire_status(sibling)
        self.assertIn("交期周五", a["plan"]["checks"][0]["draft"])
        self.assertIn("42", b["plan"]["checks"][0]["draft"])
        original = self._plan_row()
        self.assertFalse(self._wire_status(after=a["nextCursor"])["changed"])
        held = self.root / "held"
        self.docs.rename(held)
        masked = self._wire_status(after=a["nextCursor"])
        self.assertEqual(masked["plan"], dict(a["plan"], checks=[]))
        self.assertEqual(self._wire_status(), masked)
        self.assertFalse(self._wire_status(after=masked["nextCursor"])["changed"])
        self.assertEqual(self._wire_status(sibling), b)
        self.assertFalse(self._wire_status(sibling, b["nextCursor"])["changed"])
        self.docs.mkdir()
        (self.docs / "other.md").write_text("not this plan")
        self.assertEqual(self._wire_status(), masked)
        (self.docs / "other.md").unlink()
        self.docs.rmdir()
        self.docs.symlink_to(held, target_is_directory=True)
        self.s = Store(self.s.root)
        self.net, self.neg = Network(self.s), set()
        self.send(dict(version=1, operation="offers"))
        self.assertEqual(self._wire_status(after=a["nextCursor"]), masked)
        self.assertEqual(self._wire_status(sibling), b)
        self.assertEqual(self._plan_row(), original)
        self.docs.unlink()
        held.rename(self.docs)
        self.assertEqual(self._wire_status(after=masked["nextCursor"]), a)
        self.docs.rename(held)
        self._control("stop", 2)
        stopped = self._wire_status(after=masked["nextCursor"])
        self.assertEqual(stopped["plan"], dict(a["plan"], state="stopped", revision=3, checks=[]))
        held.rename(self.docs)
        restored = self._wire_status(after=stopped["nextCursor"])
        self.assertEqual(restored["plan"], dict(a["plan"], state="stopped", revision=3))
        self.assertFalse(self.run_one())

    def test_wire_unreadable_changes_even_without_checks(self):
        # C1 15. No execution, no history, no seq change.
        self._start_note()
        before = self._wire_status()
        self.assertEqual(before["plan"]["checks"], [])
        held = self.root / "held"
        self.docs.rename(held)
        masked = self._wire_status(after=before["nextCursor"])
        self.assertEqual(masked["plan"], before["plan"])
        held.rename(self.docs)
        self.assertEqual(self._wire_status(after=masked["nextCursor"]), before)

    def _after_handle(self, change):
        handle = self.net.tasks.handle

        def between(*args, **kwargs):
            result = handle(*args, **kwargs)
            change()
            return result

        return patch.object(self.net.tasks, "handle", side_effect=between)

    def test_wire_last_folder_check_replaces_both_response_shapes(self):
        # C1 18. Intervene after the Tasks transaction, before Network's last read.
        self._start_note()
        self.assertTrue(self.run_one())
        a = self._wire_status()
        held = self.root / "held"

        def replace():
            self.docs.rename(held)
            self.docs.mkdir()

        for after in (None, a["nextCursor"]):
            with self.subTest(after=after):
                with self._after_handle(replace):
                    masked = self._wire_status(after=after)
                self.assertEqual(masked["plan"], dict(a["plan"], checks=[]))
                self.docs.rmdir()
                held.rename(self.docs)
                self.assertEqual(self._wire_status(after=masked["nextCursor"]), a)
        # No earlier readable body may survive an unchanged masked response.
        with self._after_handle(replace):
            self.assertFalse(self._wire_status(after=masked["nextCursor"])["changed"])

    def test_wire_last_authority_check_rejects(self):
        # C1 17, 19. Keeping G while toggling files is a synthetic-only case.
        self._start_note()
        self.assertTrue(self.run_one())
        original = self._wire_status()
        req = dict(version=2, operation="followStatus", projectID=self.project,
                   grantID=self.grant, planID=self.plan)
        raw = encode(envelope(req, "deviceTask"))
        for kwargs in ({}, dict(connection_epoch=uid())):
            self.assertEqual(decode(self.net.reply(A, raw, self.neg, **kwargs)),
                             dict(version=1, failure="notShared"))
        with patch("quote.identity", side_effect=OSError(5, "I/O", "notes")):
            self._wire_status(failure="unavailable")

        def sql(stmt, *args):
            with self.s.tx() as db:
                db.execute(stmt, args)

        with self._after_handle(lambda: sql("UPDATE grants SET files=0 WHERE grantID=?", self.grant)):
            self._wire_status(failure="notShared")
        sql("UPDATE grants SET files=1 WHERE grantID=?", self.grant)
        replacement = uid()
        with self._after_handle(lambda: sql("UPDATE peers SET epoch=? WHERE id=?", replacement, A)):
            self._wire_status(failure="notShared")
        self._wire_status(failure="notShared")
        self.epochs[A] = replacement
        self.neg.clear()
        self.send(dict(version=1, operation="offers"))
        held = self.root.with_name("former")

        def change_root():
            self.root.rename(held)
            self.root.mkdir()

        with self._after_handle(change_root):
            self._wire_status(failure="notShared")
        self.root.rmdir()
        held.rename(self.root)
        self.assertEqual(self._wire_status(), original)

        def regrant():
            with self.s.tx() as db:
                self.assertNotEqual(self.s.grant(db, A, self.project, "Lab", self.root, True, False), self.grant)

        with self._after_handle(regrant):
            self._wire_status(after=original["nextCursor"], failure="notShared")
        self._wire_status(failure="notShared")

    def test_wire_scope_loss_is_not_a_missing_folder(self):
        self._start_note()
        self.assertTrue(self.run_one())
        with self.s.tx() as db:
            self.s.grant(db, A, uid(), "Nested", self.docs, True, False)
        self._wire_status(failure="notShared")
        self.docs.rename(self.root / "held")
        self._wire_status(failure="notShared")

    def _route(self, intercept):
        from link import LinkError

        calls = []

        def connect(addr):
            negotiated = set()
            epoch = self.epochs[A]

            def receive(raw, timeout):
                msg = decode(raw)
                if msg["operation"] == "offers":
                    return self.net.reply(A, raw, negotiated, connection_epoch=epoch)
                self.assertEqual(msg["operation"], "deviceTask")
                req = decode(payload(msg["remotePayload"]))
                calls.append(req["operation"])
                reply = self.net.reply(A, raw, negotiated, connection_epoch=epoch)
                if intercept(req, decode(reply)):
                    raise LinkError(-13)
                return reply

            return SimpleNamespace(receive=receive, close=lambda: None)

        routes = Routes(self.s, SimpleNamespace(connect=connect), self.stop)
        self.addCleanup(routes.close)

        def request(req):
            return routes.request(A, "deviceTask", req)

        # A live pooled path and the original direct fallback, without a real connection.
        request(dict(version=2, operation="directory"))
        calls.clear()
        return request, calls

    def _paused_resume(self):
        self._start_note()
        self._control("pause", 1)
        return dict(version=2, projectID=self.project, grantID=self.grant,
                    operation="followControl", planID=self.plan, action="resume",
                    revision=2, operationID=uid())

    def test_route_lost_refusal_never_resumes_on_unknown(self):
        req = self._paused_resume()
        prior = self._plan_row()
        saved = self.root / "held"
        self.docs.rename(saved)

        def lose(command, wire):
            if command["operation"] != "followControl" or not saved.exists():
                return False
            self.assertIn(wire["failure"], ("notShared", "conflict"))
            saved.rename(self.docs)
            return True

        request, calls = self._route(lose)
        unknown = dict(operationID=req["operationID"], state="unknown")
        with self._before_receipt_peer():
            self.assertEqual(request(req), dict(version=2, operation="followControl", receipt=unknown))
        self.assertEqual(calls, ["directory", "followControl", "directory", "receipt"])
        self.assertEqual(self._plan_row(), prior)
        self.assertFalse(self.run_one())
        self.assertEqual(request(dict(version=2, projectID=self.project, grantID=self.grant,
                                      operation="receipt", operationID=req["operationID"]))["receipt"], unknown)
        self.assertEqual(calls[-1], "receipt")
        again, new_calls = self._route(lambda *_: False)
        self.assertEqual(again(req)["receipt"], unknown)
        self.assertEqual(new_calls, ["directory", "receipt"])
        with self.assertRaisesRegex(Reject, "conflict"):
            again(dict(req, revision=3))
        self.assertEqual(new_calls, ["directory", "receipt"])
        plan = again(dict(version=2, projectID=self.project, grantID=self.grant,
                          operation="followStatus", planID=self.plan))["plan"]
        self.assertEqual((plan["state"], plan["revision"]), ("paused", 2))
        fresh = dict(req, operationID=uid(), revision=plan["revision"])
        accepted = again(fresh)["receipt"]
        self.assertEqual(accepted, dict(operationID=fresh["operationID"], state="accepted", planID=self.plan))
        self.assertEqual(new_calls.count("followControl"), 1)
        self.assertEqual(self.status()["revision"], 3)
        self.assertTrue(self.run_one())
        self.assertFalse(self.run_one())

    def test_route_before_dispatch_uses_fallback_once(self):
        req = self._paused_resume()
        armed = False

        def lose(command, wire):
            nonlocal armed
            if armed and command["operation"] == "directory":
                armed = False
                return True
            return False

        request, calls = self._route(lose)
        armed = True
        self.assertEqual(request(req)["receipt"]["state"], "accepted")
        self.assertEqual(calls, ["directory", "directory", "followControl"])
        self.assertEqual(self.status()["revision"], 3)

    def test_route_lost_accepted_only_reads_receipt(self):
        req = self._paused_resume()
        request, calls = self._route(lambda command, _: command["operation"] == "followControl")
        got = request(req)["receipt"]
        self.assertEqual(got, dict(operationID=req["operationID"], state="accepted", planID=self.plan))
        self.assertEqual(calls, ["directory", "followControl", "directory", "receipt"])
        self.assertEqual(request(req)["receipt"], got)
        self.assertEqual(calls.count("followControl"), 1)
        self.assertEqual(self.status()["revision"], 3)

    def test_route_other_controls_keep_original_recovery(self):
        from link import LinkError

        # A failure before the first send leaves the local fingerprint but
        # no receipt. Only resume changes its policy when revisiting that ID.
        self._start_note()
        for change, revision in (("pause", 1), ("stop", 2)):
            req = dict(version=2, projectID=self.project, grantID=self.grant,
                       operation="followControl", planID=self.plan, action=change,
                       revision=revision, operationID=uid())
            with patch("routes.Channel", side_effect=LinkError(-13)):
                with self.assertRaisesRegex(Reject, "disconnected"):
                    Routes(self.s, None, self.stop).request(A, "deviceTask", req)
            request, calls = self._route(lambda *_: False)
            self.assertEqual(request(req)["receipt"]["state"], "accepted")
            self.assertEqual(calls, ["directory", "receipt", "followControl"])
        self.assertEqual(self.status()["state"], "stopped")

    def _resume_receipt(self, req):
        return self.do("receipt", operationID=req["operationID"])["receipt"]

    def test_resume_lost_conflict_survives_reopen_and_restoration(self):
        req = self._paused_resume()
        old = self._plan_row()
        held = self.root / "held"
        self.docs.rename(held)
        self.docs.mkdir()
        rejected = dict(operationID=req["operationID"], state="rejected")

        def lose(command, wire):
            if command["operation"] != "followControl":
                return False
            self.assertEqual(wire, dict(version=1, failure="conflict"))
            self.assertEqual(self._resume_receipt(req), rejected)
            self.docs.rmdir()
            held.rename(self.docs)
            return True

        request, calls = self._route(lose)
        self.assertEqual(request(req)["receipt"], rejected)
        self.assertEqual(calls, ["directory", "followControl", "directory", "receipt"])
        self.s = Store(self.s.root)
        self.net, self.neg = Network(self.s), set()
        self.send(dict(version=1, operation="offers"))
        self.assertEqual(self._resume_receipt(req), rejected)
        # Bypass the local sent ledger: a different client resends the actual command.
        replay = self.send(envelope(req, "deviceTask"))
        self.assertEqual(decode(payload(replay["remotePayload"])),
                         dict(version=2, operation="followControl", receipt=rejected))
        for change in (dict(revision=3), dict(action="stop"), dict(planID=uid())):
            with self.assertRaisesRegex(Reject, "conflict"):
                self.net.tasks.handle(A, dict(req, **change))
        self.assertEqual(self._plan_row(), old)
        self.assertFalse(self.run_one())
        self.assertEqual(self._resume_receipt(req), rejected)
        plan = self._wire_status()["plan"]
        self.assertEqual((plan["state"], plan["revision"]), ("paused", 2))
        fresh = dict(req, operationID=uid())
        accepted = self.net.tasks.handle(A, fresh)["receipt"]
        self.assertEqual(accepted["state"], "accepted")
        self.assertEqual(self._resume_receipt(req), rejected)
        self.assertEqual(self._resume_receipt(fresh), accepted)
        self.assertTrue(self.run_one())
        self.assertFalse(self.run_one())
        self.docs.rename(held)
        self.assertEqual(self.net.tasks.handle(A, fresh)["receipt"], accepted)

    def test_resume_child_denial_before_stop(self):
        req = self._paused_resume()
        held = self.root / "held"
        self.docs.rename(held)
        self.docs.symlink_to(held, target_is_directory=True)
        before = self._plan_row()
        with self.assertRaisesRegex(Reject, "conflict"):
            self.net.tasks.handle(A, req)
        self.assertEqual(self._plan_row(), before)
        self.assertEqual(self._control("stop", 2)["receipt"]["state"], "accepted")
        stopped = self._plan_row()
        self.assertEqual(self.net.tasks.handle(A, req)["receipt"],
                         dict(operationID=req["operationID"], state="rejected"))
        self.assertEqual(self._plan_row(), stopped)
        self.assertFalse(self.run_one())

    def test_resume_stop_first_or_stale_revision_does_not_consume_id(self):
        req = self._paused_resume()
        self.docs.rename(self.root / "held")
        for revision in (1, True):
            with self.assertRaisesRegex(Reject, "conflict"):
                self.net.tasks.handle(A, dict(req, revision=revision))
            self.assertEqual(self._resume_receipt(req)["state"], "unknown")
        self._control("stop", 2)
        stopped = self._plan_row()
        with self.assertRaisesRegex(Reject, "conflict"):
            self.net.tasks.handle(A, req)
        self.assertEqual(self._resume_receipt(req)["state"], "unknown")
        self.assertEqual(self._plan_row(), stopped)

    def test_resume_commit_failure_never_reports_durable_rejection(self):
        import sqlite3

        req = self._paused_resume()
        self.docs.rename(self.root / "held")
        old = self._plan_row()
        connect = sqlite3.connect

        class FailCommit(sqlite3.Connection):
            def commit(db):
                if db.execute("SELECT 1 FROM receipts WHERE peer=? AND id=?",
                              (A, req["operationID"])).fetchone():
                    raise sqlite3.OperationalError("synthetic commit refusal")
                return super().commit()

        with patch("store.sqlite3.connect", side_effect=lambda *a, **k: connect(*a, **k, factory=FailCommit)):
            with self.assertRaisesRegex(sqlite3.OperationalError, "synthetic commit refusal"):
                self.send(envelope(req, "deviceTask"))
        self.assertEqual(self._resume_receipt(req), dict(operationID=req["operationID"], state="unknown"))
        self.assertEqual(self._plan_row(), old)
        self.assertFalse(self.run_one())

    def test_resume_no_denial_on_authority_loss_or_uncertain_io(self):
        req = self._paused_resume()
        self.docs.rename(self.root / "held")
        prior = self._plan_row()
        raw = encode(envelope(req, "deviceTask"))
        for epoch in (None, uid()):
            self.assertEqual(decode(self.net.reply(A, raw, self.neg, connection_epoch=epoch)),
                             dict(version=1, failure="notShared"))
        with patch("quote.identity", side_effect=OSError(5, "I/O", "notes")):
            self.assertEqual(self.send(envelope(req, "deviceTask")), dict(version=1, failure="unavailable"))
        self.assertEqual(self._resume_receipt(req)["state"], "unknown")
        self.assertEqual(self._plan_row(), prior)

        # The root changes between an uncommitted INSERT and final grant validation.
        held = self.root.with_name("former")
        access = self.s.access

        def rotate(db, *args, **kwargs):
            if db.execute("SELECT 1 FROM receipts WHERE peer=? AND id=?",
                          (A, req["operationID"])).fetchone():
                self.root.rename(held)
                self.root.mkdir()
            return access(db, *args, **kwargs)

        with patch.object(self.s, "access", side_effect=rotate):
            self.assertEqual(self.send(envelope(req, "deviceTask")), dict(version=1, failure="notShared"))
        self.root.rmdir()
        held.rename(self.root)
        self.assertEqual(self._resume_receipt(req)["state"], "unknown")
        self.assertEqual(self._plan_row(), prior)
        with self.s.tx() as db:
            self.s.revoke(db, A, self.project)
        self.assertEqual(self.send(envelope(req, "deviceTask")), dict(version=1, failure="notShared"))
        with self.assertRaisesRegex(Reject, "notShared"):
            self._resume_receipt(req)
        with self.s.tx() as db:
            self.assertIsNone(db.execute("SELECT 1 FROM receipts WHERE peer=? AND id=?",
                                         (A, req["operationID"])).fetchone())

    def test_resume_regrant_cannot_reveal_old_denial(self):
        req = self._paused_resume()
        self.docs.rename(self.root / "held")
        self.assertEqual(self.send(envelope(req, "deviceTask")), dict(version=1, failure="conflict"))
        self.assertEqual(self._resume_receipt(req)["state"], "rejected")
        with self.s.tx() as db:
            gid = self.s.grant(db, A, self.project, "Lab", self.root, True, False)
        query = dict(version=2, operation="receipt", projectID=self.project,
                     grantID=self.grant, operationID=req["operationID"])
        for frame in (req, query, dict(req, grantID=gid), dict(query, grantID=gid)):
            self.assertEqual(self.send(envelope(frame, "deviceTask")), dict(version=1, failure="notShared"))


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
