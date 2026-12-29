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
        self.anchor = Mock()
        self.popup = ui.gtk.Popover.return_value
        self.popup.connect.side_effect = lambda event, cb: setattr(self.popup, event, cb)
        self.popup.popdown.side_effect = lambda: self.popup.closed()
        w.modal.return_value = Mock(), Mock()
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

    def test_locate_copy_while_original_is_away(self):
        """A missing original must not promote its sibling. Reload should find it again."""
        import desktop_ops
        import local_reading
        import reading_panel

        self.harness("en")
        pane, w, ui = self.browser, self.w, self.ui
        w.copy_guard, w.composing = None, False
        w.inspector.allowed.return_value = True
        w.call.side_effect = lambda **kw: desktop_ops.request(self.store, kw)
        ui.scroll.return_value.get_vadjustment.return_value.get_value.return_value = 0
        ui.gtk.SearchEntry.return_value.get_text.return_value = ""
        ui.gtk.SearchEntry.return_value.get_visible.return_value = False
        pane.insert_actions = Mock()
        folder = self.path.rpartition("/")[0]
        pane.open(self.pid, folder, self.path)
        self.run_job()
        preview = read_document(self.root, self.pid, self.path, lambda: True)
        copy = local_reading.copy_document(self.root, self.pid, self.path, preview, "copy.txt",
                                           {"text": "my draft"}, lambda: True, receipt=True)
        reading_panel.open_copy(pane, self.pid, copy)
        self.run_job()
        moved = self.file.with_name("a.txt")
        self.file.rename(moved)
        locate = self.buttons["Locate original and copy"]
        self.buttons.clear()
        locate.click()
        self.run_job()
        self.assertNotIn("Original location · a.txt", self.buttons)
        self.assertNotIn("Original location · 样本.txt", self.buttons)
        self.assertIn("Copy location · copy.txt", self.buttons)
        self.assertTrue(any(label.set_text.called and "Could not locate both files" in
                            label.set_text.call_args.args[0] for label in self.labels))
        self.file.write_bytes(b"replacement")
        reload_button = self.buttons["Reload"]
        self.buttons.clear()
        self.assertTrue(reload_button.click())
        self.run_job()
        self.assertTrue(self.buttons["Original location · 样本.txt"].click())
        ui.label.reset_mock()
        self.run_job()
        self.assertEqual(pane.file, self.path)
        self.assertTrue(any(c.args[0] == "replacement" for c in ui.label.call_args_list))
        self.assertEqual(moved.read_bytes(), b"QA")
        self.assertEqual((self.folder / copy.path).read_bytes(), b"my draft")
        self.assertEqual((self.requests, self.queue), ([], []))
        w.modal.assert_not_called()

    def test_project_menu_anchor_and_late_click(self):
        self.harness()
        self.library.menu(self.anchor, project=self.row)
        self.popup.set_parent.assert_called_once_with(self.anchor)
        self.w.modal.assert_not_called()
        self.assertEqual(list(self.buttons), ["项目任务", "浏览文件", "在文件管理器中打开", "新建任务", "重命名"])
        self.library.dismiss()
        self.w.win.get_focus.return_value.grab_focus.assert_called_once()
        self.buttons["新建任务"].click()
        self.w.recovery.new.assert_not_called()

    def test_menu_stale_after_switch_or_lost_grant(self):
        for reason in ("generation", "revoked"):
            self.harness()
            self.library.menu(self.anchor, project=self.row)
            if reason == "generation":
                self.w.generation += 1
            else:
                self.w.state["projects"].clear()
            self.buttons["新建任务"].click()
            self.w.recovery.new.assert_not_called()
            self.assertIsNone(self.library.popup)

    def test_running_menu_stays_for_tokens_only(self):
        self.harness("en")
        task = dict(title="A", id=uid(), projectID=self.pid, run=uid(), version=2,
                    canStop=True, archived=False, pinned=False, canRemove=False)
        self.w.state["tasks"] = [task]
        self.library.stop = Mock()
        self.library.menu(self.anchor, task=task)
        self.assertEqual(next(iter(self.buttons)), "Stop")
        self.assertNotIn("Archive", self.buttons)
        for key in ("Pin", "Rename"):
            self.buttons[key].set_sensitive.assert_called_with(False)
            self.buttons[key].click()
        self.w.modal.assert_not_called()
        self.assertEqual(self.queue, [])
        def holds(**change):
            return self.library.hold_rows(dict(self.w.state, tasks=[dict(task, **change)]))
        self.assertTrue(holds(version=3))
        self.assertFalse(holds(run=uid()))
        self.assertFalse(holds(canStop=False))
        self.assertFalse(self.library.hold_rows(dict(self.w.state, projects=[])))
        self.buttons["Stop"].click()
        self.buttons["Stop"].click()
        self.library.stop.assert_called_once_with(task)
        self.assertIsNone(self.library.popup)

    def test_menu_success_single_dispatch(self):
        self.harness()
        self.library.menu(self.anchor, project=self.row)
        self.assertIn("浏览文件", self.buttons)
        item = self.buttons["在文件管理器中打开"]
        item.click()
        item.click()
        self.assertEqual(len(self.queue), 1)
        self.run_job()
        self.ui.gio.AppInfo.get_default_for_type.assert_called_once_with("inode/directory", False)
        self.assertEqual(self.requests[0][0], [self.folder.as_uri()])
        self.popup.popdown.assert_not_called()
        self.complete()
        self.popup.popdown.assert_called_once_with()
        self.w.select.assert_not_called()
        self.w.call.assert_not_called()

    def test_text_only_project(self):
        self.harness()
        text_only = dict(self.row, files=False)
        self.library.menu(self.anchor, project=text_only)
        self.assertFalse(self.buttons)  # Mismatched grant snapshot.
        self.w.state["projects"] = [text_only]
        self.library.menu(self.anchor, project=text_only)
        self.assertNotIn("在文件管理器中打开", self.buttons)
        self.assertIn("新建任务", self.buttons)
        self.assertEqual(self.queue, [])

    def test_small_pdf_uses_file_row_guidance(self):
        # ASCII, one empty page. A real text read would expose obj and xref.
        data = (
            b"%PDF-1.4\n"
            b"1 0 obj\n"
            b"<< /Type /Catalog /Pages 2 0 R >>\n"
            b"endobj\n"
            b"2 0 obj\n"
            b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>\n"
            b"endobj\n"
            b"3 0 obj\n"
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 72 72] /Resources << >> >>\n"
            b"endobj\n"
            b"xref\n"
            b"0 4\n"
            b"0000000000 65535 f \n"
            b"0000000009 00000 n \n"
            b"0000000058 00000 n \n"
            b"0000000115 00000 n \n"
            b"trailer\n"
            b"<< /Size 4 /Root 1 0 R >>\n"
            b"startxref\n"
            b"201\n"
            b"%%EOF\n"
        )
        for fixed, language in ((False, "zh"), (True, "en")):
            with self.subTest(fixed=fixed):
                self.harness(language)
                self.browser.fixed = self.w.inspector_open = fixed
                self.w.page = "task" if fixed else "files"
                self.browser.owner = (self.pid, None)
                self.browser.insert_actions = Mock()
                path = "tiny.PdF"
                (self.folder / path).write_bytes(data)
                self.browser.open(self.pid, file=path)
                read, show = self.queue.pop()
                reply = read()
                self.assertEqual(reply["view"]["kind"], "text")
                self.assertIn("xref", reply["content"])
                show(reply)
                labels = [call.args[0] for call in self.ui.label.call_args_list if call.args]
                self.assertFalse(any("xref" in label or "%PDF-" in label for label in labels))
                self.assertTrue(any(self.ui.tr("Open With", "打开方式") in label for label in labels))
                self.assertNotIn(self.ui.tr("Copy", "复制"), self.buttons)
                self.assertNotIn(self.ui.tr("Edit a copy", "编辑副本"), self.buttons)
                self.assertIn(self.ui.tr("Duplicate", "制作副本"), self.buttons)
                self.browser.insert_actions.assert_not_called()
                self.w.modal.assert_not_called()
                self.ui.gio.AppInfo.get_default_for_type.assert_not_called()
                self.assertFalse(self.requests or self.queue)

    def test_pdf_guide_requires_matching_bytes_and_name(self):
        for name, raw in (("broken.pdf", b"%PDF-1.4\nxref\n"), ("text.pdf", b"plain text"),
                          ("manual.txt", b"%PDF-1.4\nxref\n%%EOF\n")):
            with self.subTest(name=name):
                self.harness("en")
                (self.folder / name).write_bytes(raw)
                self.browser.open(self.pid, file=name)
                self.run_job()
                labels = [call.args[0] for call in self.ui.label.call_args_list if call.args]
                self.assertFalse(any("Open With" in label for label in labels))
                if name.endswith(".txt"):
                    self.assertIn(raw.decode(), labels)
                    self.assertIn("Copy", self.buttons)
                else:
                    self.assertNotIn(raw.decode(), labels)
                    self.assertTrue(any(label.set_text.call_args and
                                        "Check the PDF format" in label.set_text.call_args.args[0]
                                        for label in self.labels))
                self.assertFalse(self.requests or self.queue)

    def test_unavailable_pdf_returns_to_optional_file_action(self):
        from desktop_ops import request

        # The text preview ceiling is independent of the larger file-row handoff limit.
        large = b"%PDF-1.4\n" + b" " * (128 * 1024 - 14) + b"\n%%EOF"
        self.assertEqual(len(large), 128 * 1024 + 1)
        binary = b"%PDF-1.7\n%\xff\xfe\n%%EOF\n"
        for fixed, language, name, raw in ((False, "zh", "binary.PDF", binary),
                                           (True, "en", "large.pdf", large)):
            with self.subTest(name=name):
                self.harness(language)
                self.browser.fixed = self.w.inspector_open = fixed
                self.w.page = "task" if fixed else "files"
                self.browser.owner = (self.pid, None)
                self.ui.gtk.SearchEntry.return_value.get_text.return_value = ""
                self.ui.gtk.SearchEntry.return_value.get_visible.return_value = False
                self.ui.scroll.return_value.get_vadjustment.return_value.get_value.return_value = 0
                self.w.call.side_effect = lambda **args: request(self.store, args)
                directory = self.folder / language
                directory.mkdir()
                (directory / name).write_bytes(raw)
                self.browser.open(self.pid, language)
                self.run_job()
                title = self.ui.tr("Open With…", "打开方式…")
                old = self.buttons.pop(title)
                self.buttons[name].click()
                read, show = self.queue.pop()
                if fixed:
                    with self.assertRaisesRegex(Reject, "^tooLarge$"):
                        read()
                else:
                    with self.assertRaises(UnicodeDecodeError):
                        read()
                show(None)  # Window.async_call maps either error to the same response.
                status = self.labels[-1]
                status.set_text.assert_called_once()
                hint = status.set_text.call_args.args[0]
                self.assertIn(self.ui.tr("If available", "如文件名旁有"), hint)
                self.assertIn(self.ui.tr("Open With", "打开方式"), hint)
                self.assertIn("16 MiB", hint)
                self.assertNotIn("128 KiB", hint)
                self.assertNotIn(name, hint)
                self.assertNotIn(title, self.buttons)
                self.assertFalse(self.requests or self.queue)
                self.buttons[self.ui.tr("Back", "返回")].click()
                self.run_job()
                self.assertIsNone(self.browser.file)
                self.assertEqual(self.browser.folder, language)
                self.assertIsNot(old, self.buttons[title])
                self.buttons[title].set_tooltip_text.assert_called_once_with(title + " · " + name)
                self.assertEqual(self.w.call.call_count, 2)
                self.w.modal.assert_not_called()
                self.ui.gio.AppInfo.get_default_for_type.assert_not_called()
                self.assertFalse(self.requests or self.queue)

    def test_failed_pdf_does_not_guide_a_stale_page(self):
        self.harness("en")
        self.browser.open(self.pid, file="old.pdf")
        _, done = self.queue.pop()
        status = self.labels[-1]
        self.w.generation += 1
        done(None)
        status.set_text.assert_not_called()

        self.browser.open(self.pid, file="current.pdf")
        read, done = self.queue.pop()
        status = self.labels[-1]
        self.revoke()
        with self.assertRaisesRegex(Reject, "^notShared$"):
            read()
        self.w.state = {"projects": []}
        done(None)
        status.set_text.assert_not_called()
        self.w.modal.assert_not_called()
        self.assertFalse(self.requests or self.queue)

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
            self.popup.popdown.assert_not_called()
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
        self.library.menu(self.anchor, project=self.row)
        item = self.buttons["在文件管理器中打开"]
        item.click()
        self.run_job()
        item.unmap()
        self.assertTrue(self.requests[0][2].is_cancelled())
        item.click()
        self.run_job()
        self.complete(0)
        self.popup.popdown.assert_not_called()
        self.complete(1)
        self.popup.popdown.assert_called_once_with()

    def test_changed_store_grant_during_lookup(self):
        self.harness()
        self.library.menu(self.anchor, project=self.row)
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
        self.popup.popdown.assert_not_called()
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
        self.library.menu(self.anchor, project=self.row)
        item = self.buttons["在文件管理器中打开"]
        item.click()
        with ThreadPoolExecutor(max_workers=1) as pool:
            self.job_done(pool)
        self.requests[0][3](self.manager, object())
        item.unmap()
        self.idle.pop(0)()
        self.popup.popdown.assert_not_called()
        self.assertTrue(self.requests[0][2].is_cancelled())

    def test_no_handler_failure_and_retry(self):
        self.harness("en")
        self.library.menu(self.anchor, project=self.row)
        item = self.buttons["Open in File Manager"]
        factory = self.ui.gio.AppInfo.get_default_for_type
        factory.return_value = None
        item.click()
        self.run_job()
        self.assertFalse(self.requests)
        self.popup.popdown.assert_not_called()
        factory.return_value = self.manager
        self.manager.launch_uris_finish.side_effect = self.ui.glib.Error("synthetic")
        item.click()
        self.run_job()
        self.complete()
        self.popup.popdown.assert_not_called()
        self.labels[-1].set_text.assert_called_with("Cannot open the file manager.")
        self.manager.launch_uris_finish.side_effect = None
        item.click()
        self.run_job()
        self.w.generation += 1
        self.complete(1)
        self.popup.popdown.assert_not_called()


if __name__ == "__main__":
    if len(sys.argv) > 1 and Path(sys.argv[1]).is_dir():
        sys.argv.pop(1)
    unittest.main()
