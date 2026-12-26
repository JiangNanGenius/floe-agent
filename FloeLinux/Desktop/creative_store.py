# SPDX-License-Identifier: MPL-2.0
"""Local single-page canvas. No GTK, agent, workspace or transport dependencies."""

from contextlib import closing
from copy import deepcopy
from decimal import Decimal
import base64
from hashlib import sha256
from io import BytesIO
import json
import math
import os
from pathlib import Path
import sqlite3
import stat
import struct
import tempfile
import time
import unicodedata
import uuid
import zipfile

MIB = 1024 * 1024
LIMIT = 32 * MIB
MAX_SIDE = 4096
MAX_PIXELS = 8_000_000
MAX_IMAGES = 16
MAX_NODES = 64
BASE = (1024, 704)


class Problem(ValueError):
    pass


def check(ok, why="invalid"):
    if not ok:
        raise Problem(why)


def new_id():
    return str(uuid.uuid4()).upper()


def valid_id(value):
    check(isinstance(value, str) and str(uuid.UUID(value)) == value.lower())
    return value.lower()


def now():
    return time.time() - 978307200


def digest(data):
    return sha256(data).hexdigest()


def clean(value, length=96, multiline=False):
    check(isinstance(value, str) and 0 < len(value) <= length and value.strip(), "text")
    value.encode("utf-8")
    check(all(unicodedata.category(c) not in ("Cc", "Cf") or
              (multiline and c in "\n\t") or c == "\u200d" for c in value), "text")
    return value


def read_local(path, limit=LIMIT):
    path = Path(path)
    check(path.is_absolute() and path.resolve(strict=True) == path, "local")
    check(stat.S_ISREG(path.stat().st_mode), "local")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(fd)
        check(stat.S_ISREG(info.st_mode), "local")
        check(0 < info.st_size <= limit, "large")
        raw = f.read(limit + 1)
        check(len(raw) == info.st_size)
        return raw


def export_new(path, payload, suffix, cancelled=None):
    path = Path(path)
    check(path.is_absolute() and path.parent.resolve(strict=True) == path.parent, "local")
    check(suffix in (".png", ".floeCanvas") and path.suffix.lower() == suffix.lower(), "extension")
    publish_new(path, payload, cancelled)


def publish_new(path, payload, cancelled=None):
    """Atomically publish complete bytes to a new, explicitly chosen local file."""
    check(path.is_absolute() and path.parent.resolve(strict=True) == path.parent, "local")
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = f.name
        try:
            f.write(payload)
            f.flush()
            os.fsync(f.fileno())
            check(not cancelled or not cancelled.is_set(), "cancelled")
            os.link(tmp, path)  # Atomic publish, never overwrite a selected original.
        finally:
            os.unlink(tmp)


def image(raw, *, strict_orientation=False):
    from PIL import Image, ImageOps
    check(0 < len(raw) <= 12 * MIB, "large")
    # Cap compressed text/profile expansion before invoking Pillow's PNG reader.
    if raw.startswith(b"\x89PNG"):
        offset = 8
        blocks = metadata = 0
        while offset < len(raw):
            length = int.from_bytes(raw[offset:offset+4], "big")
            kind = raw[offset+4:offset+8]
            blocks += 1
            if kind != b"IDAT":
                metadata += length
            check(kind not in (b"zTXt", b"iTXt") and blocks <= 4096 and metadata <= MIB, "image")
            offset += length+12
            check(offset <= len(raw), "image")
            if kind == b"IEND":
                check(offset == len(raw), "image")
    try:
        with Image.open(BytesIO(raw), formats=("PNG", "JPEG")) as src:
            check(max(src.size) <= MAX_SIDE and src.width * src.height <= MAX_PIXELS, "large")
            check(not getattr(src, "is_animated", False), "image")
            fmt = src.format
            src.load()
            if strict_orientation:
                orientation = src.getexif().get(274, 1)
                check(type(orientation) is int and 1 <= orientation <= 8, "image")
            out = ImageOps.exif_transpose(src).convert("RGBA")
            out.info.clear()
            return fmt, out
    except Problem:
        raise
    except Exception as e:
        raise Problem("image") from e


