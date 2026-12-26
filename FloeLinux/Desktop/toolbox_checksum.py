# SPDX-License-Identifier: MPL-2.0
"""Local input and presentation for the shared Swift checksum session."""

from base64 import b64encode
from io import BytesIO
import os
import re
import stat

from floe_tools import MIB, Problem, require
from store import Reject, check, verify_root
from toolbox_panel import Output, contents, dropdown, editor
from toolbox_timer import Channel


ALGORITHMS = {"sha256": ("SHA-256", 64), "sha512": ("SHA-512", 128),
              "sha1": ("SHA-1", 40), "md5": ("MD5", 32), "crc32": ("CRC-32", 8)}
COMPARISONS = {
    "match": ("Checksums match", "校验值一致"),
    "mismatch": ("Checksums do not match", "校验值不一致"),
    "invalid": ("Invalid checksum or list", "校验值或清单格式无效"),
    "missing": ("File not listed", "清单中没有此文件"),
    "ambiguous": ("Multiple entries for this file", "有多个同名条目"),
}
CHANGED = ("File changed. Choose it again.", "文件已更改，请重新选择。")


def identity(info):
    require(stat.S_ISREG(info.st_mode), "Choose a regular file.", "请选择普通文件。")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def current(source, stream=None):
    if source is None:
        return
    path, version = source
    try:
        if stream:
            require(identity(os.fstat(stream.fileno())) == version, *CHANGED)
        require(identity(path.lstat()) == version, *CHANGED)
    except OSError:
        raise Problem(*CHANGED) from None


class UploadChannel(Channel):
    """The host pulls exact offsets and asks for an explicit end of input."""

    def upload(self, action, stream, source, size, cancel, advance):
        offset = 0
        while True:
            check(not cancel.is_set())
            frame = self.exchange(action)
            check(not cancel.is_set())
            maximum = min(size - offset, 65536)
            check(type(frame.get("offset")) is int and type(frame.get("maximumBytes")) is int
                  and frame == {"op": "read", "offset": offset, "maximumBytes": maximum})
            advance(offset, size)
            if not maximum:
                require(not stream.read(1), *CHANGED)
                current(source, stream)
                break
            block = stream.read(maximum)
            require(block, *CHANGED)
            action = {"op": "chunk", "offset": offset, "data": b64encode(block).decode("ascii")}
            offset += len(block)
        check(not cancel.is_set())
        return self.exchange({"op": "chunk", "offset": size, "data": ""})


class ChecksumChannel(UploadChannel):
    argument = "--checksum"
    greeting = {"v": 1, "op": "checksum", "event": "ready"}
    request_limit = MIB
    reply_limit = 4096

    def transfer(self, stream, source, size, algorithm, cancel, advance):
        check(algorithm in ALGORITHMS and not cancel.is_set())
        if not self.proc:
            self.open()
        action = {"op": "begin", "algorithm": algorithm, "kind": "file" if source else "text",
                  "byteCount": size}
        result = self.upload(action, stream, source, size, cancel, advance)
        check(not cancel.is_set() and set(result) == {"algorithm", "byteCount", "hexadecimal"})
        check(result["algorithm"] == algorithm and type(result["byteCount"]) is int
              and result["byteCount"] == size)
        digest = result["hexadecimal"]
        check(len(digest) == ALGORITHMS[algorithm][1] and re.fullmatch("[a-fA-F0-9]+", digest))
        current(source, stream)
        return digest

    def calculate(self, source, text, algorithm, cancel, advance):
        try:
            if source is None:
                require(len(text) <= MIB, "Text exceeds 1 MiB.", "文本超过 1 MiB。")
                with BytesIO(text) as stream:
                    return self.transfer(stream, None, len(text), algorithm, cancel, advance)
            path, version = source
            current(source)
            require(version[2] <= 32 * 1024 * MIB, "File exceeds 32 GiB.", "文件超过 32 GiB。")
            try:
                fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
            except OSError:
                raise Problem(*CHANGED) from None
            with os.fdopen(fd, "rb", buffering=0) as stream:
                current(source, stream)
                return self.transfer(stream, source, version[2], algorithm, cancel, advance)
        except Exception:
            self.close()
            raise

    def compare(self, source, candidate, cancel):
        try:
            check(self.proc and not cancel.is_set())
            current(source)
            result = self.exchange({"op": "compare", "filename": source[0].name if source else "",
                                    "candidate": candidate})
            check(not cancel.is_set() and set(result) == {"comparison"}
                  and result["comparison"] in COMPARISONS)
            return result["comparison"]
        except Exception:
            self.close()
            raise


