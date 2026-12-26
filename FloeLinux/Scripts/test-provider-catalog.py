#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Offline catalog, selection and credential-boundary regressions."""

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

BASE = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(BASE / "Desktop"), str(BASE / "Device")]
import models
import provider_catalog as catalog
from store import Reject, Store, uid


class DirectoryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "catalog.json"
        self.row = dict(
            presetID="example", name="Example", aliases=["星海"], domains=["api.example.invalid"],
            availability="available", authStyle="bearer", defaultProtocol="openai-chat-completions",
            baseURL="https://api.example.invalid/v1", models=["chat-one", "chat-two"],
            modelMetadata={"chat-one": {"output": ["text"]}, "chat-two": {"output": ["text"]}},
        )

    def read(self, **changes):
        self.path.write_text(json.dumps(dict(schemaVersion=1, providers=[dict(self.row, **changes)])))
        return catalog.load(self.path)

    def test_search(self):
        entry, = self.read()
        for q in ("ＥＸＡＭＰＬＥ", "星海", "api.example.invalid", "chat"):
            self.assertEqual(entry.match(q)[0], ("chat-one", "chat-two"))
        self.assertEqual(entry.match("星海 TWO")[0], ("chat-two",))
        self.assertEqual(entry.match("one two"), ((), ()))
        self.assertEqual(entry.match("unknown"), ((), ()))

    def test_regional_host_wins_over_legacy_domain(self):
        local = "cn.example.invalid"
        old = "old.example.invalid"
        rows = [dict(self.row, domains=["api.example.invalid", local, old]),
                dict(self.row, presetID="example-cn", name="Example CN", aliases=[local],
                     domains=[local], baseURL="https://" + local + "/v1")]
        self.path.write_text(json.dumps(dict(schemaVersion=1, providers=rows)))
        global_row, region = catalog.load(self.path)
        self.assertFalse(global_row.match(local)[0])
        self.assertNotIn(local, global_row.aliases)
        self.assertEqual(region.match(local)[0], region.candidates)
        self.assertEqual(global_row.match(old)[0], global_row.candidates)
        self.assertIn(old, global_row.aliases)
        self.assertEqual(global_row.selection("chat-one")[1], self.row["baseURL"])

    def test_protocols_and_restrictions(self):
        for (wire, auth), (option, _) in catalog.PROTOCOLS.items():
            entry, = self.read(defaultProtocol=wire, authStyle=auth)
            self.assertEqual(entry.selection("chat-one"), (option, self.row["baseURL"], "chat-one"))
        for changes in (dict(availability="unsupported"), dict(authStyle="apiKeyHeader"),
                        dict(defaultProtocol="images"), dict(baseURL=None),
                        *(dict(presetID=key) for key in catalog.RESTRICTED)):
            entry, = self.read(**changes)
            self.assertFalse(entry.candidates)
            self.assertTrue(entry.match("chat")[1])
            with self.assertRaises(ValueError):
                entry.selection("chat-one")

    def test_media_and_missing_metadata(self):
        for meta in ({}, {"output": ["image", "text"]}, {"output": ["audio"]},
                     {"input": ["audio"], "output": ["text"]}):
            entry, = self.read(modelMetadata={"chat-one": meta})
            self.assertFalse(entry.candidates)
        for name in ("mistral-embed", "text-embedding-3-small", "model-realtime", "rerank-v1"):
            self.assertFalse(catalog.text_model(name, {"output": ["text"]}))
        entry, = self.read(serviceOffers=[dict(role="video", models=["clip"])])
        self.assertFalse(any(entry.match("clip")))
        with self.assertRaises(ValueError):
            entry.selection("clip")

    def test_specialists_only_affect_suggestions(self):
        meta = {"input": ["image", "text"], "output": ["text"], "toolCall": True}
        for name in ("qwen-vl-ocr", "PaddlePaddle/PaddleOCR-VL-1.5",
                     "meta-llama/llama-prompt-guard-2-22m", "meta-llama/llama-prompt-guard-2-86m",
                     "openai/gpt-oss-safeguard-20b"):
            self.assertFalse(catalog.text_model(name, meta))
            self.assertEqual(models.validate(dict(model=name, baseUrl=self.row["baseURL"]))["model"], name)
        for name in ("qwen-vl-max", "image-understanding", "model-vision-code", "democracy"):
            self.assertTrue(catalog.text_model(name, meta))

    def test_invalid_data(self):
        self.assertFalse(catalog.load(self.path))
        for url in ("http://localhost", "https://a@b", "https://a/path?q", "https://a#part", "https://a:99999"):
            self.assertFalse(self.read(baseURL=url))
        for raw in (b"no", b'{"providers":[]}', b"[" * 2000, b"0" * (catalog.LIMIT + 1),
                    b'{"schemaVersion":1,"providers":[],"providers":[]}'):
            self.path.write_bytes(raw)
            self.assertFalse(catalog.load(self.path))
        self.assertFalse(self.read(models=["bad\nname"]))
        self.assertFalse(self.read(modelMetadata={"chat-one": None}))

    def test_catalog_back_uses_live_buttons_only(self):
        ui, dialog, accept, detail = Mock(), Mock(), Mock(), Mock()
        dialog.settings_flow.push.return_value = detail, Mock()
        ui.button.side_effect = lambda *args: Mock()
        search = ui.gtk.SearchEntry.return_value
        search.get_text.return_value = "chat"
        rows = Mock()
        ui.box.side_effect = [Mock(), Mock(), rows]
        buttons = []
        rows.append.side_effect = buttons.append
        ui.clear.side_effect = lambda _: buttons.clear()
        view = ui.scroll.return_value
        view.get_vadjustment.return_value.get_value.return_value = 200

        def press(button):
            button.get_parent.return_value = rows if button in buttons else None
            button.connect.call_args.args[1](button)

        with patch.object(catalog, "bundled", return_value=self.read()):
            catalog.browse(None, ui, dialog, accept)
        first = buttons[0]
        first.translate_coordinates.return_value = (0, 300)
        press(first)
        old = buttons[0]
        self.assertTrue(detail.step_back())
        current = buttons[0]
        current.grab_focus.assert_called_once()
        current.translate_coordinates.return_value = (0, 320)
        dialog.get_focus.return_value = current
        _, active, position = ui.history_panel.ScrollRestore.return_value.schedule.call_args.args
        current.get_parent.return_value = rows
        self.assertTrue(active())
        self.assertEqual(position(), 220)
        press(first)
        self.assertIsNone(detail.step_back)
        press(current)
        self.assertFalse(active())
        press(old)
        accept.assert_not_called()
        press(buttons[0])
        accept.assert_called_once_with("chat", self.row["baseURL"], "chat-one")

    def test_active_source(self):
        with patch("socket.socket", side_effect=AssertionError("network")):
            directory = catalog.bundled()
            self.assertTrue(directory)
            protocols = set()
            for item in directory:
                for name in item.candidates:
                    wire, url, model = item.selection(name)
                    values = dict(provider=wire, baseUrl=url, model=model)
                    self.assertEqual(models.validate(values), values)
                    protocols.add(wire)
            self.assertEqual(protocols, {"chat", "responses", "anthropic"})

    def test_no_write_until_save(self):
        store = Store(self.path.parent / "lab", init=True)
        custom = dict(provider="chat", baseUrl="http://127.0.0.1:6101/v1", model="custom-v1")
        with store.tx() as db:
            Store.update(db, **custom, executor=True)
        session = models.Session(store, uid())

        def request(**data):
            return session.request(store, data, self.path)

        before = request(mode="read")
        entry, = self.read()
        entry.match("星海")
        protocol, url, name = entry.selection("chat-one")
        self.assertEqual(before, request(mode="read"))
        self.assertTrue(before["authenticated"])
        self.assertEqual(models.selection(before), custom)
        request(mode="save", revision=before["revision"], provider=protocol, baseUrl=url, model=name)
        saved = request(mode="read")
        self.assertFalse(saved["authenticated"])
        self.assertEqual(saved["baseUrl"], url)
        with self.assertRaises(Reject):
            request(mode="save", revision=before["revision"], **custom)
        self.assertEqual(request(mode="read"), saved)
        self.assertEqual(models.selection(models.Session(store).request(store, dict(mode="read"), self.path)),
                         models.selection(saved))
        request(mode="reset", revision=saved["revision"])
        self.assertEqual(models.selection(request(mode="read")), custom)


if __name__ == "__main__":
    unittest.main()
