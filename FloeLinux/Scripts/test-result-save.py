# SPDX-License-Identifier: MPL-2.0
"""Only in the disposable, offline, no-exec QA interpreter. No paired endpoint."""
import argparse
import base64
import errno
import hashlib
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import call, patch

assert __debug__ and sys.platform == "linux" and sys.flags.isolated and sys.dont_write_bytecode
assert os.geteuid() != 0 and os.environ.get("FLOE_DISPOSABLE_QA") == "1"
assert Path.cwd() == Path("/work/app") and not os.access(".", os.W_OK)
DEVICE = Path.cwd() / "Device"
sys.path.insert(0, str(DEVICE))
import client
from store import Reject, uid

for name in ("client", "store", "host"):
    assert Path(sys.modules[name].__file__).resolve(strict=True) == DEVICE / (name + ".py")

CHUNK = 393216
BODY = b"\x00\xff" + b"r" * (CHUNK - 2) + "尾\r\n".encode()
DIGEST = hashlib.sha256(BODY).hexdigest()


class ResultSave(unittest.TestCase):
    def setUp(self):
        base = Path(os.environ["TMPDIR"])
        self.assertEqual(base.resolve(strict=True), base)
        self.assertTrue(base.is_relative_to("/work/lab"))
        holder = tempfile.TemporaryDirectory(dir=base)
        self.addCleanup(holder.cleanup)
        self.folder = Path(holder.name)
        self.dest = self.folder / "result.bin"
        self.store = object()
        parser = argparse.ArgumentParser(allow_abbrev=False)
        client.arguments(parser.add_subparsers(required=True, dest="action"))
        self.args = parser.parse_args([
            "result", "--peer", "a" * 64, "--project", uid(), "--grant", uid(),
            "--task", uid(), "--run", uid(), "--path", "reports/one.bin",
            "--output", str(self.dest),
        ])

    def receive(self, error, offsets):
        a = self.args
        expected, replies = [], []
        for offset in offsets:
            body = dict(version=2, operation="result", projectID=a.project, grantID=a.grant,
                        conversationID=a.task, runID=a.run, path=a.path, offset=offset)
            expected.append(call(self.store, action="request", peer=a.peer, operation="deviceTask", request=body))
            part = BODY[offset:offset + CHUNK]
            replies.append(dict(offset=offset, size=len(BODY), digest=DIGEST,
                                bytes=base64.b64encode(part).decode("ascii"),
                                hasMore=offset + len(part) < len(BODY)))
        with patch.object(client, "query", side_effect=replies) as query:
            if error is None:
                receipt = client.run(self.store, a)
            else:
                with self.assertRaises(error) as caught:
                    client.run(self.store, a)
            self.assertEqual(query.call_args_list, expected)
        return receipt if error is None else caught.exception

    def test_success(self):
        self.assertEqual(self.receive(None, (0, CHUNK)), dict(size=len(BODY), digest=DIGEST))
        self.assertEqual(list(self.folder.iterdir()), [self.dest])
        self.assertEqual(self.dest.read_bytes(), BODY)

    def test_name_taken(self):
        for late in (False, True):
            with self.subTest(late=late):
                original = b"untouched"
                identity = []
                link = os.link

                def occupy():
                    with self.dest.open("xb") as out:
                        out.write(original)
                    identity.append(self.dest.stat())

                def arrive(src, dst, **kw):
                    self.assertEqual(dst, self.dest)
                    self.assertEqual(Path(src).read_bytes(), BODY)
                    occupy()
                    return link(src, dst, **kw)

                if not late:
                    occupy()
                with patch.object(client.os, "link", side_effect=arrive) as publish:
                    if late:
                        exc = self.receive(FileExistsError, (0, CHUNK))
                        self.assertEqual(exc.errno, errno.EEXIST)
                        self.assertNotIsInstance(exc, client.ResultPublished)
                        self.assertEqual(publish.call_count, 1)
                    else:
                        self.assertEqual(str(self.receive(Reject, ())), "conflict")
                        publish.assert_not_called()
                self.assertEqual(len(identity), 1)
                self.assertTrue(os.path.samestat(identity[0], self.dest.stat()))
                self.assertEqual(self.dest.read_bytes(), original)
                self.assertEqual(list(self.folder.iterdir()), [self.dest])
                self.dest.unlink()

    def test_disk_full_during_write(self):
        lengths = []

        def temporary(**kw):
            stream = tempfile.NamedTemporaryFile(**kw)
            write = stream.write

            def limited(data):
                size = write(data if not lengths else data[:1])
                stream.flush()
                lengths.append(size)
                if len(lengths) == 2:
                    raise OSError(errno.ENOSPC, "synthetic full")
                return size

            stream.write = limited
            return stream

        with patch.object(client, "tempfile", SimpleNamespace(NamedTemporaryFile=temporary)), \
                patch.object(client.os, "link", side_effect=AssertionError("early publication")) as publish:
            exc = self.receive(OSError, (0, CHUNK))
            self.assertEqual(exc.errno, errno.ENOSPC)
            self.assertNotIsInstance(exc, client.ResultPublished)
            publish.assert_not_called()
        self.assertEqual(lengths, [CHUNK, 1])
        self.assertEqual(list(self.folder.iterdir()), [])

    def test_cleanup_error_after_link(self):
        leftover = []

        def fail_unlink(path, *args, **kwargs):
            self.assertEqual(path.parent, self.folder)
            self.assertNotEqual(path, self.dest)
            self.assertTrue(path.samefile(self.dest))
            self.assertEqual(self.dest.read_bytes(), BODY)
            leftover.append(path)
            raise OSError(errno.EIO, "synthetic cleanup")

        with patch.object(Path, "unlink", fail_unlink):
            exc = self.receive(OSError, (0, CHUNK))
            self.assertEqual(exc.errno, errno.EIO)
            self.assertIsInstance(exc, client.ResultPublished)
        self.assertEqual(len(leftover), 1)
        self.assertEqual(set(self.folder.iterdir()), {self.dest, leftover[0]})
        self.assertTrue(self.dest.samefile(leftover[0]))
        self.assertEqual(self.dest.stat().st_nlink, 2)
        self.assertEqual(self.dest.read_bytes(), BODY)
        self.assertEqual(hashlib.sha256(self.dest.read_bytes()).hexdigest(), DIGEST)
        leftover[0].unlink()
        self.assertEqual(self.dest.stat().st_nlink, 1)
        self.assertEqual(self.dest.read_bytes(), BODY)

    def test_readback_failed_or_changed_after_link(self):
        for changed in (False, True):
            with self.subTest(changed=changed):
                def temporary(**kw):
                    stream = tempfile.NamedTemporaryFile(**kw)
                    read = stream.read

                    def fault(size):
                        self.assertEqual(list(self.folder.iterdir()), [self.dest])
                        if not changed:
                            raise OSError(errno.EIO, "synthetic read")
                        return b"x" * len(read(size))

                    stream.read = fault
                    return stream

                with patch.object(client, "tempfile", SimpleNamespace(NamedTemporaryFile=temporary)):
                    self.receive(client.ResultPublished, (0, CHUNK))
                self.assertEqual(self.dest.read_bytes(), BODY)
                self.dest.unlink()

    def test_destination_check_error_after_link(self):
        lstat = Path.lstat

        def failed(path):
            if path == self.dest:
                self.assertTrue(path.exists())
                raise OSError(errno.EIO, "synthetic stat", str(path))
            return lstat(path)

        with patch.object(Path, "lstat", failed):
            exc = self.receive(client.ResultPublished, (0, CHUNK))
        self.assertEqual(exc.errno, errno.EIO)
        self.assertEqual(list(self.folder.iterdir()), [self.dest])
        self.assertEqual(self.dest.read_bytes(), BODY)

    def test_replaced_after_link(self):
        link = os.link
        other = b"x" * len(BODY)

        def replace(src, dst, **kw):
            link(src, dst, **kw)
            self.assertEqual(dst.read_bytes(), BODY)
            dst.unlink()
            with dst.open("xb") as file:
                file.write(other)

        with patch.object(client.os, "link", side_effect=replace) as publish:
            self.receive(client.ResultPublished, (0, CHUNK))
            self.assertEqual(publish.call_count, 1)
        self.assertEqual(list(self.folder.iterdir()), [self.dest])
        self.assertEqual(self.dest.read_bytes(), other)


if __name__ == "__main__":
    unittest.main(failfast=True)
