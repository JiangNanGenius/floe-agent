# SPDX-License-Identifier: MPL-2.0
"""Pure text operations on an authorized, chronological snapshot of visible turns."""

from array import array
from io import BytesIO, StringIO
import re
import string
import unicodedata


MAX_BYTES = 8 * 1024 * 1024
MAX_TURNS = 4096
MAX_HITS = 10000
MAX_QUERY = 256
_STATUS = {
    "queued": ("Queued", "排队中"),
    "running": ("Running", "执行中"),
    "waiting": ("Waiting", "等待中"),
    "stopping": ("Stopping", "停止中"),
    "cancelled": ("Cancelled", "已取消"),
    "completed": ("Completed", "已完成"),
    "interrupted": ("Interrupted", "已中断"),
    "failed": ("Failed", "失败"),
}


def _check(ok):
    if not ok:
        raise ValueError("Invalid or oversized conversation")


def _text(value, limit):
    _check(isinstance(value, str) and len(value) <= limit)
    _check(not re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\ud800-\udfff]", value))
    return value


def _visible(turns):
    _check(isinstance(turns, (list, tuple)) and len(turns) <= MAX_TURNS)
    remaining = MAX_BYTES
    for turn in turns:
        _check(isinstance(turn, dict) and isinstance(turn.get("id"), str))
        status = _text(turn.get("status"), 64)
        prompt = _text(turn.get("prompt"), remaining)
        answer = _text(turn.get("answer"), remaining)
        remaining -= len(prompt.encode()) + len(answer.encode())
        _check(remaining >= 0)
        yield prompt, answer, status


def _projection(text):
    # A folded match must begin and end at original character boundaries.
    # Keep a base with its combining marks. Neither half of ß → ss is a hit.
    if text.isascii():
        return text.casefold(), None
    # Most Chinese text and emoji need no offsets table, even on long turns.
    if not any(map(unicodedata.combining, text)):
        simple = text.casefold()
        if len(simple) == len(text) and unicodedata.is_normalized("NFD", simple):
            return simple, None
    folded = StringIO()
    offsets = array("i", [0])
    start = 0
    while start < len(text):
        end = start + 1
        while end < len(text) and unicodedata.combining(text[end]):
            end += 1
            _check(end - start <= 256)
        unit = unicodedata.normalize("NFD", text[start:end])
        part = unicodedata.normalize("NFD", unit.casefold())
        folded.write(part)
        if len(part) > 1:
            offsets.extend([-1] * (len(part) - 1))
        offsets.append(end)
        start = end
    return folded.getvalue(), offsets


def find(turns, query):
    """Return non-overlapping (turn index, field, start, end) in Python str offsets."""
    query = _text(query, MAX_QUERY)
    if not query.strip():
        return []
    needle, _ = _projection(query)
    hits = []
    for index, (prompt, answer, _) in enumerate(_visible(turns)):
        for key, source in (("prompt", prompt), ("answer", answer)):
            haystack, offsets = _projection(source)
            pos = 0
            while True:
                left = haystack.find(needle, pos)
                if left == -1:
                    break
                right = left + len(needle)
                start, end = (left, right) if offsets is None else (offsets[left], offsets[right])
                if start < 0 or end < 0:
                    pos = left + 1
                    continue
                _check(len(hits) < MAX_HITS)
                hits.append((index, key, start, end))
                pos = right
    return hits


def export(turns, title, kind, zh):
    """Encode visible prompts and answers only. Never serialize entire turn objects."""
    _check(kind in ("txt", "md") and type(zh) is bool)
    heading = " ".join(_text(title, 1024).split()) or ("会话" if zh else "Conversation")
    markdown = kind == "md"
    out = BytesIO()

    def write(value):
        data = value.encode("utf-8")
        _check(out.tell() + len(data) <= MAX_BYTES)
        out.write(data)

    if markdown:
        heading = "# " + "".join("\\" + c if c in string.punctuation else c for c in heading)
    write(heading + "\n")
    roles = ("我", "助手") if zh else ("You", "Assistant")
    for i, (prompt, answer, status) in enumerate(_visible(turns), 1):
        label = f"第 {i} 轮" if zh else f"Turn {i}"
        if status in _STATUS:
            label += " · " + _STATUS[status][int(zh)]
        write("\n" + ("## " if markdown else "") + label + "\n")
        for role, body in zip(roles, (prompt, answer)):
            if not body:
                continue
            write("\n" + ("### " if markdown else "") + role + "\n\n")
            # Fenced literal text keeps pasted Markdown, HTML and images inert.
            if markdown:
                longest = max((m.end() - m.start() for m in re.finditer(r"~{3,}", body)), default=2)
                _check(out.tell() + len(body) + 2 * (longest + 1) <= MAX_BYTES)
                fence = "~" * (longest + 1)
                write(fence + "\n")
            write(body)
            if not body.endswith("\n"):
                write("\n")
            if markdown:
                write(fence + "\n")
    _check(turns)
    return out.getvalue()
