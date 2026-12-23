#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real local grants and documents, fake GTK and Gio. Never launch an application."""

import os
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import Mock

base = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(base / "Desktop"), str(base / "Device")]
from store import Store, Reject, uid
from local_reading import read_document
import library_panel
import workspace_reveal as reveal


class Reveal(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.root = self.home / "state"
        self.store = Store(self.root, init=True)
        self.folder = self.home / "测试 A+#%"
        self.path = "子目录 ?#%/样本.txt"
        self.file = self.folder / self.path
        self.file.parent.mkdir(parents=True)
        self.file.write_text("QA", encoding="utf8")
        self.project = uid()
        with self.store.tx() as db:
            self.store.update(db, executor=True)
            self.pid = self.store.grant(db, "workbench", self.project, "Test", self.folder, True, False, workbench=True)
        self.row = dict(id=self.pid, folder=str(self.folder), files=True, name="Test")
        self.stamp = self.preview(self.path)
        self.sent = []

    def preview(self, path):
        return read_document(self.root, self.pid, path, lambda: True)["stamp"]

    def dispatch(self, path=None, stamp=None, active=lambda: True, row=None):
        row = row or self.row
        reveal._dispatch(self.root, row["id"], row["folder"], path, stamp, active, self.sent.append)

    def refused(self, *args, **kwargs):
        with self.assertRaises((Reject, OSError, ValueError)):
            self.dispatch(*args, **kwargs)
        self.assertEqual(self.sent, [])

    def revoke(self):
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.pid,))

    def test_local_only_and_encoding(self):
        self.dispatch()
        self.dispatch(self.path, self.stamp)
        leaf = "example.desktop"
        (self.folder / leaf).write_text("QA")
        self.dispatch(leaf, self.preview(leaf))
        self.assertEqual(self.sent, [self.folder.as_uri(), self.file.parent.as_uri(), self.folder.as_uri()])
        for uri in self.sent:
            self.assertTrue(uri.startswith("file:///"))
            self.assertNotIn("?", uri)
            self.assertNotIn("#", uri)
            self.assertNotIn(" ", uri)
        self.assertEqual(self.file.read_text(), "QA")

    def test_untrusted_inputs(self):
        for value in ("https://invalid.example/", "file:///tmp", "//host/share", "..", str(self.home)):
            self.refused(row=dict(self.row, folder=value))
        for value in ("", "../a", "x/../a", ".git/config", ".env", "x//a", "/a", "file://host/a",
                      "https://invalid.example/a", "a\\b", "a\nb", str(self.file), "a\0b"):
            self.refused(value, self.stamp)
        self.refused(self.path, None)
        self.refused(None, self.stamp)
        self.refused(row=dict(self.row, id=uid()))

    def test_revocation_and_regrant(self):
        self.revoke()
        self.refused()
        self.refused(self.path, self.stamp)
        with self.store.tx() as db:
            other = self.store.grant(db, "workbench", self.project, "Test", self.folder, True, False, workbench=True)
        self.assertNotEqual(other, self.pid)
        self.refused()

    def test_file_grant_and_executor(self):
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=0")
        self.refused()
        self.refused(self.path, self.stamp)
        with self.store.tx() as db:
            db.execute("UPDATE grants SET files=1")
            self.store.update(db, executor=False)
        self.refused()
        self.refused(self.path, self.stamp)

    def test_changed_root(self):
        self.folder.rename(self.home / "old")
        self.folder.mkdir()
        self.refused()
        self.refused(self.path, self.stamp)
        self.folder.rmdir()
        self.folder.symlink_to(self.home / "old", target_is_directory=True)
        self.refused()

    def test_nested_grant(self):
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Other", self.file.parent, True, False, workbench=True)
        self.refused(self.path, self.stamp)

    def test_replaced_document(self):
        self.file.write_text("changed")
        self.refused(self.path, self.stamp)
        self.file.unlink()
        self.refused(self.path, self.stamp)
        self.file.symlink_to(self.home / "missing")
        self.refused(self.path, self.stamp)

    def test_hardlink_and_parent_link(self):
        os.link(self.file, self.home / "second")
        self.refused(self.path, self.stamp)
        (self.home / "second").unlink()
        self.file.parent.rename(self.home / "renamed")
        self.file.parent.symlink_to(self.home / "renamed", target_is_directory=True)
        self.refused(self.path, self.stamp)

    def test_changed_between_body_and_handoff(self):
        def swap():
            self.file.parent.rename(self.home / "held")
            self.file.parent.mkdir()
            self.file.write_text("QA")
            return True
        calls = iter((lambda: True, swap, lambda: True))
        self.refused(self.path, self.stamp, active=lambda: next(calls)())

    def test_cancelled_before_handoff(self):
        for phase in (1, 2, 3):
            answers = iter([True] * (phase - 1) + [False])
            self.refused(self.path, self.stamp, active=lambda: next(answers))