def dumps(obj):
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()


def loads(raw):
    def unique(pairs):
        result = dict(pairs)
        check(len(result) == len(pairs))
        return result
    obj = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    check(type(obj) is dict)
    dumps(obj)  # Reject non-finite numbers and isolated surrogates before persistence.
    return obj


def is_number(x, lower, upper):
    return type(x) in (int, float) and lower <= x <= upper


def rectangle(node):
    p, s = node["position"], node["size"]
    return p["x"], p["y"], s["width"], s["height"]


def only_keys(obj, fields):
    check(type(obj) is dict and obj.keys() <= set(fields.split()), "unsupported")


def validate(board, files):
    only_keys(board, "schemaVersion id name documents selectedDocumentID createdAt updatedAt revision sync "
              "assistantSessions agentConversationIDsByDocument viewports agentConversationID "
              "selectedAssistantSessionID canvasKitState designProjectAuthority workspaceID")
    check(board["schemaVersion"] == 7, "unsupported")
    valid_id(board["id"])
    clean(board["name"])
    check(isinstance(board["documents"], list) and len(board["documents"]) == 1, "unsupported")
    check(all(board.get(k, []) == [] for k in (
        "assistantSessions", "agentConversationIDsByDocument", "viewports")), "unsupported")
    check(all(board.get(k) is None for k in (
        "agentConversationID", "selectedAssistantSessionID", "canvasKitState", "designProjectAuthority",
        "workspaceID")), "unsupported")
    check(type(board.get("revision", 0)) is int and 0 <= board.get("revision", 0) < 2**63 - 1)
    doc = board["documents"][0]
    only_keys(doc, "id name nodes connections strokes pencilDrawingData backgroundStyle createdAt updatedAt")
    check(valid_id(doc["id"]) == valid_id(board["selectedDocumentID"]))
    clean(doc["name"])
    for obj in (board, doc):
        for field in ("createdAt", "updatedAt"):
            check(is_number(obj.get(field, 0), -1e11, 1e11))
    check(doc.get("connections", []) == [] and doc.get("strokes", []) == [] and
          doc.get("pencilDrawingData") is None and doc.get("backgroundStyle", "grid") in
          ("blank", "dots", "grid"), "unsupported")
    check(type(doc["nodes"]) is list and len(doc["nodes"]) <= MAX_NODES, "large")
    ids, names = set(), set()
    text_count = 0
    for n in doc["nodes"]:
        only_keys(n, "id title kind text position size rotation zIndex isLocked asset sourceURLs metadata "
                  "groupID shape generationJobID scene3D createdByRunID")
        only_keys(n["position"], "x y")
        only_keys(n["size"], "width height")
        key = valid_id(n["id"])
        check(key not in ids)
        ids.add(key)
        check(n["kind"] in ("text", "image") and is_number(n.get("rotation", 0), 0, 0) and
              n.get("isLocked", False) is False and n.get("sourceURLs", []) == [] and n.get("metadata", {}) == {}
              and all(n.get(k) is None for k in ("groupID", "shape", "generationJobID",
                                                "scene3D", "createdByRunID")), "unsupported")
        x, y, w, h = rectangle(n)
        check(is_number(x, 0, MAX_SIDE) and is_number(y, 0, MAX_SIDE)
              and is_number(w, 1, MAX_SIDE-x) and is_number(h, 1, MAX_SIDE-y), "large")
        check(type(n["zIndex"]) is int and abs(n["zIndex"]) <= 2**31)
        if n.get("title") is not None:
            check(type(n["title"]) is str and len(n["title"]) <= 512)
        if n["kind"] == "text":
            check(n.get("asset") is None, "unsupported")
            clean(n["text"], 2048, True)
            text_count += len(n["text"])
            check(text_count <= 8192, "large")
        else:
            a = n["asset"]
            only_keys(a, "id localRelativePath contentHash mimeType byteCount license sourceURL cloudRecordName")
            check(a.get("license") is None or isinstance(a["license"], str))
            aid = valid_id(a["id"])
            check(aid not in ids and a.get("sourceURL") is None and a.get("cloudRecordName") is None)
            ids.add(aid)
            path = a["localRelativePath"]
            check(path.startswith("Materials/") and path[10:] in files)
            name = path[10:]
            check(a.get("byteCount", len(files[name])) == len(files[name]))
            check(a.get("contentHash", digest(files[name])) == digest(files[name]))
            mime = "image/png" if name.lower().endswith(".png") else "image/jpeg"
            check(n.get("text", "") == "" and a.get("mimeType", mime) == mime)
            names.add(name)
    extent(board)
    check(names == set(files) and len(names) <= MAX_IMAGES)
    check(sum(map(len, files.values())) <= 28 * MIB, "large")


