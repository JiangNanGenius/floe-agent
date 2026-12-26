#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native project follow-ups. Real grants, socket, SQLite and worker with an offline engine."""
from pathlib import Path
import runpy
from types import SimpleNamespace as NS
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-unsent-drafts.py")))
import attachment_selection as selection
import desktop
import desktop_ops
import draft_attachment as chip
import tasks
import workbench as wb
from store import Reject, Store, uid


class Follow(unittest.TestCase):
    fixture = base["base"]["Move"]
    native, row, create = fixture.native, fixture.row, fixture.create

    def setUp(self):
        base["Drafts"].setUp(self)
        self.first = self.create(self.grant)
        self.t = self.read(self.first["id"])
        self.old = self.draft()
        self.index = self.grant, "", self.identity(), {"read.txt": self.first_file["version"]}

    def read(self, cid):
        return self.native(action="compose", mode="read", task=cid)

    def identity(self):
        st = self.root.stat()
        return st.st_dev, st.st_ino

    def draft(self):
        return wb.draft(self.store, self.grant, self.t["id"])

    def add(self):
        values = dict(self.old, content="复核资料", cursor=3, anchor=1)
        return selection.commit(self.store.root, self.grant, values, self.index, [self.first_file])

    def request(self, saved):
        return dict(action="compose", mode="follow", task=self.t["id"], projectID=self.grant,
                    run=self.t["run"], text=saved["content"], operationID=saved["operationID"],
                    draftRevision=saved["revision"], files=saved["files"])

    def test_native_picker_and_older_service(self):
        w = NS(task=self.t["id"], project=self.grant, snapshot=self.t, edit=self.old, closed=False,
               temp=None, goals=NS(creating=False), state=self.native(action="desktop"))
        self.assertTrue(selection.allowed(w, self.grant))
        self.assertFalse(selection.allowed(w, self.second))
        for changes in (dict(id=uid()), dict(run=uid()), dict(projectID=self.second), dict(follow=False)):
            w.snapshot = dict(self.t, **changes)
            self.assertFalse(selection.allowed(w, self.grant))
        w.snapshot = dict(self.t)
        w.snapshot.pop("canAttach", None)
        self.assertFalse(selection.allowed(w, self.grant))

    def test_reusing_message_respects_live_draft_and_direction(self):
        w = object.__new__(desktop.Window)
        w.root, w.project, w.task, w.snapshot = self.store.root, self.grant, self.t["id"], self.t
        w.edit = self.add()
        w.files, w.mode, w.task_mode = w.edit["files"], w.edit["mode"], w.edit["taskMode"]
        w.persisted_operation = w.edit["operationID"]
        w.busy = w.composing = w.draft_editor = w.saved_selection = w.home_selection = None
        w.input, w.buf, w.enable, w.queue_save = Mock(), Mock(), Mock(), Mock()
        w.input.get_editable.return_value = True
        w.buf.get_iter_at_offset.side_effect = lambda pos: pos
        w.buf.get_iter_at_mark.side_effect = lambda mark: mark
        w.contents = Mock()

        def select(cursor, anchor):
            w.buf.get_insert.return_value.get_offset.return_value = cursor
            w.buf.get_selection_bound.return_value.get_offset.return_value = anchor

        def insert(_, suffix):
            w.contents.return_value += suffix
            w.changed()

        w.buf.insert.side_effect = insert
        w.buf.select_range.side_effect = select
        for pair in ((1, 4), (4, 1), (2, 2), (5, 5)):
            w.contents.return_value = "新的🌊草稿"
            select(*pair)
            w.reuse("answer")
            self.assertTrue(w.flush())
            row = wb.draft(Store(w.root), self.grant, w.task)
            self.assertEqual(row["content"], "新的🌊草稿\nanswer")
            self.assertEqual(row["files"], [self.first_file])
            self.assertEqual((row["cursor"], row["anchor"]), (12, 12) if pair == (5, 5) else pair)
        w.composing = True
        w.reuse("ignored")
        self.assertEqual(w.contents(), row["content"])
        self.assertFalse(self.worker.next_task())

    def editing(self, task, saved):
        w = object.__new__(desktop.Window)
        w.root, w.project, w.task, w.snapshot = self.store.root, self.grant, task["id"], task
        w.draft_source = w.draft_owner(self.store)
        w.edit, w.banner = saved, Mock()
        w.persisted_operation = w.edit["operationID"]
        w.files, w.mode, w.task_mode = w.edit["files"].copy(), w.edit["mode"], w.edit["taskMode"]
        w.generation = 1
        w.saved_selection = w.home_selection = None
        w.async_call, w.render, w.sidebar, w.refresh = Mock(), Mock(), Mock(), Mock()
        w.enable, w.queue_save, w.buf = Mock(), Mock(), Mock()
        w.buf.get_iter_at_mark.side_effect = lambda mark: mark
        w.buf.get_insert.return_value.get_offset.return_value = 1
        w.buf.get_selection_bound.return_value.get_offset.return_value = 4
        w.contents = Mock(return_value="未发送的后续草稿")
        return w

    def test_typing_during_follow_saves_only_on_acknowledged_turn(self):
        w = self.editing(self.t, self.add())
        request = self.request(w.edit)
        w.mutate(lambda: self.native(**request), request)
        work, finish = w.async_call.call_args.args
        child = work()
        w.changed()
        finish(child)
        self.assertEqual((w.task, w.edit["task"], w.edit["run"]), (child["id"], child["id"], child["run"]))
        self.assertEqual(w.draft_owner(self.store), w.draft_source)
        self.assertFalse(self.draft()["content"])
        saved = wb.draft(Store(w.root), self.grant, child["id"])
        self.assertEqual((saved["content"], saved["cursor"], saved["anchor"]), (w.contents(), 1, 4))
        self.assertFalse(saved["files"])
        self.assertEqual(child["attachments"], [self.first_file])
        self.assertEqual(self.native(**request)["id"], child["id"])
        self.assertEqual(wb.draft(self.store, self.grant, child["id"]), saved)

    def queued_receipt(self):
        task = self.native(action="compose", mode="start", projectID=self.grant,
                           operationID=uid(), text="start", files=[])
        old = task["id"]
        blank = wb.draft(self.store, self.grant, old)
        saved = wb.draft(self.store, self.grant, old, dict(blank, content="原始文字", cursor=4))
        w = self.editing(task, saved)
        request = dict(action="compose", mode="enqueue", projectID=self.grant, task=old,
                       run=task["run"], text=saved["content"], operationID=saved["operationID"])
        w.mutate(lambda: self.native(**request), request)
        work, finish = w.async_call.call_args.args
        receipt = work()
        w.changed()
        w.contents.return_value = saved["content"]
        w.changed()
        self.assertNotEqual(w.edit["operationID"], request["operationID"])
        self.assertTrue(self.worker.next_task())
        self.assertTrue(self.worker.next_task())
        self.assertFalse(self.worker.next_task())
        return w, receipt["backlog"][0]["id"], lambda: finish(receipt)

    def test_queue_delivered_before_receipt_preserves_retyped_draft(self):
        w, head, finish = self.queued_receipt()
        finish()
        self.assertFalse(wb.draft(self.store, self.grant, w.task)["content"])
        current = wb.draft(Store(w.root), self.grant, head)
        self.assertEqual((current["content"], current["cursor"], current["anchor"]), ("原始文字", 1, 4))
        self.assertEqual(current["operationID"], w.edit["operationID"])

    @patch.object(desktop, "zh", False, create=True)
    def test_late_queue_receipt_never_falls_back_to_previous_turn(self):
        w, head, finish = self.queued_receipt()
        blank = wb.draft(self.store, self.grant, head)
        peer = wb.draft(self.store, self.grant, head, dict(blank, content="peer"))
        finish()
        self.assertFalse(w.flush())
        w.snapshot = self.read(w.task)
        self.assertFalse(w.flush())
        self.assertFalse(wb.draft(self.store, self.grant, w.task)["content"])
        self.assertEqual(wb.draft(self.store, self.grant, head), peer)
        self.assertEqual(w.contents(), "原始文字")

    def test_draft_restart_delivery_and_replay(self):
        saved = self.add()
        self.assertEqual(saved["files"], [self.first_file])
        self.assertEqual((saved["cursor"], saved["anchor"]), (3, 1))
        self.assertEqual(saved, wb.draft(Store(self.store.root), self.grant, self.t["id"]))
        self.assertEqual(wb.draft(self.store, None, None), self.home)
        self.assertEqual(wb.draft(self.store, self.second, None)["files"], [])
        req = self.request(saved)
        turn = self.native(**req)
        self.assertEqual(turn["previousTask"], self.t["id"])
        self.assertEqual(turn["attachments"], [self.first_file])
        self.assertEqual(turn["prompt"], "复核资料")
        self.assertEqual(turn["thread"], self.t["thread"])
        self.assertEqual(self.draft()["files"], [])
        self.assertEqual(self.read(self.t["id"])["attachments"], [])
        self.assertEqual(self.native(**req)["id"], turn["id"])
        self.assertIn("failure", self.native(**dict(req, files=[])))
        with self.store.tx() as db:
            child = wb.get_task(self.store, db, turn["id"])
            self.assertEqual(child["nativeInput"], wb.input_stamp(child))
            self.assertNotIn("local text", str(child))
        self.engine.write_text("#!/usr/bin/env python3\n" + base["base"]["ENGINE"].replace(
            'event("delta",text=mode+', 'assert "local text" in prompt and "复核资料" in prompt\nevent("delta",text=mode+'))
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(turn["id"])["status"], "completed")
        self.assertFalse(self.worker.next_task())
        self.assertEqual(self.native(**req)["id"], turn["id"])

    def test_changed_reference_can_be_removed_but_never_sent(self):
        saved = self.add()
        req = self.request(saved)
        (self.root / "read.txt").write_text("local text")
        self.assertIn("failure", self.native(**req))
        self.assertFalse(self.worker.next_task())
        self.assertEqual(self.draft(), saved)
        removed = chip.remove(self.store.root, self.grant, saved, 0, self.first_file)
        self.assertFalse(removed["files"])
        self.assertEqual(removed["content"], saved["content"])
        self.assertIn("failure", self.native(**req))
        self.assertEqual(self.draft(), removed)

    def test_ignore_forged_draft_and_replaced_grant(self):
        saved = self.add()
        req = self.request(saved)
        for changes in (dict(files=[]), dict(projectID=self.second), dict(files=[self.second_file]),
                        dict(draftRevision=uid()), dict(operationID=uid()), dict(run=uid()),
                        dict(text="different"), dict(mode="enqueue"), dict(mode="guide")):
            self.assertIn("failure", self.native(**dict(req, **changes)))
        self.assertEqual(self.draft(), saved)
        self.root.rename(self.base / "saved")
        self.root.mkdir()
        (self.root / "read.txt").write_text("local text")
        self.assertIn("failure", self.native(**req))
        self.assertFalse(self.worker.next_task())

    def test_stale_window_and_wrong_project(self):
        old = self.old
        saved = self.add()
        with self.assertRaises(Reject):
            self.add()
        with self.assertRaises(Reject):
            selection.commit(self.store.root, self.second, old, self.index, [self.second_file])
        self.assertEqual(chip.original(self.store.root, self.grant, saved["revision"], 0, self.first_file,
                                       "read", lambda: True, task=saved["task"], run=saved["run"]), "local text")
        with self.assertRaises(Reject):
            chip.original(self.store.root, self.grant, saved["revision"], 0, self.first_file,
                          "read", lambda: True, task=saved["task"], run=uid())
        self.assertEqual(self.draft(), saved)
        self.assertNotIn("local text", str(saved))


    def test_native_agent_rechecks_version_after_submission(self):
        saved = self.add()
        turn = self.native(**self.request(saved))
        (self.root / "read.txt").write_text("new version")
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(turn["id"])["status"], "failed")
        self.assertFalse(self.worker.next_task())

    def test_new_nested_grant_after_submission_prevents_access(self):
        folder = self.root / "receipts"
        folder.mkdir()
        (folder / "quote.txt").write_text("private item")
        with self.store.tx() as db:
            meta, _ = desktop_ops.read_attachment(desktop_ops.binding(self.store, db, self.grant), "receipts/quote.txt")
        st = folder.stat()
        index = self.grant, "receipts", (st.st_dev, st.st_ino), {meta["path"]: meta["version"]}
        saved = selection.commit(self.store.root, self.grant, dict(self.old, content="draft"), index, [meta])
        turn = self.native(**self.request(saved))
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Lab", folder, True, False, workbench=True)
        picker = dict(action="compose", projectID=self.grant)
        entries = self.native(**picker, mode="browse", folder="")["entries"]
        self.assertNotIn("receipts", [e["name"] for e in entries])
        self.assertIn("failure", self.native(**picker, mode="browse", folder="receipts"))
        self.assertIn("failure", self.native(**picker, mode="attach", path=meta["path"]))
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(turn["id"])["status"], "failed")

    def test_attachments_not_inherited_by_later_follow_or_dropped_from_same_operation(self):
        saved = self.add()
        req = self.request(saved)
        text_only = {k:v for k,v in req.items() if k not in ("files", "draftRevision")}
        self.assertIn("failure", self.native(**text_only))
        self.assertEqual(saved, self.draft())
        self.assertFalse(self.worker.next_task())
        turn = self.native(**req)
        self.assertTrue(self.worker.next_task())
        next_req = dict(text_only, operationID=uid(), task=turn["id"], run=turn["run"], text="Another turn")
        fresh = self.native(**next_req)
        self.assertEqual(fresh["attachments"], [])
        with self.store.tx() as db:
            row = wb.get_task(self.store, db, fresh["id"])
            self.assertNotIn("local text", str(desktop_ops.messages(db, row)))
        self.assertEqual(self.read(turn["id"])["attachments"], [self.first_file])

    def test_same_name_second_grant_and_per_task_isolation(self):
        saved = self.add()
        for pid in (self.grant, self.second, None):
            other = self.create(pid, prompt="Another task")
            self.assertFalse(wb.draft(self.store, pid, other["id"])["files"])
            second = self.read(other["id"])
            if pid is None:
                self.assertFalse(second.get("canAttach"))
            req = dict(self.request(saved), task=second["id"], run=second["run"], projectID=pid)
            self.assertIn("failure", self.native(**req))
        self.assertEqual(saved, self.draft())

    def test_old_run_and_revoked_project_cannot_restore(self):
        saved = self.add()
        with self.store.tx() as db:
            row = wb.get_task(self.store, db, self.t["id"])
            row["run"] = uid()
            tasks.save(db, row)
        self.assertIn("failure", self.native(**dict(self.request(saved), run=row["run"])))
        self.assertEqual(self.draft(), saved)
        with self.store.tx() as db:
            fresh = self.store.grant(db, "workbench", self.project, "Lab", self.root, True, False, workbench=True)
        for grant in (self.grant, fresh):
            self.assertIn("failure", self.native(**dict(self.request(saved), projectID=grant)))
        self.assertFalse(self.worker.next_task())

    def test_only_native_local_owner_and_current_turn(self):
        with self.store.tx() as db:
            row = wb.get_task(self.store, db, self.t["id"])
            self.assertTrue(wb.accepts_files(db, row))
            for attr in (dict(webOrigin="old"), dict(sourcePlan=uid()), dict(source="remote"),
                         dict(goalLocal=True), dict(peer="device"), dict(localOnly=False),
                         dict(phase="running"), dict(nextTask=uid()), dict(backlog=[{}])):
                self.assertFalse(wb.accepts_files(db, dict(row, **attr)))


if __name__ == "__main__":
    unittest.main()