class FakeCancel:
    def __init__(self):
        self.stopped = False

    def cancel(self):
        self.stopped = True

    def is_cancelled(self):
        return self.stopped


class Controls(unittest.TestCase):
    setUp = Reveal.setUp
    preview = Reveal.preview
    revoke = Reveal.revoke

    def harness(self, language="zh"):
        self.buttons = {}
        self.queue = []
        self.idle = []
        self.requests = []
        self.labels = []
        self.manager = Mock()
        self.manager.launch_uris_async.side_effect = lambda *args: self.requests.append(args)
        self.manager.launch_uris_finish.return_value = True
        self.ui = ui = Mock()
        ui.zh = language == "zh"
        ui.tr = lambda en, zh: zh if ui.zh else en
        ui.gio.Cancellable = FakeCancel
        ui.gio.AppInfo.get_default_for_type.return_value = self.manager
        ui.glib.Error = type("FakeError", (Exception,), {})
        ui.glib.idle_add.side_effect = lambda fn, *args: self.idle.append(lambda: fn(*args))
        def button(name, fn, *args, **kwargs):
            item = self.buttons[name] = Mock()
            item.click = fn
            item.get_mapped.return_value = True
            item.connect.side_effect = lambda event, cb: setattr(item, event, cb)
            return item
        def label(*args, **kwargs):
            self.labels.append(Mock())
            return self.labels[-1]
        ui.button.side_effect = button
        ui.label.side_effect = label
        w = self.w = Mock()
        w.root = self.root
        w.project_name.side_effect = lambda project: project["name"]
        w.closed = w.busy = w.center = w.inspector_open = False
        w.edit = w.task = w.temp = None
        w.project = self.pid
        w.generation = 5
        w.page = "files"
        w.state = {"projects": [self.row]}
        w.async_call.side_effect = lambda job, done: self.queue.append((job, done))
        self.dialog = Mock()
        w.modal.return_value = self.dialog, Mock()
        self.library = library_panel.Library(w, ui)
        self.browser = library_panel.Files(w, ui)
        self.browser.projects = self.browser.permitted()

    def run_job(self):
        job, done = self.queue.pop(0)
        done(job())

    def job_done(self, pool):
        job, done = self.queue.pop(0)
        done(pool.submit(job).result(timeout=6))

    def complete(self, n=0):
        self.requests[n][3](self.manager, object())
        self.idle.pop(0)()

    def test_menu_success_single_dispatch(self):
        self.harness()
        self.library.menu(project=self.row)
        self.assertIn("浏览文件", self.buttons)
        item = self.buttons["在文件管理器中打开"]
        item.click()
        item.click()
        self.assertEqual(len(self.queue), 1)
        self.run_job()
        self.ui.gio.AppInfo.get_default_for_type.assert_called_once_with("inode/directory", False)
        self.assertEqual(self.requests[0][0], [self.folder.as_uri()])
        self.dialog.close.assert_not_called()
        self.complete()
        self.dialog.close.assert_called_once_with()
        self.w.select.assert_not_called()
        self.w.call.assert_not_called()

    def test_text_only_project(self):
        self.harness()
        self.library.menu(project=dict(self.row, files=False))
        self.assertNotIn("在文件管理器中打开", self.buttons)
        self.assertIn("新建任务", self.buttons)
        self.assertEqual(self.queue, [])

    def test_space_and_inspector(self):
        for fixed in (False, True):
            self.harness("en")
            self.browser.fixed = self.w.inspector_open = fixed
            if fixed:
                self.w.page = "task"
            self.browser.open(self.pid, file=self.path)
            self.run_job()
            self.buttons["Show Containing Folder"].click()
            self.run_job()
            self.assertEqual(self.requests[0][0], [self.file.parent.as_uri()])
            self.complete()
            self.dialog.close.assert_not_called()
            self.assertEqual(self.w.page, "task" if fixed else "files")

    def test_stale_before_worker(self):
        for reason in ("unmap", "generation", "window", "history", "preview", "file", "grant"):
            self.harness()
            self.browser.open(self.pid, file=self.path)
            self.run_job()
            button = self.buttons["显示所在文件夹"]
            button.click()
            if reason == "unmap":
                button.unmap()
            elif reason == "grant":
                self.revoke()
            elif reason == "generation":
                self.w.generation += 1
            elif reason == "window":
                self.w.closed = True
            elif reason == "history":
                self.w.task = uid()
            elif reason == "preview":
                self.browser.reset()
            else:
                self.file.write_text("new")
            self.run_job()
            self.assertFalse(self.requests, reason)
            if reason == "grant":
                self.assertTrue(any(l.set_text.call_args and "授权" in l.set_text.call_args[0][0] for l in self.labels))

    def test_late_completion_cannot_close_or_replace(self):
        self.harness()
        self.library.menu(project=self.row)
        item = self.buttons["在文件管理器中打开"]
        item.click()
        self.run_job()
        item.unmap()
        self.assertTrue(self.requests[0][2].is_cancelled())
        item.click()
        self.run_job()
        self.complete(0)
        self.dialog.close.assert_not_called()
        self.complete(1)
        self.dialog.close.assert_called_once_with()

    def test_changed_store_grant_during_lookup(self):
        self.harness()
        self.library.menu(project=self.row)
        self.buttons["在文件管理器中打开"].click()
        def lookup(*_):
            self.revoke()
            return self.manager
        self.ui.gio.AppInfo.get_default_for_type.side_effect = lookup
        with ThreadPoolExecutor(max_workers=1) as pool:
            # Run the actual work closure on a single worker, callbacks on this thread.
            self.assertEqual(len(self.queue), 1)
            self.job_done(pool)
        self.assertFalse(self.requests)
        self.dialog.close.assert_not_called()
        self.assertIn("授权", self.labels[-1].set_text.call_args[0][0])

    def test_blanked_or_failed_preview(self):
        self.harness()
        self.browser.open(self.pid, file=self.path)
        job, done = self.queue.pop(0)
        result = job()
        self.browser.reset()
        done(result)
        self.assertNotIn("显示所在文件夹", self.buttons)
        self.browser.open(self.pid, file=self.path)
        _, done = self.queue.pop(0)
        done(None)
        self.assertNotIn("显示所在文件夹", self.buttons)

    def test_unmapped_after_success_before_idle(self):
        self.harness()
        self.library.menu(project=self.row)
        item = self.buttons["在文件管理器中打开"]
        item.click()
        with ThreadPoolExecutor(max_workers=1) as pool:
            self.job_done(pool)
        self.requests[0][3](self.manager, object())
        item.unmap()
        self.idle.pop(0)()
        self.dialog.close.assert_not_called()
        self.assertTrue(self.requests[0][2].is_cancelled())

    def test_no_handler_failure_and_retry(self):
        self.harness("en")
        self.library.menu(project=self.row)
        item = self.buttons["Open in File Manager"]
        factory = self.ui.gio.AppInfo.get_default_for_type
        factory.return_value = None
        item.click()
        self.run_job()
        self.assertFalse(self.requests)
        self.dialog.close.assert_not_called()
        factory.return_value = self.manager
        self.manager.launch_uris_finish.side_effect = self.ui.glib.Error("synthetic")
        item.click()
        self.run_job()
        self.complete()
        self.dialog.close.assert_not_called()
        self.labels[-1].set_text.assert_called_with("Cannot open the file manager.")
        self.manager.launch_uris_finish.side_effect = None
        item.click()
        self.run_job()
        self.w.generation += 1
        self.complete(1)
        self.dialog.close.assert_not_called()


if __name__ == "__main__":
    if len(sys.argv) > 1 and Path(sys.argv[1]).is_dir():
        sys.argv.pop(1)
    unittest.main()
