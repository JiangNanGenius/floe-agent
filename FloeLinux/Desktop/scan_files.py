# SPDX-License-Identifier: MPL-2.0
"""Local codecs and create-only output for the Swift document session."""

from io import BytesIO
import math
import os
from pathlib import Path
import stat
import zlib

import creative_store as store
from document_preview import publish_copy
from floe_tools import Problem


class Output(BytesIO):
    def write(self, data):
        if self.tell() + len(data) > 64 * store.MIB:
            raise Problem("The export exceeds 64 MB.", "导出文件超过 64 MB。")
        return super().write(data)


def encode(pages, images, export, check_current):
    """Only the host chooses the order, page identity and media boxes."""
    by_id = {page["id"]: page for page in pages}
    keys = export["pageIDs"]

    def raster(key):
        check_current()
        page, image = by_id[key], images[key]
        store.check(image.mode == "RGBA" and image.size == (page["width"], page["height"]))
        return image

    with Output() as output:
        if export["format"] == "png":
            store.check(len(keys) == 1)
            raster(keys[0]).save(output, "PNG")
        else:
            store.check(export["format"] == "pdf" and keys)
            from PIL.PdfParser import PdfParser, PdfName, PdfDict
            with PdfParser(f=output, mode="w+b") as pdf:
                pdf.start_writing()
                pdf.write_header()
                for _ in keys:
                    pdf.pages.append(pdf.next_object_id(0))
                pdf.write_catalog()
                for index, key in enumerate(keys):
                    image = raster(key)
                    w, h = by_id[key]["pageWidth"], by_id[key]["pageHeight"]
                    store.check(all(math.isfinite(v) and v > 0 for v in (w, h)))
                    # A separate soft mask avoids RGBA/JPX channel shifts in some viewers.
                    spec = dict(Type=PdfName("XObject"), Subtype=PdfName("Image"),
                                Width=image.width, Height=image.height, BitsPerComponent=8,
                                Filter=PdfName("FlateDecode"))
                    alpha = image.getchannel("A")
                    if alpha.getextrema() != (255, 255):
                        spec["SMask"] = pdf.write_obj(None, ColorSpace=PdfName("DeviceGray"),
                                                      stream=zlib.compress(alpha.tobytes()), **spec)
                    check_current()
                    rgb = zlib.compress(image.convert("RGB").tobytes(), 3)
                    picture = pdf.write_obj(None, ColorSpace=PdfName("DeviceRGB"), stream=rgb, **spec)
                    draw = pdf.write_obj(None, stream=b"q %.8f 0 0 %.8f 0 0 cm /Im Do Q\n" % (w, h))
                    pdf.write_page(index, MediaBox=[0, 0, w, h], Contents=draw,
                                   Resources=PdfDict(XObject=PdfDict(Im=picture)))
                pdf.write_xref_and_trailer()
        check_current()
        store.check(output.tell() > 0)
        return output.getvalue()


def read_image(path, check_current, stamp=None):
    check_current()
    stamp = stamp or path.lstat()
    store.check(stat.S_ISREG(stamp.st_mode))
    raw = store.read_local(path, 12 * store.MIB)
    check_current()
    image = store.image(raw, strict_orientation=True)[1]
    after = path.lstat()
    store.check(os.path.samestat(stamp, after) and stat.S_ISREG(after.st_mode)
                and stamp.st_ctime_ns == after.st_ctime_ns and stamp.st_size == len(raw)
                and path.resolve(strict=True) == path)
    check_current()
    # Keep exactly the reported, tightly packed raster, independent of decoder padding.
    from PIL import Image
    pixels = image.tobytes()
    stride, remainder = divmod(len(pixels), image.height)
    store.check(not remainder and stride == image.width * 4)
    packed = Image.frombuffer("RGBA", image.size, pixels, "raw", "RGBA", stride, 1)
    return packed, stride, len(raw)


class Target:
    """Capture the chooser's directory and check it again before committing."""

    def __init__(self, path, kind):
        self.path = Path(path)
        store.check(kind in ("pdf", "png") and self.path.suffix.lower() == "." + kind)
        parent = self.path.parent
        store.check(parent.is_absolute() and parent.resolve(strict=True) == parent)
        self.directory = parent.lstat()
        store.check(stat.S_ISDIR(self.directory.st_mode))

    def save(self, content, check_current, claim):
        check_current()
        parent, name = self.path.parent, self.path.name
        fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        claimed = False

        def validate():
            store.check(parent.resolve(strict=True) == parent and
                        os.path.samestat(parent.lstat(), self.directory))
            check_current()

        def commit():
            nonlocal claimed
            validate()
            claim()
            claimed = True
            validate()

        try:
            store.check(os.path.samestat(os.fstat(fd), self.directory))
            validate()
            if os.path.lexists(self.path):
                raise FileExistsError()
            device, inode = publish_copy(fd, name, content, before_link=commit)
            validate()
            leaf = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            with os.fdopen(leaf, "rb") as f:
                stamp = os.fstat(leaf)
                store.check(stat.S_ISREG(stamp.st_mode) and (stamp.st_dev, stamp.st_ino) == (device, inode))
                store.check(f.read(len(content) + 1) == content)
                after = self.path.lstat()
                store.check(os.path.samestat(stamp, after) and stamp.st_ctime_ns == after.st_ctime_ns)
                validate()
        except FileExistsError as exc:
            raise Problem("Choose a new filename.", "文件已存在，请换一个文件名。") from exc
        except Exception as exc:
            if claimed:
                raise Problem("Check the destination. Saving was not confirmed.",
                              "无法确认是否保存，请检查目标位置。") from exc
            raise
        finally:
            os.close(fd)