def same(left, right):
    """JSON equality without treating false as 0 or true as 1."""
    if type(left) in (float, int):
        return type(right) in (float, int) and left == right
    if type(left) is not type(right):
        return False
    if isinstance(left, dict):
        return left.keys() == right.keys() and all(same(left[k], right[k]) for k in left)
    if isinstance(left, list):
        return len(left) == len(right) and all(same(a, b) for a, b in zip(left, right))
    return left == right


def payload_matches(value, outer):
    """Only payload numbers use CanvasKit's lossless literal wrapper."""
    if type(outer) in (int, float):
        if type(value) is not dict or set(value) != {"$floecanvas.rawNumber"}:
            return False
        record = value["$floecanvas.rawNumber"]
        if type(record) is not dict or set(record) != {"literal"}:
            return False
        literal = record["literal"]
        if not isinstance(literal, str) or not 1 <= len(literal) <= 64:
            return False
        number = json.loads(literal, parse_float=Decimal, parse_int=Decimal)
        return isinstance(number, Decimal) and number.is_finite() and number == Decimal(str(outer))
    if type(outer) is dict:
        return (type(value) is dict and value.keys() == outer.keys() and
                all(payload_matches(value[k], outer[k]) for k in outer))
    return same(value, outer)


def verify_projection(board, files, encoded):
    check(type(encoded) is str and 0 < len(encoded) <= MIB, "unsupported")
    kit = loads(base64.b64decode(encoded, validate=True))
    only_keys(kit, "schemaVersion snapshot history receipts")
    check(same(kit["schemaVersion"], 1) and type(kit["receipts"]) is list)
    history = kit["history"]
    only_keys(history, "appliedEntries redoStack undoStack")
    check(all(type(history[k]) is list for k in ("appliedEntries", "redoStack", "undoStack")))
    snap = kit["snapshot"]
    only_keys(snap, "schemaVersion id name selectedPageID metadata pages viewports revision createdAt updatedAt")
    check(same(snap["schemaVersion"], 1) and snap["id"] == board["id"] and
          snap["name"] == board["name"] and snap["selectedPageID"] == board["selectedDocumentID"]
          and snap["viewports"] == [] and snap["createdAt"] == board["createdAt"], "unsupported")
    check(type(snap["pages"]) is list and len(snap["pages"]) == 1, "unsupported")
    meta = snap["metadata"]
    only_keys(meta, "floe.framework.project")
    inner = loads(meta["floe.framework.project"].encode("utf-8"))
    doc = board["documents"][0]
    # The Mac seed snapshot can precede its first outer save by one revision.
    for field in ("updatedAt", "revision"):
        if not doc["nodes"]:
            check(is_number(inner[field], -1e11, 1e11) and is_number(snap[field], -1e11, 1e11))
            inner[field] = board[field]
        else:
            check(same(snap[field], board[field]), "unsupported")
    check(same(inner, board), "unsupported")
    page = snap["pages"][0]
    only_keys(page, "id name background nodes connections strokes scenes flowGraphs groups regions")
    check(page["id"] == doc["id"] and page["name"] == doc["name"] and
          page["background"] == doc["backgroundStyle"], "unsupported")
    check(all(page[k] == [] for k in ("connections", "strokes", "scenes", "flowGraphs", "groups", "regions")),
          "unsupported")
    check(type(page["nodes"]) is list and len(page["nodes"]) == len(doc["nodes"]), "unsupported")
    for n, native in zip(doc["nodes"], page["nodes"]):
        only_keys(native, "id title kind isLocked metadata zIndex frame rotationDegrees content")
        check(native["id"] == n["id"] and native.get("title") == n.get("title") and
              native["kind"] == "content" and native["isLocked"] is False and native["metadata"] == {}
              and same(native["zIndex"], n["zIndex"]) and same(native["rotationDegrees"], 0), "unsupported")
        check(same(native["frame"], {"center": n["position"], "size": n["size"]}), "unsupported")
        content = native["content"]
        only_keys(content, "kind unknownKind payload")
        check(content["kind"] == "unknown" and content["unknownKind"] == "floe.framework.node"
              and payload_matches(content["payload"], n), "unsupported")
    # Neither history nor receipts are executed or restored. Rebuild with fresh ownership.
    check(sum(n["kind"] == "image" for n in doc["nodes"]) == len(files), "unsupported")


