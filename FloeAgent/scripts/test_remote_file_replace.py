"""Loopback integration tests for the bundled agent's project file protocol."""
import base64
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout
import hashlib
from http.client import HTTPConnection
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch
from urllib.parse import urlencode


def digest(data):
    return hashlib.sha256(data).hexdigest()


class RemoteFileReplaceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        root = tempfile.TemporaryDirectory(prefix="floe-files-test-")
        cls.addClassCleanup(root.cleanup)
        source = Path(__file__).resolve().parents[1] / "Sources/FloeExecution/Resources/RemoteAgent/floe_remote_agent.py"
        spec = importlib.util.spec_from_file_location("project_file_agent", source)
        cls.agent = importlib.util.module_from_spec(spec)
        with patch.dict(os.environ, {f"FLOE_{k}_ROOT": str(Path(root.name) / k)
                                    for k in ("CLOUD", "STATE", "CONFIG", "SHARED_SKILLS")}):
            spec.loader.exec_module(cls.agent)
        cls.server = cls.agent.ThreadingHTTPServer(("127.0.0.1", 0), cls.agent.Handler)
        cls.addClassCleanup(cls.server.server_close)
        thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        thread.start()
        cls.addClassCleanup(cls.server.shutdown)

    def request(self, endpoint, body=None, authorized=True):
        client = HTTPConnection(*self.server.server_address, timeout=5)
        headers = {"Authorization": "Bearer " + self.agent.TOKEN} if authorized else {}
        try:
            client.request("GET" if body is None else "POST", "/v1/files/" + endpoint,
                           body=json.dumps(body) if body is not None else None, headers=headers)
            response = client.getresponse()
            return response.status, json.load(response)
        finally:
            client.close()

    def read(self, name):
        return self.request("read?" + urlencode({"path": name}))

    def write(self, name, data, expected=None):
        body = {"path": name, "data_base64": base64.b64encode(data).decode()}
        if expected is None:
            return self.request("write", body)
        return self.request("replace", dict(body, expected_sha256=expected))

    def setUp(self):
        self.name = self._testMethodName + "/中文 1.floework"
        self.target = self.agent.ROOT / self.name
        self.original = b"\xff\x00binary"
        self.start = digest(self.original)
        self.assertEqual(self.write(self.name, self.original), (200, {"ok": True, "sha256": self.start}))

    def tearDown(self):
        self.assertEqual(list(self.agent.ROOT.rglob(".floe-*")), [])

    def test_roundtrip_and_stale_rejection(self):
        status, first = self.read(self.name)
        self.assertEqual(status, 200)
        self.assertTrue(first["supports_replace"])
        self.assertEqual(first["sha256"], self.start)
        second = b"\x00\xabnew"
        self.assertEqual(self.write(self.name, second, self.start),
                         (200, {"ok": True, "sha256": digest(second)}))
        self.assertEqual(self.write(self.name, b"stale", self.start)[0], 409)
        saved = self.read(self.name)[1]
        self.assertEqual(saved["sha256"], digest(second))
        self.assertEqual(base64.b64decode(saved["data_base64"]), second)
        self.assertEqual(self.write(self.name, b"", digest(second))[0], 200)
        self.assertEqual(self.target.read_bytes(), b"")

    def test_only_one_concurrent_compare_and_replace_wins(self):
        start = threading.Barrier(4)
        def save(i):
            value = bytes([i])
            start.wait(timeout=5)
            return self.write(self.name, value, self.start)[0], value
        with ThreadPoolExecutor(4) as pool:
            results = list(pool.map(save, range(4)))
        self.assertEqual(sorted(code for code, _ in results), [200, 409, 409, 409])
        self.assertEqual([data for code, data in results if code == 200], [self.target.read_bytes()])

    def test_legacy_writer_and_replace_serialize(self):
        ready, proceed = threading.Event(), threading.Event()
        replace = os.replace
        def pause(*args, **kwargs):
            if not ready.is_set():
                ready.set()
                if not proceed.wait(3): raise TimeoutError()
            return replace(*args, **kwargs)
        with patch.object(self.agent.os, "replace", pause), ThreadPoolExecutor(2) as pool:
            legacy = pool.submit(self.write, self.name, b"legacy")
            self.assertTrue(ready.wait(3))
            conditional = pool.submit(self.write, self.name, b"stale", self.start)
            try:
                with self.assertRaises(FutureTimeout):
                    conditional.result(timeout=0.15)
            finally:
                proceed.set()
            self.assertEqual(legacy.result()[0], 200)
            self.assertEqual(conditional.result()[0], 409)
        self.assertEqual(self.target.read_bytes(), b"legacy")

    def test_requires_auth_revision_and_valid_body(self):
        body = {"path": self.name, "expected_sha256": self.start, "data_base64": "YQ=="}
        self.assertEqual(self.request("replace", body, authorized=False)[0], 401)
        for key in body:
            incomplete = {k: v for k, v in body.items() if k != key}
            self.assertEqual(self.request("replace", incomplete)[0], 400)
        for invalid in (dict(body, expected_sha256="X" * 64), dict(body, data_base64="wrong!")):
            self.assertEqual(self.request("replace", invalid)[0], 400)
        with patch.object(self.agent, "MAX_BYTES", 128):
            self.assertEqual(self.write(self.name, b"a" * 129, self.start)[0], 400)
        self.assertEqual(self.target.read_bytes(), self.original)

    def test_missing_deleted_and_aliases(self):
        alias = self.target.parent / "alias"
        alias.symlink_to(self.target)
        self.assertFalse(self.read(str(alias.relative_to(self.agent.ROOT)))[1]["supports_replace"])
        parent_link = self.agent.ROOT / "alias-dir"
        parent_link.symlink_to(self.target.parent, target_is_directory=True)
        for name in (str(self.target), "../outside", "alias-dir/" + self.target.name,
                     str(alias.relative_to(self.agent.ROOT)), "other/../" + self.name):
            self.assertEqual(self.write(name, b"invalid", self.start)[0], 400)
        self.assertEqual(self.target.read_bytes(), self.original)
        self.target.unlink()
        self.assertEqual(self.write(self.name, b"new", self.start)[0], 409)
        self.assertFalse(self.target.exists())
        self.assertEqual(self.write("no-directory/new", b"new", self.start)[0], 409)
        self.assertFalse((self.agent.ROOT / "no-directory").exists())

    def test_disk_failure_preserves_original(self):
        for method in ("fsync", "replace"):
            with patch.object(self.agent.os, method, side_effect=OSError("disk failure")):
                self.assertEqual(self.write(self.name, b"new", self.start)[0], 400)
            self.assertEqual(self.target.read_bytes(), self.original)

    def test_external_edit_detected_on_readback(self):
        replace = os.replace
        def external_edit(*args, **kwargs):
            replace(*args, **kwargs)
            self.target.write_bytes(b"external")
        with patch.object(self.agent.os, "replace", external_edit):
            self.assertEqual(self.write(self.name, b"new", self.start)[0], 409)
        self.assertEqual(self.target.read_bytes(), b"external")


if __name__ == "__main__":
    unittest.main()
