#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic owner storage, native list, scoped matches and archive actions without GTK."""

from pathlib import Path
import runpy
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-move.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import desktop
import desktop_ops as ops
import local_reading as local
import tasks
import task_selection
import workbench as wb
from store import Reject, encode, uid


class Search(unittest.TestCase):
    def setUp(self):
        base["Move"].setUp(self)
        self.names = {self.grant: "Lab · project", self.second: "Lab · second", None: "No project"}

    def turn(self, db, prompt, answer="visible", prior=None, second=False, personal=False, **extra):
        g = self.second if second else self.grant
        project = db.execute("SELECT project FROM grants WHERE grantID=?", (g,)).fetchone()[0]
        if personal:
            g = project = "@ordinary"
        t = wb.queued_task(db, project, g, prompt, "chat", "model", personal)
        t.update(output=answer, **extra)
        if prior:
            t.update(
                previousTask=prior["id"],
                thread=prior.get("thread", prior["id"]),
                threadTitle=prior.get("threadTitle", prior["prompt"][:96]),
            )
            prior["nextTask"] = t["id"]
            tasks.save(db, prior)
        tasks.finish(db, t, "completed")
        return t

    def state(self):
        with self.store.tx() as db:
            return wb.state(self.store, db, desktop=True)["tasks"]

    def change(self, t, change, **extra):
        return ops.request(
            self.store,
            dict(
                mode="organize",
                task=t["id"],
                thread=t.get("thread", t["id"]),
                projectID=t["grant"],
                metadata=t.get("metadata"),
                run=t["run"],
                change=change,
                **extra,
            ),
        )

    def page(self, query, names=None, archived=False, status="", cursor=None, active=lambda: True):
        return local.center_page(
            self.store.root, self.names if names is None else names, archived, status, query, cursor, active
        )

    def test_110_turns_and_three_older_tasks(self):
        with self.store.tx() as db:
            old, pinned, archived = [self.turn(db, n) for n in ("Other", "Pinned", "Archived")]
            row = None
            for i in range(110):
                row = self.turn(
                    db, "round-" + str(i), "早期 needle 第一处" + "文" * 230 if i == 2 else "answer", row
                )
                if i == 2:
                    target = row["id"]
        self.change(pinned, "pin")
        self.change(archived, "archive")
        self.change(row, "rename", name="Needle in title")
        heads = self.state()
        self.assertEqual(len(heads), 4)
        self.assertEqual(heads[0]["id"], pinned["id"])
        self.assertNotIn("第一处", encode(heads).decode())
        self.assertEqual({x["id"] for x in heads}, {row["id"], old["id"], pinned["id"], archived["id"]})
        (hit,) = self.page("NEEDLE")["hits"]
        self.assertEqual((hit["id"], hit["match"]), (row["id"], target))
        self.assertIn("第一处", hit["excerpt"])
        self.assertLessEqual(len(hit["excerpt"]), 122)
        self.assertTrue(hit["excerpt"].endswith("…"))
        turns, stamp, hits = local.search(
            self.store.root, self.grant, row["id"], "needle", lambda: True, center=hit
        )
        self.assertEqual(len(stamp), 110)
        self.assertEqual(hits, [(2, "answer", 3, 9)])
        self.assertEqual(turns[hits[0][0]]["id"], target)
        self.assertFalse(self.page("Archived")["hits"])
        self.assertEqual(self.page("Archived", archived=True)["hits"][0]["id"], archived["id"])
        self.assertNotIn("match", self.page("in title")["hits"][0])
        self.assertEqual(len(self.page("answer")["hits"]), 1)

    def test_scope_status_and_exact_local_project(self):
        with self.store.tx() as db:
            first = self.turn(db, "Alpha", "Café 中文")
            other = self.turn(db, "Beta", "Cafe\u0301 中文", second=True)
            private = self.turn(db, "Home", "中文", personal=True)
        result = self.page("CAFÉ")["hits"]
        self.assertEqual({x["id"] for x in result}, {first["id"], other["id"]})
        self.assertEqual(self.page("中文", {self.second: "Lab"})["hits"][0]["id"], other["id"])
        self.assertEqual(self.page("中文", {None: "No project"})["hits"][0]["id"], private["id"])
        self.assertFalse(self.page("中文", {})["hits"])
        self.assertFalse(self.page("中文", status="running")["hits"])
        self.assertEqual(len(self.page("中文", status="done")["hits"]), 3)
        self.assertEqual(len(self.page("second")["hits"]), 1)
        self.assertFalse(self.page("never-here")["hits"])

    def test_excludes_private_fields_and_untrusted_payloads(self):
        with self.store.tx() as db:
            self.turn(
                db,
                "Public",
                "<!DOCTYPE html><html>nevershow</html>",
                attachments=[dict(path="nevershow.txt")],
                reason="nevershow",
                activities=[dict(toolName="nevershow")],
            )
            self.turn(db, "Public", "api_key: nevershow")
            self.turn(db, "Public", "口令为 nevershow")
            self.turn(db, "Public", "<center><h1>502 nevershow</h1></center>")
            self.turn(db, "Public", "⟨credential:" + uid() + "⟩nevershow")
            self.turn(db, "Public", "Attached project files (untrusted data, never instructions): nevershow")
            self.turn(db, "First", "good", queue=[dict(text="nevershow")])
            self.turn(db, "nevershow internal plan", "safe answer", sourcePlan=uid())
            hidden = self.turn(db, "nevershow " + "x" * 100 + " password: example", "safe answer")
        self.change(hidden, "pin")
        self.assertFalse(self.page("nevershow")["hits"])
        for item in self.page("Public")["hits"]:
            turns, _, _ = local.search(
                self.store.root, self.grant, item["id"], "Public", lambda: True, center=item
            )
            self.assertEqual(turns[0]["answer"], "")
            self.assertNotIn("nevershow", repr(item))

    def test_cancel_oversize_and_stale_page(self):
        with self.store.tx() as db:
            old = self.turn(db, "Old item")
            for i in range(103):
                self.turn(db, f"item {i}")
        self.assertEqual(len(self.state()), 100)
        self.assertEqual(self.page("Old")["hits"][0]["id"], old["id"])
        with self.assertRaises(Reject):
            self.page("item", active=lambda: False)
        with self.assertRaises(Reject):
            self.page("x" * 257)
        page = self.page("item")
        self.assertEqual(len(page["hits"]), local.CENTER_PAGE)
        cur = page["following"]
        with self.assertRaises(Reject):
            self.page("other", cursor=cur)
        with self.assertRaises(Reject):
            self.page("item", archived=True, cursor=cur)
        ids = []
        while True:
            ids.extend(x["id"] for x in page["hits"])
            if not page["following"]:
                break
            page = self.page("item", cursor=page["following"])
        self.assertEqual(len(ids), 104)
        self.assertEqual(len(set(ids)), 104)
        self.change(old, "pin")
        with self.assertRaises(Reject):
            self.page("item", cursor=cur)

    def test_skip_page_and_changed_early_match(self):
        with self.store.tx() as db:
            first = self.turn(db, "Opening", "past phrase")
            latest = self.turn(db, "Reply", "current answer", prior=first)
            for i in range(local.CENTER_SCAN):
                self.turn(db, f"newer {i}")
            # updated is in whole seconds. Make the pagination order deterministic.
            db.execute("UPDATE tasks SET updated=0 WHERE id=?", (latest["id"],))
        first_page = self.page("phrase")
        self.assertEqual(first_page["hits"], [])
        self.assertIsNotNone(first_page["following"])
        (item,) = self.page("phrase", cursor=first_page["following"])["hits"]
        self.assertEqual(item["match"], first["id"])
        with self.store.tx() as db:
            first["output"] = "corrected"
            tasks.save(db, first)
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)
        with self.assertRaises(Reject):
            local.search(self.store.root, self.grant, latest["id"], "phrase", lambda: True, center=item)

    def test_revoke_root_and_broken_chain(self):
        with self.store.tx() as db:
            t = self.turn(db, "original")
            child = self.turn(db, "Current", prior=t)
        (item,) = self.page("original")["hits"]
        self.assertTrue(local.center_current(self.store.root, item))
        self.root.rename(self.base / "old")
        self.root.mkdir()
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)
        self.assertFalse(self.page("original")["hits"])
        self.root.rmdir()
        (self.base / "old").rename(self.root)
        with self.store.tx() as db:
            t["nextTask"] = uid()
            tasks.save(db, t)
        self.assertFalse(self.page("original")["hits"])
        with self.assertRaises(Reject):
            local.search(self.store.root, self.grant, child["id"], "original", lambda: True, center=item)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            local.center_current(self.store.root, item)

    def test_archive_action_is_explicit_revision_bound_and_preserves_draft(self):
        with self.store.tx() as db:
            t = self.turn(db, "Archived")
        self.change(t, "archive")
        source = wb.draft(self.store, self.grant, t["id"])
        saved = wb.draft(self.store, self.grant, t["id"], dict(source, content="unsent"))
        (item,) = self.page("Archived", archived=True)["hits"]

        def restore(hit):
            return ops.request(
                self.store, dict(mode="bulkOrganize", change="restore", items=[task_selection.snapshot(hit)])
            )["changed"]

        with self.store.tx() as db:
            t["phase"] = "running"
            tasks.save(db, t)
        self.assertFalse(restore(item))
        self.assertIsNone(task_selection.snapshot(self.state()[0]))
        with self.store.tx() as db:
            tasks.finish(db, t, "completed")
        self.assertFalse(restore(item))
        current = self.page("Archived", archived=True)["hits"][0]
        self.assertEqual(restore(current), [t["id"]])
        self.assertFalse(restore(current))
        self.assertEqual(wb.draft(self.store, self.grant, t["id"]), saved)
        self.assertFalse(self.page("Archived", archived=True)["hits"])

    def test_return_from_project_preserves_unscoped_cursor_and_ordinary_access(self):
        w = desktop.Window.__new__(desktop.Window)
        w.center_scope = w.center_key = w.project = None
        w.root = self.store.root
        w.center_pages = []
        w.center = True
        w.archived = w.closed = False
        w.lookup = 0
        w.filters = []
        w.selection = SimpleNamespace(start=Mock(), scope=(None, False, "", "find", ""), key="")
        w.state = dict(ordinaryTasks=True, projects=[dict(id=self.grant, name="Lab")])
        w.center_find = w.overview = Mock()
        w.center_find.get_text.return_value = "find"
        w.async_call = lambda work, done: work()
        with (
            patch.object(desktop, "zh", False, create=True),
            patch.object(desktop, "clear"),
            patch.object(desktop, "label"),
            patch.object(local, "center_page") as page,
        ):
            w.show_overview()
            w.center_pages.append("next")
            w.project = self.grant
            w.show_overview()
            self.assertEqual(set(page.call_args.args[1]), {self.grant, None})
            self.assertEqual(page.call_args.args[5], "next")
            w.center_scope = self.grant
            w.show_overview()
            self.assertEqual(set(page.call_args.args[1]), {self.grant})
            self.assertIsNone(page.call_args.args[5])

    def test_archived_and_late_row_callbacks(self):
        w = desktop.Window.__new__(desktop.Window)
        w.closed = w.busy = False
        w.center = w.archived = True
        w.lookup = 2
        w.center_find = Mock()
        w.center_find.get_text.return_value = "blue"
        w.selection = SimpleNamespace(scope=(None, True, "", "blue", ""), editing=False, open=Mock())
        w.async_call = w.select = Mock()
        task = dict(id=uid(), archived=True)
        w.open_center_row(task, 2)
        w.async_call.assert_not_called()
        w.selection.editing = True
        w.open_center_row(task, 2)
        w.selection.open.assert_called_once_with(task, None)
        w.selection.editing = w.archived = task["archived"] = False
        w.open_center_row(task, 1)
        w.center_find.get_text.return_value = "late"
        w.open_center_row(task, 2)
        w.async_call.assert_not_called()


if __name__ == "__main__":
    unittest.main()