class BasicCopy:
    """Verified material and a current page only. Does not retain the native blob."""

    def __init__(self, board, files):
        self.board = board
        self.files = files

    def save(self, library):
        board, _ = blank(self.board["name"])
        page = board["documents"][0]
        old = self.board["documents"][0]
        page["name"] = old["name"]
        page["backgroundStyle"] = old["backgroundStyle"]
        page["nodes"] = deepcopy(old["nodes"])
        return library.commit(board, self.files, 0)


def unpack(raw, *, offer_copy=False):
    # Bound the central directory before ZipFile allocates an entry per record.
    check(22 <= len(raw) <= LIMIT and raw[-22:-18] == b"PK\x05\x06", "invalid")
    disk, start, count, total, length, offset, comment = struct.unpack("<HHHHIIH", raw[-18:])
    check(disk == start == comment == 0 and 2 <= count == total <= MAX_IMAGES + 2
          and offset + length == len(raw) - 22 and length <= 32768)
    # Reject alternate directory records before zipfile interprets offsets.
    check(raw.rfind(b"PK\x05\x06") == len(raw)-22 and raw[-42:-38] != b"PK\x06\x07")
    with zipfile.ZipFile(BytesIO(raw)) as z:
        entries = z.infolist()
        check(len(entries) == count and max(e.header_offset for e in entries) < offset)
        names = set()
        for e in entries:
            key = unicodedata.normalize("NFC", e.filename).casefold()
            check(e.orig_filename == e.filename and key not in names and not e.is_dir()
                  and not e.flag_bits & 1 and stat.S_IFMT(e.external_attr >> 16) in (0, stat.S_IFREG)
                  and e.compress_type in (0, 8))
            names.add(key)
            cap = MIB if key in ("canvas.json", "manifest.json") else 12 * MIB
            check(0 < e.file_size <= cap, "large")
        check(sum(e.file_size for e in entries) <= LIMIT, "large")
        m = loads(z.read("manifest.json"))
        check(m["formatVersion"] == 1 and m["canvasSchemaVersion"] == 7, "unsupported")
        allowed = {"formatVersion", "canvasSchemaVersion", "canvasID", "canvasName", "exportedAt",
                   "canvasByteCount", "canvasSHA256", "materials"}
        check(all(k in allowed or v == [] for k, v in m.items()), "unsupported")
        data = z.read("canvas.json")
        check(len(data) == m["canvasByteCount"] and digest(data) == m["canvasSHA256"], "hash")
        board = loads(data)
        check(valid_id(board["id"]) == valid_id(m["canvasID"]) and board["name"] == m["canvasName"])
        files = {}
        check(type(m.get("materials", [])) is list and len(m.get("materials", [])) == count - 2)
        for item in m.get("materials", []):
            name = clean(item["fileName"], 180)
            check(not name.startswith(".") and not any(c in name for c in "/\\:")
                  and name not in files)
            payload = z.read("materials/" + name)
            check(len(payload) == item["byteCount"] and digest(payload) == item["sha256"], "hash")
            fmt, _ = image(payload)
            check(Path(name).suffix.lower() in ((".png",) if fmt == "PNG" else (".jpeg", ".jpg")), "image")
            files[name] = payload
        if offer_copy and "canvasKitState" in board:
            encoded = board.pop("canvasKitState")
            validate(board, files)
            verify_projection(board, files, encoded)
            return BasicCopy(board, files)
        validate(board, files)
        return board, files