def available(root):
    try:
        pipe = ChecksumChannel(root, verify_root(root, True))
        try:
            pipe.open()
            result = pipe.exchange({"op": "algorithms"})
            check(result == {"algorithms": list(ALGORITHMS)})
            return pipe.identity, result["algorithms"]
        finally:
            pipe.close()
    except Exception:
        return None


class ChecksumOutput(Output):
    def __init__(self, owner, page):
        self.owner = owner
        super().__init__(owner.ui, page)

    def copy_result(self):
        if self.owner.active() and self.owner.valid():
            super().copy_result()


class ChecksumPage:
    def __init__(self, tool, capability):
        self.tool = tool
        self.jobs = tool.jobs
        self.ui = ui = tool.ui
        tr = ui.tr
        self.pipe = ChecksumChannel(tool.window.root, capability[0])
        self.algorithms = capability[1]
        self.dialog = self.file = self.delay = None
        self.closed = self.invalid_paste = False
        self.version = 0
        page = tool.panels[4]
        row = ui.box(spacing=8)
        self.mode = dropdown(ui, tr("Input", "输入"), (tr("File", "文件"), tr("Text", "文本")))
        self.algorithm = dropdown(ui, tr("Algorithm", "算法"), (ALGORITHMS[k][0] for k in self.algorithms))
        self.run = ui.button(tr("Verify", "校验"), self.start, style="primary")
        self.stop = ui.button(tr("Cancel", "取消"), self.cancel)
        self.stop.set_visible(False)
        for button in (self.mode, self.algorithm, self.run, self.stop):
            row.append(button)
        page.append(row)
        self.picker = ui.box(spacing=8)
        self.picker.append(ui.button(tr("Choose file", "选择文件"), self.pick, "document-open"))
        self.filename = ui.label("", hexpand=True)
        self.picker.append(self.filename)
        page.append(self.picker)
        self.field = ui.box(True, 4)
        self.text = editor(ui, self.field, tr("Text to verify", "待校验文本"))
        self.field.set_visible(False)
        page.append(self.field)
        self.progress = ui.gtk.ProgressBar(visible=False)
        page.append(self.progress)
        self.output = ChecksumOutput(self, page)
        self.digest = ui.label("", wrap=True, selectable=True)
        page.append(self.digest)
        self.prompt = ui.label("", "small", True)
        page.append(self.prompt)
        self.expected = editor(ui, page, tr("Expected checksum", "预期校验值"))
        self.mode.connect("notify::selected", self.changed)
        self.algorithm.connect("notify::selected", self.changed)
        self.text.connect("changed", self.changed)
        self.expected.connect("changed", self.compare)
        self.text.connect("insert-text", self.limit, MIB)
        self.expected.connect("insert-text", self.limit, 128 * 1024)
        self.changed()
        tool.interrupt[4] = self.cancel
        tool.dialog.connect("close-request", self.shutdown)
        tool.dialog.connect("unrealize", self.shutdown)

    def limit(self, buf, _where, text, length, maximum):
        if length <= maximum and len(text.encode()) + len(contents(buf).encode()) <= maximum:
            return
        buf.stop_emission_by_name("insert-text")
        if buf is self.text:
            self.changed()
            self.output.message(self.ui.tr("Text exceeds 1 MiB.", "文本超过 1 MiB。"))
        else:
            self.invalid_paste = True
            self.reset_comparison()
            self.output.message(self.ui.tr(*COMPARISONS["invalid"]))

    def active(self):
        return not self.closed and self.tool.index == 4

    def source(self):
        return self.file if self.mode.get_selected() == 0 else None

    def reset_comparison(self):
        self.comparison = object()
        if self.delay:
            self.ui.glib.source_remove(self.delay)
            self.delay = None

    def clear(self):
        self.version += 1
        self.reset_comparison()
        if self.active() and self.jobs.pending:
            self.jobs.cancel()
        self.digest.set_text("")
        self.output.update()
        self.progress.set_visible(False)
        self.run.set_sensitive(self.source() is not None or self.mode.get_selected() == 1)
        self.stop.set_visible(False)

    def leave(self):
        self.clear()
        if self.dialog:
            self.dialog.close()
        self.jobs.worker.submit(self.pipe.close)

    def shutdown(self, *_):
        if not self.closed:
            self.leave()
            self.closed = True

    def changed(self, *_):
        if self.output.value is not None or (self.active() and self.jobs.pending):
            self.jobs.worker.submit(self.pipe.close)
        self.clear()
        file_mode = self.mode.get_selected() == 0
        self.field.set_visible(not file_mode)
        self.picker.set_visible(file_mode)
        tr = self.ui.tr
        self.prompt.set_text(tr("Expected checksum or SHA-256 list (optional)", "预期校验值或 SHA-256 清单（可选）")
                             if file_mode and self.algorithm.get_selected() == 0 else
                             tr("Expected checksum (optional)", "预期校验值（可选）"))

    def pick(self):
        from toolbox_photo import choose_local
        if not self.active() or self.dialog:
            return
        version = self.version
        tr = self.ui.tr
        choose_local(self, tr("Choose file", "选择文件"), "", "", self.picked,
                     lambda: self.version == version, images_only=False)

    def picked(self, path):
        if path is None or not self.active():
            return
        self.file = None
        self.filename.set_text("")
        self.filename.set_tooltip_text(None)
        self.changed()
        try:
            self.file = path, identity(path.lstat())
        except (OSError, Problem):
            self.output.message(self.ui.tr("Choose a regular local file.", "请选择普通本地文件。"))
            return
        self.filename.set_text(path.name)
        self.filename.set_tooltip_text(str(path))
        self.start()

    def cancel(self):
        if self.active():
            self.leave()
            self.output.message(self.ui.tr("Cancelled", "已取消"))

    def valid(self):
        try:
            self.pipe.verify()
            current(self.source())
            return True
        except (OSError, Reject):
            self.leave()
            self.output.message(self.ui.tr("Reopen the toolbox to verify.", "请重新打开工具箱后校验。"))
            return False
        except Problem as error:
            self.leave()
            self.output.error(error)
            return False

    def start(self):
        if not self.active() or self.dialog:
            return
        self.clear()
        source = self.source()
        if (source is None and self.mode.get_selected() == 0) or not self.valid():
            return
        version = self.version
        algorithm = self.algorithms[self.algorithm.get_selected()]
        text = b"" if source else contents(self.text).encode()
        self.progress.set_fraction(0)
        self.progress.set_visible(True)
        self.run.set_sensitive(False)
        self.stop.set_visible(True)

        def done(value, error):
            if not self.active() or self.version != version or not self.valid():
                return
            self.progress.set_visible(False)
            self.run.set_sensitive(True)
            self.stop.set_visible(False)
            if error:
                self.output.error(error)
                return
            self.output.update(value)
            self.digest.set_text(value)
            self.compare()

        self.jobs.run(lambda event, advance: self.pipe.calculate(source, text, algorithm, event, advance),
                      done, lambda part: self.progress.set_fraction(min(0.99, part)))

    def compare(self, *args):
        if args:
            self.invalid_paste = False
        if not self.active() or self.output.value is None:
            return
        self.reset_comparison()
        self.output.message()
        if not self.valid():
            return
        candidate = contents(self.expected)
        if self.invalid_paste or len(candidate.encode()) > 128 * 1024:
            self.output.message(self.ui.tr(*COMPARISONS["invalid"]))
            return
        if not candidate:
            return
        comparison = self.comparison
        source = self.source()
        if source and any(c == "\\" or ord(c) < 32 for c in source[0].name):
            self.output.message(self.ui.tr("Cannot compare this filename. Copy the checksum instead.",
                                           "此文件名无法比对，可复制校验值。"))
            return

        def finish(value, error):
            if not self.active() or self.comparison is not comparison or not self.valid():
                return
            if error:
                self.output.message(self.ui.tr("Verify again to compare.", "请重新校验后再比对。"))
                return
            self.output.message(self.ui.tr(*COMPARISONS[value]))

        def send():
            if self.comparison is not comparison or not self.active():
                return False
            if self.jobs.pending:
                return True
            self.delay = None
            self.jobs.run(lambda event, _: self.pipe.compare(source, candidate, event), finish)
            return False

        self.delay = self.ui.glib.timeout_add(140, send)
