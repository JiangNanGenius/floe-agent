"""Run against the actual packaged RemoteAgent on a temporary loopback port.

python3 -B FloeAgent/scripts/tests/studio19_fixture.py
Reuses all compare-and-replace tests and adds connection-loss cases. Never
contacts an enrolled machine or obtains credentials from the running app.
"""
import base64
from http.client import RemoteDisconnected
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    import test_remote_file_replace as fixture
finally:
    sys.path.pop(0)


class StudioRemoteReconnectTests(fixture.RemoteFileReplaceTests):
    def assert_remote(self, expected):
        code, body = self.read(self.name)
        self.assertEqual(code, 200)
        self.assertTrue(body["supports_replace"])
        self.assertEqual(body["sha256"], fixture.digest(expected))
        self.assertEqual(base64.b64decode(body["data_base64"], validate=True), expected)
        self.assertEqual(self.target.read_bytes(), expected)

    def commit_without_receipt(self, data):
        # Drop only the reply after the real Handler has committed the file.
        send = self.agent.Handler._send
        dropped = []

        def drop_reply(handler, code, body):
            if handler.path == "/v1/files/replace" and code == 200:
                dropped.append(body)
                handler.close_connection = True
                return
            return send(handler, code, body)

        with patch.object(self.agent.Handler, "_send", drop_reply):
            with self.assertRaises(RemoteDisconnected):
                self.write(self.name, data, self.start)
        self.assertEqual(dropped, [{"ok": True, "sha256": fixture.digest(data)}])

    def test_committed_write_loses_receipt_and_recovers_by_read(self):
        committed = bytes(range(256)) * 512
        self.commit_without_receipt(committed)
        self.assert_remote(committed)
        # A blind retry with the stale version must not replace the committed file.
        self.assertEqual(self.write(self.name, b"repacked", self.start)[0], 409)
        self.assert_remote(committed)
        new = b"edited while offline"
        self.assertEqual(self.write(self.name, new, fixture.digest(committed))[0], 200)
        self.assert_remote(new)

    def test_disconnect_then_concurrent_edit_rejects_pending_revision(self):
        committed = b"first pending change"
        self.commit_without_receipt(committed)
        other = b"changed by another editor"
        self.assertEqual(self.write(self.name, other, fixture.digest(committed))[0], 200)
        self.assert_remote(other)
        for stale in (self.start, fixture.digest(committed)):
            self.assertEqual(self.write(self.name, b"pending", stale)[0], 409)
        self.assert_remote(other)


if __name__ == "__main__":
    unittest.main()