def pack(board, files):
    validate(board, files)
    data = dumps(board)
    check(len(data) <= MIB, "large")
    manifest = dict(formatVersion=1, canvasSchemaVersion=7, canvasID=board["id"],
                    canvasName=board["name"], exportedAt=now(), canvasByteCount=len(data),
                    canvasSHA256=digest(data), childProjects=[], assets=[], materials=[
                        dict(fileName=k, byteCount=len(v), sha256=digest(v)) for k, v in files.items()])
    buf = BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=2) as z:
        z.writestr("canvas.json", data)
        z.writestr("manifest.json", dumps(manifest))
        for name, raw in files.items():
            z.writestr("materials/" + name, raw, compress_type=zipfile.ZIP_STORED)
    check(buf.tell() <= LIMIT, "large")
    return buf.getvalue()


def blank(title):
    title = clean(title.strip())
    t = now()
    page = dict(id=new_id(), name=title, createdAt=t, updatedAt=t, backgroundStyle="blank",
                nodes=[], connections=[], strokes=[])
    return dict(id=new_id(), name=title, schemaVersion=7, documents=[page], selectedDocumentID=page["id"],
                createdAt=t, updatedAt=t, revision=0,
                sync=dict(isEnabled=False, revision=0, pendingReleaseBytes=0)), {}


