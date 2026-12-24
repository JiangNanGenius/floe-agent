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

    def test_personal_no_launch(self):
        before = self.context()
        after = self.append()
        self.assertTrue(after["content"].endswith("> Hello\nSource · " + ADDRESS))
        self.assertEqual(before, self.context())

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
