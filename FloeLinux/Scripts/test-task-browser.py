#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic sites; all address resolution and transport are mocked."""

from contextlib import nullcontext
from email.message import Message
from pathlib import Path
import os
import runpy
import socket
import unittest
from threading import Event
from unittest.mock import Mock, patch

base = runpy.run_path(str(Path(__file__).with_name("test-task-inspector.py")))
import public_page as reader
import task_browser as browser
import desktop
from library_panel import Library
from store import Reject, uid
from workbench import draft

ADDRESS = "https://reading.example.org/"


def page(status=200, body=b"hello", kind="text/plain", **headers):
    h = Message()
    h["Content-Type"] = kind
    for key, v in headers.items():
        h[key] = v
    result = Mock(headers=h, status=status, length=0)
    result.getheader = h.get
    result.read.return_value = body
    return nullcontext(result)


class Static(unittest.TestCase):
    def test_url(self):
        for bad in (
            "localhost",
            "http://example.org",
            "file:///tmp/a",
            "https://intranet",
            "https://user:pass@example.org/",
            "https://a.example.org:8443/",
            "s.local",
            "a.internal",
            "example.org/?access_token=demo",
            "https://example.org/?%74oken=demo",
            "127.0.0.1",
            "https://[::ffff:1.1.1.1]/",
            "https://[::1]/",
            "https://[2002:100::]/",
            "https://example.org/%0d%0aevil",
            "https://example.org/" + "x" * 4100,
            "169.254.169.254",
            "https://a\\b.org",
            "http:example.org",
            "javascript:alert(0)",
        ):
            with self.subTest(bad=bad[:50]), self.assertRaises(reader.Failure):
                reader.url(bad)
        self.assertEqual(reader.url("reading.example.org/doc#label"), ADDRESS + "doc")
        self.assertEqual(reader.url("../资料", ADDRESS + "a/b"), ADDRESS + "%E8%B5%84%E6%96%99")

    def test_dns_and_pinned_peer(self):
        one = (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 443))
        local = (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", 443))
        with patch.object(socket, "getaddrinfo", return_value=[one, local]), self.assertRaises(reader.Failure):
            reader.addresses("reading.example.org")
        c = reader.Connection("reading.example.org", 443, timeout=4)
        c._context = Mock()
        with (
            patch.object(socket, "getaddrinfo", return_value=[one]) as dns,
            patch.object(socket, "socket") as s,
        ):
            c.connect()
            dns.assert_called_once()
            s.return_value.connect.assert_called_once_with(one[-1])
            c._context.wrap_socket.assert_called_once_with(
                s.return_value, server_hostname="reading.example.org"
            )

    def test_redirects(self):
        with patch.object(reader, "Connection") as c:
            r = c.return_value
            r.getresponse.side_effect = [page(302, Location="/docs"), page()]
            self.assertEqual(reader.fetch(ADDRESS)["address"], ADDRESS + "docs")
            self.assertEqual(r.request.call_args.args, ("GET", "/docs"))
            self.assertEqual(
                set(r.request.call_args.kwargs["headers"]),
                {"Accept", "User-Agent", "Connection", "Accept-Encoding"},
            )
            for destination in [
                "http://reading.example.org",
                "https://127.0.0.1/",
                "//10.0.0.1/",
                "/",
                "/a?api_key=demo",
            ]:
                r.getresponse.side_effect = [page(302, Location=destination)]
                with self.assertRaises(reader.Failure):
                    reader.fetch(ADDRESS)
            r.getresponse.side_effect = [page(302, Location="/" + str(i)) for i in range(5)]
            with self.assertRaises(reader.Failure):
                reader.fetch(ADDRESS)

    def test_unsupported_and_limit(self):
        with patch.object(reader, "Connection") as c:
            for response in [
                page(404),
                page(body=b"x" * (reader.LIMIT + 1)),
                page(kind="application/pdf"),
                page(**{"Content-Encoding": "gzip"}),
                page(**{"Content-Disposition": "attachment"}),
                page(body=b""),
            ]:
                c.return_value.getresponse.return_value = response
                with self.assertRaises(reader.Failure):
                    reader.fetch(ADDRESS)
        self.assertTrue(reader.parse(ADDRESS, "text/plain", b"x" * 90000, "utf8")["partial"])

    def test_text_only(self):
        html = """<head><title>hidden</title></head><body><p>报价 &amp; 交期</p>
            <script>alert(1)</script><iframe src="/more">hidden</iframe>
            <form><input name="value">hidden</form><style>hidden</style>
            <img src="/track"><a href="/next">More</a><a href="javascript:location">Click</a>
            <a href="/zip" download>Archive</a><p hidden>hidden</p></body>"""
        result = reader.parse(ADDRESS, "text/html", html.encode(), "utf-8")
        self.assertIn("报价 & 交期", result["body"])
        for word in ["hidden", "alert", "/track", "javascript"]:
            self.assertNotIn(word, result["body"])
        self.assertEqual(result["links"], [(ADDRESS + "next", "More")])

    def test_worker_cancel_and_address_rejected(self):
        stop = Event()
        with patch.object(browser.subprocess, "Popen") as proc:
            self.assertEqual(browser.read_page("127.0.0.1", stop), {"error": "address"})
            stop.set()
            self.assertIsNone(browser.read_page(ADDRESS, stop))
            proc.assert_not_called()

    def test_quotes(self):
        self.assertEqual(
            browser.quoted("草稿", "line 1\nline 2", ADDRESS + "abc?p=1#x", "来源"),
            "草稿\n\n> line 1\n> line 2\n来源 · " + ADDRESS + "abc",
        )
        for s in (" ", "x" * 8001, "password=sample"):
            with self.assertRaises(Reject):
                browser.quoted("", s, ADDRESS, "Source")


class Layout(unittest.TestCase):
    def setUp(self):
        self.r = browser.Browser.__new__(browser.Browser)
        self.r.expanded = False
        self.r.i = Mock()
        self.r.i.browser = self.r
        self.r.i.allowed.return_value = True
        self.r.w = Mock(closed=False)
        self.r.w.pages.get_width.return_value = 760
        self.r.expand = Mock()
        self.r.hide = Mock()
        self.r.expand.get_mapped.return_value = True
        self.r.key = browser.panel.Home(None, 10)
        self.r.service = (1, 2, 3)
        self.r.pages = [dict(address=ADDRESS, body="sample")]
        self.r.index = 0

    def test_sidebar_keeps_its_width_when_hidden_or_constrained(self):
        w = desktop.Window.__new__(desktop.Window)
        w.rail_width = 220
        w.rail = Mock()
        w.rail_head = Mock()
        w.rail_head.props.width_request = 220
        shell = Mock()
        shell.get_position.return_value = 219

        def size(window, requested, expected):
            shell.get_width.return_value = window
            shell.get_position.return_value = requested - 1
            shell.set_position.reset_mock()
            w.fit_sidebar(shell)
            self.assertEqual(w.rail_head.props.width_request, expected)
            if requested == expected:
                shell.set_position.assert_not_called()
            else:
                shell.set_position.assert_called_once_with(expected - 1)

        size(0, 220, 220)
        size(1140, 220, 220)
        size(1140, 110, 190)
        size(1140, 600, 320)
        size(730, 320, 310)
        size(640, 310, 220)
        w.rail.get_visible.return_value = False
        shell.get_position.return_value = 0
        w.fit_sidebar(shell)
        self.assertEqual(w.rail_width, 320)
        w.rail.get_visible.return_value = True
        size(1080, 220, 320)
        size(1080, 259, 259)
        size(1080, 259, 259)

    def test_split_and_expanded_use_one_history(self):
        r = self.r
        r.layout(False)
        r.hide.set_visible.assert_called_with(True)
        original = r.pages
        with patch.object(browser.panel, "route", return_value=r.key), patch.object(
            browser, "session", return_value=r.service
        ), patch.object(browser, "read_page") as get:
            r.toggle()
            self.assertTrue(r.expanded)
            r.layout(False)
            r.expand.set_visible.assert_called_with(True)
            r.hide.set_visible.assert_called_with(False)
            r.toggle()
            self.assertFalse(r.expanded)
            self.assertIs(r.pages, original)
            self.assertEqual(r.index, 0)
            get.assert_not_called()
            r.w.close_inspector.assert_not_called()

    def test_narrow_or_late_controls_are_inert(self):
        r = self.r
        r.layout(True)
        r.expand.set_visible.assert_called_with(False)
        r.hide.set_visible.assert_called_with(False)
        with patch.object(browser.panel, "route", return_value=r.key), patch.object(
            browser, "session", return_value=r.service
        ):
            r.w.pages.get_width.return_value = 759
            r.toggle()
            self.assertFalse(r.expanded)
            r.w.pages.get_width.return_value = 920
            r.i.browser = object()
            r.toggle()
            r.dismiss()
            self.assertFalse(r.expanded)
            r.w.close_inspector.assert_not_called()

    def test_changed_route_replaced_service_and_modal(self):
        r = self.r
        with patch.object(browser.panel, "route", return_value=browser.panel.Home(None, 11)):
            r.toggle()
            self.assertFalse(r.expanded)
        with patch.object(browser.panel, "route", return_value=r.key), patch.object(browser, "session", return_value=None):
            r.i.allowed.return_value = False
            r.toggle()
            r.w.close_inspector.assert_not_called()
            r.i.allowed.return_value = True
            r.toggle()
            self.assertFalse(r.expanded)
            r.w.close_inspector.assert_called_once()


class SplitReading(unittest.TestCase):
    def setUp(self):
        w = self.w = desktop.Window.__new__(desktop.Window)
        w.page, w.project, w.task, w.generation = "task", uid(), uid(), 3
        w.snapshot = dict(projectID=w.project, id=w.task, run=uid(), thread=uid())
        w.state = dict(projects=[dict(id=w.project)])
        w.busy = w.temp = w.closed = w.composing = w.compact_detail = False
        w.inspector_open = True
        w.edit = dict(operationID=uid(), cursor=1, anchor=4)
        w.saved_selection = (w.edit["operationID"], 1, 4)
        w.draft_values = Mock(return_value=w.edit)
        for name in ("earlier", "inspector", "input", "win", "feed", "body", "pages"):
            setattr(w, name, Mock())
        w.earlier.origin = w.earlier.restore.pending = None
        w.earlier.remember.return_value = False
        w.win.get_focus.return_value = w.input
        w.input.is_ancestor.return_value = False
        w.pages.get_width.return_value = 920
        w.positions = {}
        w.feed.get_vadjustment().get_value.return_value = 207
        w.close_inspector = Mock(side_effect=lambda: setattr(w, "inspector_open", False))
        r = self.browser = browser.Browser.__new__(browser.Browser)
        r.w, r.i = w, w.inspector
        r.key = w.inspector.bound = browser.panel.owner(w)
        r.i.browser = r
        r.page, r.find = Mock(), Mock()
        r.expanded = False
        r.active = Mock(return_value=True)
        w.reader = desktop.reading_panel.Reader.__new__(desktop.reading_panel.Reader)
        w.reader.w, w.reader.origin, w.reader.center = w, None, None
        w.reader.entry, w.reader.layout, w.reader.lookup = Mock(), Mock(), Mock()

    def test_find_in_conversation_keeps_the_live_web_page(self):
        w = self.w
        menu = Library(w, desktop)
        mark = w.saved_selection
        menu.search(current=True)
        w.close_inspector.assert_not_called()
        self.assertIs(w.saved_selection, mark)
        self.assertTrue(w.reader.current())
        w.reader.entry.grab_focus.assert_called_once()
        self.assertEqual(w.positions[w.task], 207)
        w.input.is_ancestor.return_value = True
        menu.search(current=True)
        self.browser.find.assert_called_once()
        self.assertTrue(w.reader.current())

    def test_dismiss_prefers_the_active_thread_search_without_deferred_editor_focus(self):
        w = self.w
        w.reader.origin = w.project, w.task, w.generation
        w.win.get_focus.return_value = None
        self.browser.dismiss()
        w.close_inspector.assert_called_once()
        w.reader.entry.grab_focus.assert_called_once()
        w.input.add_tick_callback.assert_not_called()
        w.input.grab_focus.assert_not_called()

    def test_close_files_by_shortcut_keeps_left_editor_focus_during_find(self):
        w = self.w
        w.reader.origin = w.project, w.task, w.generation
        w.inspector.browser = w.inspector.bound = None
        w.input.is_ancestor.return_value = True
        w.flush = Mock(return_value=True)
        w.toggle_inspector()
        w.close_inspector.assert_called_once()
        w.reader.entry.grab_focus.assert_not_called()
        w.input.grab_focus.assert_not_called()
        w.reader.lookup.assert_not_called()

    def test_scroll_restore_is_cancellable_and_bound_to_the_original_run(self):
        w = self.w
        w.positions[w.task] = 207
        with patch.object(desktop, "glib", create=True) as timer:
            w.restore_scroll()
            timer.timeout_add.assert_not_called()
        view, current, position = w.earlier.restore.schedule.call_args.args
        self.assertIs(view, w.feed)
        self.assertEqual(position, 207)
        self.assertTrue(current())
        w.reader.origin = object()
        self.assertFalse(current())
        w.reader.origin = None
        w.earlier.origin = object()
        self.assertFalse(current())
        w.earlier.origin = None
        w.snapshot["run"] = uid()
        self.assertFalse(current())

    def test_dismiss_does_not_override_left_focus_or_a_changed_run(self):
        w, r = self.w, self.browser
        w.input.is_ancestor.return_value = True
        r.dismiss()
        w.input.grab_focus.assert_not_called()
        w.input.add_tick_callback.assert_not_called()
        w.inspector_open = True
        w.input.is_ancestor.return_value = False
        w.snapshot["run"] = uid()
        r.dismiss()
        w.input.grab_focus.assert_not_called()

    def test_compact_and_expanded_find_stay_on_the_browser(self):
        w, r = self.w, self.browser
        w.compact_detail = True
        Library(w, desktop).search(current=True)
        r.find.assert_called_once()
        self.assertIsNone(w.reader.origin)
        w.compact_detail = False
        r.expanded = True
        w.reader.show()
        self.assertIsNone(w.reader.origin)
        r.expanded = False
        r.active.return_value = False
        w.reader.show()
        self.assertIsNone(w.reader.origin)
        w.reader.entry.grab_focus.assert_not_called()

    def test_message_result_reveals_same_task_and_keeps_split_history(self):
        w, web = self.w, self.browser
        w.center_return = True
        w.center_position = (object(), 37)
        w.center_pages = ["prior"]
        w.compact_detail = web.expanded = True
        web.expand = Mock()
        web.expand.get_visible.return_value = True
        web.pages, web.index = [{"position": 81}, {"position": 29}], 1
        w.reader.origin = w.project, w.task, w.generation
        w.reader.entry.get_text.return_value = "earlier"
        mark = w.saved_selection
        original = w.center_position
        item = dict(w.snapshot, metadata=0, match=uid())
        w.snapshot["metadata"] = 0
        w.reader.show("later", item["match"], center=item)
        self.assertFalse(web.expanded)
        self.assertTrue(w.inspector_open)
        w.close_inspector.assert_not_called()
        self.assertEqual((web.index, web.pages), (1, [{"position": 81}, {"position": 29}]))
        w.body.set_visible.assert_called_once_with(True)
        w.reader.entry.set_text.assert_called_once_with("later")
        w.reader.entry.grab_focus.assert_called_once()
        self.assertEqual(w.reader.target, item["match"])
        self.assertTrue(w.center_return)
        self.assertIs(w.center_position, original)
        self.assertEqual(w.center_pages, ["prior"])
        self.assertIs(w.saved_selection, mark)

    def test_message_result_reveals_task_on_narrow_window_only_after_validation(self):
        w, web = self.w, self.browser
        w.compact_detail = True
        w.pages.get_width.return_value = 510
        web.expand = Mock()
        web.expand.get_visible.return_value = False
        mark = w.saved_selection
        w.snapshot["metadata"] = 0
        item = dict(w.snapshot, match=uid())
        for key in ("run", "thread", "projectID", "id", "metadata"):
            w.reader.show("term", item["match"], center=dict(item, **{key: uid()}))
        web.active.return_value = False
        w.reader.show("term", item["match"], center=item)
        web.active.return_value = True
        w.inspector.allowed.return_value = False
        w.reader.show("term", item["match"], center=item)
        w.inspector.allowed.return_value = True
        w.reader.show()
        w.close_inspector.assert_not_called()
        w.body.set_visible.assert_not_called()
        w.reader.entry.grab_focus.assert_not_called()
        w.reader.show("term", item["match"], center=item)
        w.close_inspector.assert_called_once()
        w.body.set_visible.assert_called_once_with(True)
        w.reader.entry.grab_focus.assert_called_once()
        self.assertEqual(w.reader.target, item["match"])
        self.assertIs(w.saved_selection, mark)

    def test_navigation_before_layout_preserves_recorded_position(self):
        w = self.w
        w.positions[w.task] = 207
        w.earlier.restore.pending = (w.feed, 1)
        w.feed.get_vadjustment().get_value.return_value = 0
        w.remember()
        self.assertEqual(w.positions[w.task], 207)
        w.earlier.restore.pending = None
        w.feed.get_vadjustment().get_value.return_value = 117
        w.remember()
        self.assertEqual(w.positions[w.task], 117)

    def test_queue_successor_invalidates_browser_controls_before_refresh(self):
        w, r = self.w, self.browser
        del r.active
        r.service, w.root = object(), Mock()
        r.expand = Mock()
        with patch.object(browser, "session", return_value=None):
            r.toggle()
            w.close_inspector.assert_called_once()
            self.assertFalse(r.expanded)
        w.inspector_open = True
        w.close_inspector.reset_mock()
        w.snapshot["id"] = w.task = uid()
        w.snapshot["run"] = uid()
        with patch.object(browser, "session", return_value=r.service) as session:
            r.dismiss()
            r.toggle()
            session.assert_not_called()
        w.close_inspector.assert_not_called()
        w.input.grab_focus.assert_not_called()
        self.assertFalse(r.expanded)

    def test_split_dismiss_checks_original_selection_only_on_return_to_input(self):
        w, r = self.w, self.browser
        self.assertFalse(w.compact_detail)
        w.check_return_selection = Mock()
        w.input.is_ancestor.return_value = True
        r.dismiss()
        w.check_return_selection.assert_not_called()
        w.inspector_open = True
        w.win.get_focus.return_value = None
        r.dismiss()
        w.check_return_selection.assert_called_once_with(w.inspector.bound, w.saved_selection)

    def test_delayed_selection_loss_only_repairs_unchanged_focused_draft(self):
        w = self.w
        w.buf = Mock()
        w.inspector_open = False
        w.buf.get_has_selection.return_value = False
        cursor = w.buf.get_iter_at_mark.return_value.get_offset
        cursor.return_value = 1
        w.buf.get_iter_at_offset.side_effect = lambda n: n
        with patch.object(desktop, "glib", create=True) as loop:
            w.check_return_selection(w.inspector.bound, w.saved_selection)
        restore = loop.idle_add.call_args.args[0]
        w.input.has_focus.return_value = False
        self.assertFalse(restore())
        w.input.has_focus.return_value = True
        cursor.return_value = 3
        self.assertFalse(restore())
        cursor.return_value = 1
        w.buf.get_has_selection.return_value = True
        self.assertFalse(restore())
        w.buf.get_has_selection.return_value = False
        w.snapshot["run"], run = uid(), w.snapshot["run"]
        self.assertFalse(restore())
        w.snapshot["run"] = run
        w.edit["operationID"] = uid()
        self.assertFalse(restore())
        w.buf.select_range.assert_not_called()
        w.input.grab_focus.assert_not_called()
        w.edit["operationID"] = w.saved_selection[0]
        self.assertFalse(restore())
        w.buf.select_range.assert_called_once_with(1, 4)


class Draft(unittest.TestCase):
    fixture = base["Progress"]
    native = fixture.native
    prepare = fixture.prepare
    row = fixture.row
    mutate = fixture.mutate
    context = fixture.context

    def setUp(self):
        self.fixture.setUp(self)
        self.socket = socket.socket(socket.AF_UNIX)
        self.addCleanup(self.socket.close)
        previous = Path.cwd()
        try:
            os.chdir(self.root)
            self.socket.bind(browser.host.LOCAL)
        finally:
            os.chdir(previous)
        self.service = browser.identity(self.root)

    def append(self):
        saved = draft(self.store, self.owner[0], self.key)
        data = browser.quoted(saved["content"], "Hello", ADDRESS, "Source")
        return browser.append(self.root, self.owner, self.service, saved, data)

    def test_home_route_is_not_a_task(self):
        from types import SimpleNamespace as NS
        w = self.fixture.window(self)
        w.task = w.snapshot = None
        w.goals = NS(creating=False)
        w.edit = draft(self.store, None, None)
        key = browser.panel.route(w)
        self.assertEqual(key, browser.panel.Home(None, 7))
        self.assertIsNone(browser.panel.owner(w))
        w.generation += 1
        self.assertNotEqual(browser.panel.route(w), key)
        for field, other in (("page", "files"), ("snapshot", self.info), ("project", self.grant),
                             ("state", {}), ("closed", True), ("temp", True), ("goals", NS(creating=True))):
            with self.subTest(field=field), patch.object(w, field, other):
                self.assertIsNone(browser.panel.route(w))

    def test_home_read_and_quote_without_task(self):
        key = browser.panel.Home(None, 1)
        before = self.context()
        count = len(self.native(action="desktop")["tasks"])
        saved = draft(self.store, None, None)
        self.assertEqual(browser.session(self.root, key), self.service)
        text = browser.quoted(saved["content"], "资料\n42", ADDRESS, "来源")
        now = browser.append(self.root, key, self.service, saved, text)
        self.assertEqual(now["content"], "Home\n\n> 资料\n> 42\n来源 · " + ADDRESS)
        self.assertEqual((now["cursor"], now["anchor"]), (len(text), len(text)))
        self.assertEqual(draft(self.store, None, None), now)
        with self.assertRaises(Reject):
            browser.append(self.root, key, self.service, saved, text)
        self.assertEqual(len(self.native(action="desktop")["tasks"]), count)
        self.assertEqual(self.context(), before)

    def home_picker(self):
        from types import SimpleNamespace
        from library_panel import Files
        w = desktop.Window.__new__(desktop.Window)
        w.__dict__.update(vars(self.fixture.window(self)))
        w.task = w.snapshot = w.copy_guard = None
        w.busy = w.composing = w.inspector_open = False
        w.goals = SimpleNamespace(creating=False)
        w.edit = draft(self.store, None, None)
        w.draft_source = w.draft_owner(self.store)
        w.call = self.native
        w.inspector, w.pages, w.banner = Mock(), Mock(), Mock()
        w.flush, w._switch = Mock(return_value=True), Mock()
        w.remember_home_selection = Mock()
        w.task_files = Files(w, Mock(), fixed=True)
        w.task_files.activate = Mock()
        dialog, col = Mock(), Mock()
        dialog.get_visible.return_value = col.get_sensitive.return_value = True
        dialog.close.side_effect = lambda: setattr(dialog.get_visible, "return_value", False)
        col.set_sensitive.side_effect = lambda value: setattr(col.get_sensitive, "return_value", value)
        w.modal = Mock(return_value=(dialog, col))
        choices = {}
        with patch.multiple(desktop, create=True, tr=lambda en, zh: en, label=Mock(),
                            button=lambda name, action, *_: choices.setdefault(name, action)):
            w.toggle_inspector()
            self.assertEqual(set(choices), {w.project_name(p) for p in w.state["projects"] if p["files"]})
            choose = choices[w.project_name(w.task_files.permitted()[self.grant])]
            choose()
            choose()
        w.async_call.assert_called_once()
        w._switch.assert_not_called()
        return w, dialog, choose, *w.async_call.call_args.args

    def test_home_files_wait_for_listing_and_reuse_it_after_retry(self):
        w, dialog, choose, _, ready = self.home_picker()
        with patch.object(desktop, "tr", lambda en, zh: en, create=True):
            ready(None)
        w._switch.assert_not_called()
        self.assertTrue(dialog.get_visible())
        with patch.object(desktop, "tr", lambda en, zh: en, create=True):
            choose()
        load, done = w.async_call.call_args.args
        reply = load()
        self.assertEqual(reply["selection"][:2], (self.grant, ""))
        done(reply)
        self.assertFalse(dialog.get_visible())
        w._switch.assert_called_once_with(self.grant, None, False,
                                          prepared_home=draft(self.store, self.grant, None))
        w.task_files.activate.assert_called_once_with(self.grant, prepared_root=reply)

    def test_home_files_reject_late_results(self):
        for case in ("escape", "leave", "operation", "store", "other window", "root"):
            with self.subTest(case):
                w, dialog, _, load, ready = self.home_picker()
                reply = load()
                if case == "escape":
                    dialog.close()
                elif case == "leave":
                    w.pages.connect.call_args.args[1]()
                elif case == "operation":
                    w.edit["operationID"] = uid()
                elif case == "store":
                    w.draft_source = None
                elif case == "other window":
                    draft(self.store, None, None, dict(w.edit, content="updated", operationID=uid()))
                else:
                    folder = self.base / "project"
                    folder.rename(self.base / "old")
                    folder.mkdir()
                expected = draft(self.store, None, None)
                with patch.object(desktop, "tr", lambda en, zh: en, create=True):
                    ready(reply)
                w._switch.assert_not_called()
                w.task_files.activate.assert_not_called()
                self.assertEqual(draft(self.store, None, None), expected)

    def test_home_files_and_grant_boundary(self):
        panel = browser.panel
        saved = draft(self.store, None, None)
        origin = panel.Home(None, 1)
        same = panel.home_files(self.root, origin, self.grant, saved)
        self.assertEqual((same["project"], same["content"], same["anchor"], same["cursor"]),
                         (self.grant, "Home", 1, 3))
        self.assertEqual(draft(self.store, None, None), saved)
        with self.assertRaises(Reject):
            panel.home_files(self.root, origin, self.second, saved)
        with self.assertRaises(Reject):
            panel.home_files(self.root, panel.Home(self.second, 1), self.grant, saved)
        with self.assertRaises(Reject):
            browser.append(self.root, panel.Home(self.grant, 1), self.service, saved, "Home quote")
        draft(self.store, None, None, dict(saved, content="another window", operationID=uid()))
        with self.assertRaises(Reject):
            panel.home_files(self.root, origin, self.grant, saved)
        self.assertEqual(draft(self.store, None, None)["content"], "another window")

    def test_home_attachments_version_and_revocation(self):
        import desktop_ops
        key = browser.panel.Home(self.grant, 1)
        with self.store.tx() as db:
            grant = desktop_ops.binding(self.store, db, self.grant)
            file, _ = desktop_ops.read_attachment(grant, "read.txt")
        empty = draft(self.store, self.grant, None)
        saved = draft(self.store, self.grant, None, dict(empty, files=[file], taskMode="plan"))
        self.assertFalse(draft(self.store, None, None)["files"])
        updated = browser.append(self.root, key, self.service, saved, "Home quote")
        self.assertEqual((updated["taskMode"], updated["files"]), ("plan", [file]))
        (self.base / "project" / "read.txt").write_text("edited")
        with self.assertRaises(Reject):
            browser.append(self.root, key, self.service, updated, "Home quote changed")
        self.assertEqual(draft(self.store, self.grant, None), updated)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.assertIsNone(browser.session(self.root, key))
        with self.assertRaises(Reject):
            browser.panel.home_files(self.root, key, self.grant, updated)

    def test_home_replaced_root_and_service(self):
        key = browser.panel.Home(self.grant, 1)
        saved = draft(self.store, self.grant, None)
        self.assertEqual(browser.session(self.root, key), self.service)
        folder = self.base / "project"
        folder.rename(self.base / "before")
        folder.mkdir()
        self.assertIsNone(browser.session(self.root, key))
        with self.assertRaises(Reject):
            browser.append(self.root, key, self.service, saved, "Home quote")
        with self.assertRaises(Reject):
            browser.panel.home_files(self.root, key, self.grant, saved)
        (self.root / browser.host.LOCAL).unlink()
        self.assertIsNone(browser.session(self.root, browser.panel.Home(None, 2)))

    def test_personal_no_launch(self):
        before = self.context()
        after = self.append()
        self.assertTrue(after["content"].endswith("> Hello\nSource · " + ADDRESS))
        self.assertEqual(before, self.context())

    def project_draft(self, path="read.txt", *, cursor=1, anchor=4, attach=True):
        import desktop_ops
        self.fixture.move_to_project(self)
        saved = draft(self.store, self.grant, self.key)
        files = []
        if attach:
            with self.store.tx() as db:
                grant = desktop_ops.binding(self.store, db, self.grant)
                files.append(desktop_ops.read_attachment(grant, path)[0])
        return draft(self.store, self.grant, self.key, dict(
            saved, operationID=uid(), content="复核𠮷资料", cursor=cursor, anchor=anchor, files=files))

    def test_project_quote_with_existing_attachment(self):
        before = self.project_draft()
        context = self.context()
        after = self.append()
        self.assertEqual(after["content"], before["content"] + "\n\n> Hello\nSource · " + ADDRESS)
        self.assertEqual((after["cursor"], after["anchor"]), (1, 4))
        for k in ("files", "project", "task", "run", "taskMode"):
            self.assertEqual(after[k], before[k])
        self.assertEqual(draft(self.store, self.grant, self.key), after)
        self.assertEqual(self.context(), context)
        self.assertNotIn("read.txt", after["content"])
        self.assertNotIn("Hello", draft(self.store, self.grant, None)["content"])

    def test_project_quote_caret_without_attachment(self):
        before = self.project_draft(cursor=2, anchor=2, attach=False)
        after = self.append()
        self.assertEqual((after["cursor"], after["anchor"]), (2, 2))
        self.assertTrue(after["content"].startswith(before["content"]))

    def test_project_quote_rejects_changed_unshared_and_forged_files(self):
        before = self.project_draft()
        for change in (dict(files=[]), dict(run=uid()), dict(task=uid()), dict(project=self.second),
                       dict(content="new"), dict(operationID=uid())):
            with self.subTest(field=next(iter(change))), self.assertRaises(Reject):
                browser.append(self.root, self.owner, self.service, dict(before, **change), before["content"] + " quote")
        path = self.base / "project" / "read.txt"
        path.write_bytes(path.read_bytes())
        with self.assertRaises(Reject):
            self.append()
        self.assertEqual(draft(self.store, self.grant, self.key), before)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.append()

    def test_project_quote_excludes_subproject_before_attachment_read(self):
        folder = self.base / "project" / "nested"
        folder.mkdir()
        (folder / "a.txt").write_text("fixture")
        before = self.project_draft("nested/a.txt")
        with self.store.tx() as db:
            self.store.grant(db, "workbench", uid(), "Lab", folder, True, False, workbench=True)
        with patch("desktop_ops.read_attachment", side_effect=AssertionError("unshared file read")):
            with self.assertRaises(Reject):
                self.append()
        self.assertEqual(draft(self.store, self.grant, self.key), before)

    def test_project_owner_and_changed_revision(self):
        self.fixture.move_to_project(self)
        saved = draft(self.store, self.grant, self.key)
        result = self.append()
        with self.assertRaises(Reject):
            browser.append(self.root, self.owner, self.service, saved, "old")
        self.assertEqual(draft(self.store, self.grant, self.key), result)
        self.assertIsNone(browser.session(self.root, (self.second, *self.owner[1:])))
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        with self.assertRaises(Reject):
            self.append()

    def test_session_and_run(self):
        self.assertEqual(browser.session(self.root, self.owner), self.service)
        key = list(self.owner)
        for n in [1, 2, 3]:
            key[n] = uid()
            self.assertIsNone(browser.session(self.root, key))
            key[n] = self.owner[n]
        (self.root / browser.host.LOCAL).unlink()
        self.assertIsNone(browser.session(self.root, self.owner))
        with self.assertRaises(OSError):
            self.append()

    def test_active_web_and_stale(self):
        self.mutate(self.key, phase="running")
        with self.assertRaises(Reject):
            self.append()
        self.mutate(self.key, phase="completed", webOrigin={"revision": uid()})
        self.assertIsNone(browser.session(self.root, self.owner))
        with self.assertRaises(Reject):
            self.append()


if __name__ == "__main__":
    unittest.main()