def add(board, files, *, text=None, raw=None):
    nodes = board["documents"][0]["nodes"]
    i = len(nodes)
    check(i < MAX_NODES, "large")
    x = 36 + i % 3 * 313 + (i // 9) * 4
    y = 36 + (i // 3) % 3 * 210 + (i // 9) * 4
    n = dict(id=new_id(), kind="text", text="", position=dict(x=x, y=y),
             size=dict(width=294, height=178), rotation=0, isLocked=False,
             zIndex=max((n["zIndex"] for n in nodes), default=-1)+1, sourceURLs=[], metadata={})
    if raw is None:
        n["text"] = clean(text, 2048, True)
    else:
        check(len(files) < MAX_IMAGES, "large")
        fmt, src = image(raw)
        buf = BytesIO()
        if fmt == "PNG":
            src.save(buf, "PNG")
        else:
            src.convert("RGB").save(buf, "JPEG", quality=94)
        content = buf.getvalue()
        check(len(content) <= 12 * MIB and sum(map(len, files.values()))+len(content) <= 28*MIB, "large")
        uid = new_id()
        name = uid + (".png" if fmt == "PNG" else ".jpg")
        n["kind"] = "image"
        n["asset"] = dict(id=uid, localRelativePath="Materials/" + name,
                          mimeType="image/" + fmt.lower(), byteCount=len(content), contentHash=digest(content))
        files[name] = content
    nodes.append(n)
    return n["id"]

def extent(board):
    width, height = BASE
    for node in board["documents"][0]["nodes"]:
        x, y, w, h = rectangle(node)
        width = max(width, math.ceil(x + w))
        height = max(height, math.ceil(y + h))
    check(width * height <= MAX_PIXELS, "large")
    return width, height


def move(board, key, dx, dy):
    w, h = extent(board)
    n = next(n for n in board["documents"][0]["nodes"] if n["id"] == key)
    x, y, nw, nh = rectangle(n)
    n["position"] = dict(x=max(0, min(x + dx, w - nw)), y=max(0, min(y + dy, h - nh)))


def hit(board, x, y):
    nodes = sorted(board["documents"][0]["nodes"], key=lambda n: n["zIndex"])
    for n in reversed(nodes):
        left, top, w, h = rectangle(n)
        if left <= x <= left+w and top <= y <= top+h:
            return n["id"]

    return None


def fit(view, size):
    w, h = size
    factor = max(0.001, min(view[0]/w, view[1]/h))
    return factor, (view[0] - w*factor)/2, (view[1] - h*factor)/2


def font_for(size):
    from PIL import ImageFont
    for path in ("/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
                 "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
                 "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"):
        if Path(path).is_file():
            return ImageFont.truetype(path, size)
    raise Problem("font")


def draw_text(draw, text, rect):
    x, y, w, h = rect
    for size in (24, 20, 16, 12):
        font = font_for(size)
        lines = []
        row = ""
        # Check both line length and final shaped bounds before committing.
        for c in text.expandtabs(4):
            if c == "\n":
                lines.append(row)
                row = ""
            elif draw.textlength(row + c, font=font) > w - 8:
                lines.append(row)
                row = c
            else:
                row += c
            if (len(lines)+1)*(size+5) > h:
                break
        else:
            value = "\n".join(lines+[row])
            left, top, right, bottom = draw.multiline_textbbox((0, 0), value, font=font, spacing=4)
            if right-left <= w-8 and bottom-top <= h-8:
                draw.multiline_text((x+4-left, y+4-top), value, font=font, spacing=4, fill="#162638")
                return
    raise Problem("fit")


def render(board, files, selected=None):
    from PIL import Image, ImageDraw
    size = extent(board)
    layer = Image.new("RGB", size, "white")
    draw = ImageDraw.Draw(layer)
    doc = board["documents"][0]
    bg = doc.get("backgroundStyle", "grid")
    if bg == "grid":
        for x in range(0, size[0], 32):
            draw.line((x, 0, x, size[1]), fill="#edf0f4")
        for y in range(0, size[1], 32):
            draw.line((0, y, size[0], y), fill="#edf0f4")
    if bg == "dots":
        for x in range(0, size[0], 32):
            for y in range(0, size[1], 32):
                draw.rectangle((x, y, x+1, y+1), fill="#ccd4df")
    outline = None
    for n in sorted(doc["nodes"], key=lambda n: n["zIndex"]):
        x, y, w, h = map(round, rectangle(n))
        if n["kind"] == "image":
            src = image(files[n["asset"]["localRelativePath"][10:]])[1]
            scale = min(w/src.width, h/src.height)
            im = src.resize((max(1, round(src.width*scale)), max(1, round(src.height*scale))),
                            Image.Resampling.LANCZOS)
            layer.paste(im, (x+(w-im.width)//2, y+(h-im.height)//2), im)
        else:
            draw_text(draw, n["text"], (x, y, w, h))
        if selected == n["id"]:
            outline = (x, y, x+w-1, y+h-1)
    if outline:
        draw.rectangle(outline, outline="#1265c5", width=3)
    buf = BytesIO()
    layer.save(buf, "PNG", compress_level=2)
    return buf.getvalue()


class Library:
    """One private file per library. Updates compare the revision loaded by this window."""

    def __init__(self, folder, cancelled=None):
        self.cancelled = cancelled
        self.folder = Path(folder).absolute()

    def active(self):
        check(not self.cancelled or not self.cancelled.is_set(), "cancelled")

    def connect(self):
        self.active()
        check(self.folder.parent.resolve(strict=True) == self.folder.parent, "local")
        self.folder.mkdir(mode=0o700, exist_ok=True)
        check(self.folder.resolve(strict=True) == self.folder and
              self.folder.stat().st_uid == os.getuid() and not self.folder.stat().st_mode & 0o077, "local")
        path = self.folder / "boards.sqlite"
        for suffix in ("", "-wal", "-shm", "-journal"):
            target = path.with_name(path.name + suffix)
            check(not target.is_symlink() and (not target.exists() or
                  target.is_file() and target.stat().st_nlink == 1), "local")
        db = sqlite3.connect(path, timeout=1.0)
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("CREATE TABLE IF NOT EXISTS boards (id TEXT PRIMARY KEY, name TEXT NOT NULL, "
                   "version INTEGER, deleted INTEGER, modified REAL, payload BLOB)")
        return db

    def rows(self, trash=False, offset=0):
        with closing(self.connect()) as db:
            return db.execute("SELECT id,name,version FROM boards WHERE deleted=? "
                              "ORDER BY modified DESC,id LIMIT 25 OFFSET ?", (trash, offset)).fetchall()

    def load(self, key):
        with closing(self.connect()) as db:
            row = db.execute("SELECT version,payload FROM boards WHERE deleted=0 AND id=? "
                             "AND length(payload)<=?", (key, LIMIT)).fetchone()
            check(row, "changed")
            board, files = unpack(row[1])
            check(board["id"] == key)
            return board, files, row[0]

    def trash(self, key, version, deleted):
        with closing(self.connect()) as db, db:
            update = db.execute("UPDATE boards SET deleted=?, version=version+1, modified=? "
                                "WHERE id=? AND version=? AND deleted=?",
                                (deleted, time.time(), key, version, not deleted))
            check(update.rowcount == 1, "changed")

    def commit(self, board, files, version, selected=None):
        work = deepcopy(board)
        if not version:
            work["id"] = new_id()
            work["sync"] = dict(isEnabled=False, revision=0, pendingReleaseBytes=0)
        t = now()
        work["revision"] = work.get("revision", 0)+1
        work["updatedAt"] = work["documents"][0]["updatedAt"] = t
        data = pack(work, files)
        png = render(work, files, selected)
        with closing(self.connect()) as db, db:
            self.active()
            if not version:
                db.execute("INSERT INTO boards VALUES(?,?,1,0,?,?)",
                           (work["id"], work["name"], time.time(), data))
            else:
                update = db.execute("UPDATE boards SET name=?,version=version+1,modified=?,payload=? "
                                    "WHERE id=? AND version=? AND deleted=0",
                                    (work["name"], time.time(), data, work["id"], version))
                check(update.rowcount == 1, "changed")
        return work, files, version+1, selected, png

    def catalog(self, trash, offset, query):
        """Read snapshots one at a time, without an additional plaintext index."""
        needle=query.strip().casefold()
        results=[]
        with closing(self.connect()) as db:
            candidates=db.execute("SELECT id,name,version,modified FROM boards WHERE deleted=? ORDER BY modified DESC,id",
                                  (trash,))
            for key,title,version,modified in candidates:
                self.active()
                if needle and needle not in title.casefold():
                    row=db.execute("SELECT payload FROM boards WHERE id=? AND length(payload)<=?",(key,LIMIT)).fetchone()
                    if not row:
                        continue
                    try:
                        board,_=unpack(row[0])
                        if not any(needle in n.get("text","").casefold() for n in board["documents"][0]["nodes"]):
                            continue
                    except (ValueError,KeyError,TypeError,zipfile.BadZipFile,OSError):
                        continue
                if offset:
                    offset-=1
                    continue
                results.append((key,title,version,modified))
                if len(results)==25: break
        return results
