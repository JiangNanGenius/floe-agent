#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Synthetic local raster and new-file adapter tests. Poppler is QA-only."""

import io
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Tools"))
from PIL import Image
import document_preview as documents
import scan_files as files


class TestFiles(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name).resolve()
        self.root = self.folder / "output"
        self.root.mkdir()
        self.file = self.root / "pages.pdf"
        self.claim = Mock()
        self.check = Mock()
        self.payload = b"test payload"

    def test_png_upright_full_size(self):
        path = self.root / "input.png"
        original = Image.new("RGBA", (2537, 61), (54, 18, 32, 0))
        original.putpixel((0, 0), (255, 255, 0, 117))
        tags = Image.Exif()
        tags[274] = 6
        original.save(path, exif=tags)
        before = path.read_bytes()
        picture, stride, size = files.read_image(path, self.check)
        self.assertEqual((picture.size, stride, size), ((61, 2537), 244, len(before)))
        self.assertEqual(picture.getpixel((60, 0)), (255, 255, 0, 117))
        out = files.encode([dict(id='a', width=61, height=2537)], {'a': picture},
                           dict(format="png", pageIDs=['a']), self.check)
        with Image.open(io.BytesIO(out)) as copy:
            self.assertEqual(copy.size, picture.size)
            self.assertEqual(copy.tobytes(), picture.tobytes())
            self.assertFalse(copy.getexif())
        self.assertEqual(before, path.read_bytes())

    @unittest.skipUnless(all(shutil.which(c) for c in ("pdfinfo", "pdftocairo")), "needs Poppler")
    def test_pdf_uses_supplied_boxes(self):
        frames = [('3', 320, 240, 459, 'blue'), ('1', 320, 80, 153, 'red'),
                  ('x', 3000, 1, 1, 'yellow'), ('y', 111, 222, 1224, 'green'),
                  ('z', 80, 83, 634.95, 'red')]
        pages = [dict(id=i, width=w, height=h, pageWidth=612, pageHeight=pt)
                 for i, w, h, pt, color in frames]
        images = {i: Image.new("RGBA", (w, h), color) for i, w, h, _, color in reversed(frames)}
        images['y'].paste((17, 20, 50, 0), (0, 0, 80, 222))
        out = files.encode(pages, images, dict(format='pdf', pageIDs=['3','1','x','y','z']), self.check)
        files.Target(self.file, 'pdf').save(out, self.check, self.claim)
        self.claim.assert_called_once_with()
        info = subprocess.check_output(['pdfinfo', '-box', '-f', '1', '-l', '5', str(self.file)]).decode()
        self.assertRegex(info, r'Pages:\s+5\b')
        for i, (_, _, _, pt, _) in enumerate(frames, 1):
            m = re.search(rf'Page\s+{i} size:\s+([\d.]+) x ([\d.]+) pts', info)
            self.assertEqual(float(m[1]), 612)
            self.assertAlmostEqual(float(m[2]), pt, places=2)
        subprocess.run(['pdftocairo','-scale-to','160','-transp','-png',str(self.file),
                        str(self.root/'out')],check=True)
        with Image.open(self.root/'out-4.png') as result:
            self.assertEqual(result.getpixel((10, 80))[3], 0)
            self.assertEqual(result.getpixel((72, 80))[3], 255)
        for n, channel in [(1, 2), (2, 0)]:
            with Image.open(self.root/f'out-{n}.png') as result:
                pixel = result.convert("RGB").getpixel((10, 10))
                self.assertGreater(pixel[channel], 190)
                self.assertLess(sum(pixel) - pixel[channel], 65)

    def test_changed_input(self):
        source = self.root / "original.png"
        Image.new("RGB", (2, 2)).save(source)
        new = self.root / "other.png"
        shutil.copyfile(source, new)
        original = files.store.image

        def replace(*a, **kw):
            new.replace(source)
            return original(*a, **kw)

        with patch.object(files.store, 'image', replace), self.assertRaises(ValueError):
            files.read_image(source, self.check)

    def test_changed_parent(self):
        target = files.Target(self.file, "pdf")
        self.root.rename(self.folder / "previous")
        self.root.mkdir()
        with self.assertRaises(ValueError):
            target.save(self.payload, self.check, self.claim)
        self.claim.assert_not_called()
        self.assertFalse(any(self.root.iterdir()))

    def test_directory_swap_during_claim(self):
        target = files.Target(self.file, "pdf")
        def swap():
            self.root.rename(self.folder/'previous')
            self.root.mkdir()
        with self.assertRaises(files.Problem):
            target.save(self.payload, self.check, swap)
        self.assertFalse(any(self.root.iterdir()))
        self.assertFalse(any((self.folder/'previous').iterdir()))

    def test_staging_replaced_while_claiming(self):
        def replace():
            staging, = self.root.glob(".floe-copy-*")
            staging.unlink()
            staging.write_bytes(b"unrelated")
        with self.assertRaises(files.Problem):
            files.Target(self.file, 'pdf').save(self.payload, self.check, replace)
        self.assertFalse(self.file.exists())
        staging, = self.root.glob(".floe-copy-*")
        self.assertEqual(staging.read_bytes(), b"unrelated")

    def test_claim_not_confirmation(self):
        publish = files.publish_copy
        def replace(*args, **kw):
            result = publish(*args, **kw)
            self.file.write_bytes(b"other")
            return result
        with patch.object(files, 'publish_copy', replace), self.assertRaisesRegex(files.Problem, 'not confirmed'):
            files.Target(self.file, "pdf").save(self.payload, self.check, self.claim)
        self.claim.assert_called_once_with()
        self.assertEqual(self.file.read_bytes(), b'other')

    def test_collision_and_retry(self):
        self.file.write_bytes(b'old')
        with self.assertRaisesRegex(files.Problem, 'new filename'):
            files.Target(self.file, "pdf").save(self.payload, self.check, self.claim)
        self.claim.assert_not_called()
        self.assertEqual(self.file.read_bytes(), b'old')
        path = self.root / 'other.pdf'
        files.Target(path, 'pdf').save(self.payload, self.check, self.claim)
        self.assertEqual(path.read_bytes(), self.payload)
        self.assertEqual(set(self.root.iterdir()), {self.file, path})

    def test_cancel_during_claim(self):
        def invalid():
            self.check.side_effect = RuntimeError
        with self.assertRaises(files.Problem):
            files.Target(self.file, 'pdf').save(self.payload, self.check, invalid)
        self.assertFalse(any(self.root.iterdir()))

    def test_office_limit(self):
        with patch.object(documents, 'MAX_OFFICE', 2), patch.object(documents, 'publish_copy') as writer:
            with self.assertRaises(ValueError):
                documents.save_copy(0, 'result.docx', self.payload)
            writer.assert_not_called()


if __name__ == '__main__':
    unittest.main()
