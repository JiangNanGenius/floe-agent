# SPDX-License-Identifier: MPL-2.0
"""Bounded local text and Office body projection. Only the new-file publishers perform file IO."""

from dataclasses import dataclass
from io import BytesIO
import math
import os
import posixpath
import re
import secrets
import stat
import struct
import unicodedata
from xml.etree import ElementTree as ET
from xml.parsers import expat
from xml.sax.saxutils import escape
import zipfile


MIB = 1024 * 1024
MAX_OFFICE = 16 * MIB
MAX_TEXT = 128 * 1024
MAX_FIELDS = 2000
MAX_VIEW = 128 * 1024
XML = "{http://schemas.openxmlformats.org/"
W = XML + "wordprocessingml/2006/main}"
S = XML + "spreadsheetml/2006/main}"
P = XML + "presentationml/2006/main}"
A = XML + "drawingml/2006/main}"
OPC = XML + "package/2006/relationships}"
CT = XML + "package/2006/content-types}"
REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
RID = "{" + REL + "}id"
MIME = "application/vnd.openxmlformats-officedocument."
MAIN = {
    "docx": (W+"document", "wordprocessingml.document.main+xml"),
    "xlsx": (S+"workbook", "spreadsheetml.sheet.main+xml"),
    "pptx": (P+"presentation", "presentationml.presentation.main+xml"),
}
LOCKED = set("""documentProtection writeProtection workbookProtection sheetProtection
    writeReserved modifyVerifier fileSharing trackRevisions fldChar instrText sdt ins del
    AlternateContent externalReferences dataValidations mergeCells pivotTableDefinition
    calcChain moveFrom moveTo""".split())
BLOCKED_NAME = re.compile(
    r"(^\.|~$|(?:credential|secret|password|token|api[-_]?key|id_rsa|id_ed25519)|\.(?:pem|p12|pfx|key|kdbx|env|jks)$)",
    re.I,
)


def _check(value, message="Invalid document"):
    if not value:
        raise ValueError(message)


def _valid_text(value):
    return isinstance(value, str) and not re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\ufffe\uffff]", value)


def _flag(value):
    return value is not None and value.lower() not in ("0", "false", "off")


def _number(value, minimum=0, maximum=1048576):
    _check(re.fullmatch(r"[0-9]{1,10}", value or ""))
    n = int(value)
    _check(minimum <= n <= maximum)
    return n


def _xml(data, budget):
    # Track byte offsets to edit only the targeted text, preserving namespaces,
    # formatting, extension markup and all untouched ZIP parts.
    _check(len(data) <= 6*MIB and b"\0" not in data)
    data.decode("utf-8-sig")
    parser = expat.ParserCreate(namespace_separator="}")
    builder = ET.TreeBuilder()
    ranges = {}
    stack = []

    def namespace(prefix, uri):
        _check(len(prefix or "") <= 128 and len(uri or "") <= 512)
        budget[0] -= 1
        _check(budget[0] >= 0)

    def qualified(name):
        _check(len(name) <= 768)
        return "{"+name if "}" in name else name

    def start(name, attrs):
        budget[0] -= 1 + len(attrs)
        _check(budget[0] >= 0 and len(stack) < 64 and len(attrs) <= 128)
        node = builder.start(qualified(name), {qualified(k):v for k,v in attrs.items()})
        stack.append((node, parser.CurrentByteIndex))

    def end(name):
        node, left = stack.pop()
        right = parser.CurrentByteIndex
        if node.tag in (W+"t", A+"t", S+"t", S+"v", S+"c", S+"sst"):
            ranges[node] = (left, right)
        builder.end(qualified(name))

    def forbidden(*_):
        raise ValueError("Unsupported XML")

    parser.XmlDeclHandler = lambda _, enc, __: _check(not enc or enc.lower() in ("utf-8", "utf8"))
    parser.StartDoctypeDeclHandler = parser.EntityDeclHandler = parser.ExternalEntityRefHandler = forbidden
    parser.ProcessingInstructionHandler = forbidden
    parser.StartNamespaceDeclHandler = namespace
    parser.StartElementHandler, parser.EndElementHandler = start, end
    parser.CharacterDataHandler = builder.data
    parser.Parse(data, True)
    return builder.close(), ranges


def _unzip(data):
    _check(22 <= len(data) <= MAX_OFFICE and data[-22:-18] == b"PK\x05\x06")
    disk, first, count, total, length, offset, comment = struct.unpack("<HHHHIIH", data[-18:])
    _check(first == disk == comment == 0 and 1 <= count == total <= 512 and
           offset + length == len(data)-22 and length <= 256*1024 and
           data[-42:-38] != b"PK\x06\x07" and data.rfind(b"PK\x05\x06") == len(data)-22)
    parts = {}
    names = set()
    with zipfile.ZipFile(BytesIO(data)) as archive:
        entries = archive.infolist()
        _check(len(entries) == count and sum(e.file_size for e in entries) <= 48*MIB)
        for info in entries:
            path = info.filename
            key = unicodedata.normalize("NFC", path).casefold()
            _check(path == info.orig_filename and len(path) <= 384 and path.isprintable()
                   and not any(c in path for c in "\\:%?#") and key not in names
                   and all(p not in ("", ".", "..") for p in path.removesuffix("/").split("/")))
            names.add(key)
            _check(info.compress_type in (0, 8) and not info.flag_bits & 1
                   and info.file_size <= min(12*MIB, 256*max(1,info.compress_size)))
            mode = stat.S_IFMT(info.external_attr >> 16)
            if info.is_dir():
                _check(not info.file_size and mode in (0,stat.S_IFDIR))
                continue
            _check(mode in (0,stat.S_IFREG) and not key.endswith((".exe", ".dll"))
                   and not any(x in key for x in ("_xmlsignatures/", "activex/", "embeddings/", "externallinks/")))
            parts[path] = archive.read(info)
            _check(len(parts[path]) == info.file_size)
    return parts


def _relationship(owner, target):
    _check(target and not target.startswith("//") and not any(c in target for c in "\\:%?#"))
    base = "" if target.startswith("/") else posixpath.dirname(owner)
    name = posixpath.normpath(posixpath.join(base, target.removeprefix("/")))
    _check(name != ".." and not name.startswith("../"))
    return name


@dataclass
class Edit:
    part: str
    node: ET.Element
    numeric: bool = False
    cell: object = None


class Office:
    def __init__(self, kind, data):
        self.parts = _unzip(data)
        self.roots, self.ranges, self.types, self.links = {}, {}, {}, {}
        self.fields, self.edits = [], {}
        self.locked = self.truncated = False
        self.length = 0
        budget = [260000]
        self.links_by_owner = {}
        for path, raw in self.parts.items():
            if not path.lower().endswith((".xml", ".rels")):
                continue
            tree, spans = _xml(raw, budget)
            self.roots[path] = tree
            self.ranges.update(spans)
            if any((n.tag.rsplit("}",1)[-1] in LOCKED or n.tag == S+"f") and
                   not (n.tag == S+"workbookProtection" and not n.attrib and not len(n))
                   for n in tree.iter()):
                self.locked = True
            if path.endswith(".rels"):
                self.relationships(path, tree)
        manifest = self.roots["[Content_Types].xml"]
        _check(manifest.tag == CT+"Types")
        defaults = {}
        for part in manifest:
            typ = part.attrib["ContentType"]
            _check(not any(x in typ.lower() for x in ("macroenabled", "digital-signature", "vba", "activex")))
            if part.tag == CT+"Override":
                name = part.attrib["PartName"]
                _check(name.startswith("/") and name[1:] not in self.types)
                self.types[name[1:]] = typ
            else:
                _check(part.tag == CT+"Default")
                ext = part.attrib["Extension"].lower()
                _check(ext not in defaults)
                defaults[ext] = typ
        for path in self.parts:
            if path.lower().endswith(".bin"):
                # Standard Office packages may contain printer settings.
                _check(re.fullmatch(r"(word|ppt|xl)/printerSettings/printerSettings[0-9]+[.]bin",path)
                       and self.types.get(path, defaults.get("bin")) == MIME+MAIN[kind][1].split(".")[0]+".printerSettings"
                       and (REL+"/printerSettings",path) in self.links.values())
        main, = self.targets("", "officeDocument")
        tag, typ = MAIN[kind]
        _check(self.types[main] == MIME+typ and self.roots[main].tag == tag)
        {"docx":self.word, "xlsx":self.sheets, "pptx":self.slides}[kind](main)
        if self.truncated or self.locked:
            self.edits.clear()
            for field in self.fields:
                field["editable"] = False

    def relationships(self, path, tree):
        _check(tree.tag == OPC+"Relationships")
        parent, folder, filename = path.rpartition("_rels/")
        _check(folder and (not parent or parent.endswith("/")))
        owner = "" if path == "_rels/.rels" else parent+filename[:-5]
        _check(not owner or owner in self.parts)
        for rel in tree:
            key = owner, rel.attrib["Id"]
            _check(rel.tag == OPC+"Relationship" and key not in self.links)
            if rel.get("TargetMode", "Internal") != "Internal":
                self.locked = True
                self.links[key] = (None,None)
                continue
            target = _relationship(owner, rel.attrib["Target"])
            _check(target in self.parts)
            rel_type = rel.attrib["Type"]
            self.links[key] = (rel_type,target)
            self.links_by_owner.setdefault((owner,rel_type),[]).append(target)

    def targets(self, owner, kind):
        return self.links_by_owner.get((owner,REL+"/"+kind),[])

    def linked(self, owner, node, kind):
        rel, target = self.links[owner,node.attrib[RID]]
        _check(rel == REL+"/"+kind)
        return target

    def add(self, label, text, edit=None):
        if self.truncated:
            return
        _check(_valid_text(text) and _valid_text(label))
        self.length += len(label.encode())+len(text.encode())+6
        if len(self.fields) >= MAX_FIELDS or self.length > MAX_VIEW:
            self.truncated = True
            return
        ident = str(len(self.fields)+1)
        if (edit and text and len(text) <= 8192 and not len(edit.node)
                and not re.search(r"[\r\n\t]|_[xX][0-9a-fA-F]{4}_",text)):
            self.edits[ident] = edit
        self.fields.append(dict(id=ident, label=label, text=text, editable=ident in self.edits))

    def word(self, main):
        # Exclude direct hidden runs and inherited hidden paragraph/character styles.
        hidden_tags = {W+"vanish", W+"webHidden", W+"specVanish"}
        hidden_styles, based_on, defaults = set(), {}, {}
        styles = self.targets(main, "styles")
        if styles:
            style_part, = styles
            definitions = self.roots[style_part]
            for style in definitions.findall(W+"style"):
                key = style.attrib[W+"styleId"]
                _check(key not in based_on)
                base = style.find(W+"basedOn")
                based_on[key] = base.get(W+"val") if base is not None else None
                if _flag(style.get(W+"default")):
                    defaults[style.get(W+"type")] = key
                if any(n.tag in hidden_tags for n in style.findall(W+"rPr/*")):
                    hidden_styles.add(key)
            resolved = set()
            for key in based_on:
                chain = set()
                while key in based_on and key not in resolved:
                    _check(key not in chain)
                    chain.add(key)
                    if key in hidden_styles:
                        break
                    key = based_on[key]
                if key in hidden_styles:
                    hidden_styles.update(chain)
                resolved.update(chain)

        def hidden_style(node, path, kind):
            style = node.find(path)
            return (style.get(W+"val") if style is not None else defaults.get(kind)) in hidden_styles

        def paragraphs(path, container, prefix):
            parents = {c:n for n in container.iter() for c in n}
            for index, p in enumerate(container.iter(W+"p"),1):
                if self.truncated:
                    return
                if hidden_style(p,W+"pPr/"+W+"pStyle","paragraph"):
                    continue
                runs = []
                for text in p.iter(W+"t"):
                    run = parents[text]
                    hidden = (run.tag != W+"r" or hidden_style(run,W+"rPr/"+W+"rStyle","character")
                              or any(n.tag in hidden_tags for n in run.findall(W+"rPr/*")))
                    ancestor = run
                    while ancestor is not container:
                        if ancestor.tag in (W+"del", W+"moveFrom"):
                            hidden = True
                        if ancestor.tag == W+"p" and ancestor is not p:
                            hidden = True
                        ancestor = parents[ancestor]
                    if not hidden:
                        runs.append(text)
                if not runs:
                    continue
                simple = (len(runs) == 1 and parents[parents[runs[0]]] is p and
                          all(n.tag in (W+"pPr", W+"r") for n in p) and
                          all(c.tag in (W+"rPr", W+"t") for r in p.findall(W+"r") for c in r)
                          and len(list(p.iter(W+"t"))) == 1)
                self.add(prefix+str(index), "".join(n.text or "" for n in runs),
                         Edit(path,runs[0]) if simple else None)
        body = self.roots[main].find(W+"body")
        _check(body is not None)
        paragraphs(main,body,"¶ ")
        seen = set()
        for node in body.iter():
            if node.tag not in (W+"headerReference",W+"footerReference"):
                continue
            header = node.tag == W+"headerReference"
            path = self.linked(main,node,"header" if header else "footer")
            if path not in seen:
                _check(self.roots[path].tag == W+("hdr" if header else "ftr"))
                paragraphs(path,self.roots[path],("Header / 页眉 " if header else "Footer / 页脚 "))
                seen.add(path)

    def slides(self, main):
        seen = set()
        for i, node in enumerate(self.roots[main].findall(P+"sldIdLst/"+P+"sldId"),1):
            path = self.linked(main,node,"slide")
            root = self.roots[path]
            _check(path not in seen and root.tag == P+"sld" and self.types[path] == MIME+"presentationml.slide+xml")
            seen.add(path)
            if root.get("show","1") not in ("1","true"):
                continue
            tree = root.find(P+"cSld/"+P+"spTree")
            _check(tree is not None)

            def shapes(group):
                for sp in group:
                    if sp.tag not in (P+"grpSp",P+"sp"):
                        continue
                    nv = sp.find(P+("nvGrpSpPr" if sp.tag == P+"grpSp" else "nvSpPr")+"/"+P+"cNvPr")
                    if nv is None or _flag(nv.get("hidden")):
                        continue
                    if sp.tag == P+"grpSp":
                        yield from shapes(sp)
                    else:
                        yield sp

            for j, sp in enumerate(shapes(tree),1):
                for k,p in enumerate(sp.findall(P+"txBody/"+A+"p"),1):
                    runs = p.findall(A+"r/"+A+"t")
                    if not runs:
                        continue
                    basic = len(runs)==1 and all(n.tag in (A+"r",A+"pPr",A+"endParaRPr") for n in p)
                    self.add(f"{i} · {j}.{k}", "".join(n.text or "" for n in runs),
                             Edit(path,runs[0]) if basic else None)


    def sheets(self, main):
        pool = []
        links = self.targets(main, "sharedStrings")
        if links:
            self.pool_path, = links
            table = self.roots[self.pool_path]
            _check(table.tag == S+"sst")
            pool = table.findall(S+"si")
        hidden_formats = set()
        styles = self.targets(main, "styles")
        if styles:
            style_path, = styles
            style = self.roots[style_path]
            custom = {n.get("numFmtId") for n in style.findall(S+"numFmts/"+S+"numFmt")
                      if n.get("formatCode","").strip() == ";;;"}
            hidden_formats = {str(i) for i,xf in enumerate(style.findall(S+"cellXfs/"+S+"xf"))
                              if xf.get("numFmtId") in custom}
        seen, names = set(), set()
        for sheet in self.roots[main].findall(S+"sheets/"+S+"sheet"):
            name = sheet.attrib["name"]
            path = self.linked(main, sheet, "worksheet")
            root = self.roots[path]
            _check(0 < len(name) <= 31 and name.casefold() not in names and path not in seen
                   and root.tag == S+"worksheet" and self.types[path] == MIME+"spreadsheetml.worksheet+xml")
            names.add(name.casefold())
            seen.add(path)
            if sheet.get("state","visible") != "visible":
                continue
            hidden = set()
            ranges = 0
            for col in root.findall(S+"cols/"+S+"col"):
                start = _number(col.get("min"), 1, 16384)
                end = _number(col.get("max"), start, 16384)
                ranges += end-start+1
                _check(ranges <= 65536)
                if _flag(col.get("hidden")) or float(col.get("width","1")) == 0:
                    hidden.update(range(start,end+1))
            defaults = root.find(S+"sheetFormatPr")
            zero = defaults is not None and _flag(defaults.get("zeroHeight"))
            last = 0
            for row in root.findall(S+"sheetData/"+S+"row"):
                last = _number(row.get("r"),last+1)
                if (_flag(row.get("hidden")) or float(row.get("ht","1")) == 0 or
                        (zero and "hidden" not in row.attrib)):
                    continue
                columns = set()
                for cell in row.findall(S+"c"):
                    if self.truncated:
                        return
                    address = cell.attrib["r"]
                    match = re.fullmatch(r"([A-Z]{1,3})([1-9][0-9]{0,6})",address)
                    _check(match and int(match[2]) == last)
                    col = 0
                    for c in match[1]:
                        col = col*26 + ord(c)-64
                    _check(col <= 16384 and col not in columns)
                    columns.add(col)
                    if col in hidden or cell.get("s","0") in hidden_formats:
                        continue
                    label = name+" · "+address
                    kind = cell.get("t","n")
                    val = cell.find(S+"v")
                    if cell.find(S+"f") is not None:
                        self.add(label, (val.text if val is not None else None) or "Formula / 公式")
                        continue
                    if "cm" in cell.attrib or "vm" in cell.attrib or len(cell)>1:
                        self.locked = True
                    if kind in ("s","inlineStr"):
                        if kind == "s":
                            _check(val is not None)
                            string = pool[_number(val.text, 0, len(pool)-1)]
                            target = Edit(path, val, cell=cell)
                        else:
                            string = cell.find(S+"is")
                            _check(string is not None)
                            target = Edit(path, string.find(S+"t"))
                        raw = string.find(S+"t")
                        if raw is not None:
                            self.add(label, raw.text or "", target if len(string)==1 else None)
                        else:
                            self.add(label, "".join(t.text or "" for t in string.findall(S+"r/"+S+"t")))
                    elif val is not None:
                        numeric = kind == "n" and _finite(val.text) and cell.get("s","0")=="0"
                        self.add(label, val.text or "", Edit(path,val,True) if numeric else None)

    def rewrite(self, updates):
        patches = {}
        shared = False
        for key, value in updates.items():
            edit = self.edits[key]
            _check(value.strip() and len(value) <= 8192 and _valid_text(value)
                   and not re.search(r"[\r\n\t]|_[xX][0-9a-fA-F]{4}_",value))
            if edit.numeric:
                _check(_finite(value))
            elif edit.node.tag in (S+"t",S+"v"):
                _check(value.lstrip()[0] not in "=+-@")
            encoded = escape(value).encode()
            start,end = self.ranges[edit.node]
            data = self.parts[edit.part]
            changes = patches.setdefault(edit.part,[])
            head = _head(data,start)
            _check(start+len(head) <= end and data.startswith(b"</",end)
                   and data.find(b"<",start+len(head),end)<0)
            if edit.cell is not None:
                shared = True
                left,right = self.ranges[edit.cell]
                cell = _head(data,left)
                prefix = re.match(rb"<((?:[\w.-]+:)?)c(?:\s|>)",cell)[1]
                updated, count = re.subn(rb"(\s+t\s*=\s*['\"])s(['\"])",rb"\1inlineStr\2",cell)
                _check(count == 1)
                changes.append((left,left+len(cell),updated))
                replacement = (b"<"+prefix+b"is><"+prefix+b't xml:space="preserve">'+encoded+
                               b"</"+prefix+b"t></"+prefix+b"is>")
                close = data.index(b">",end,right)
                changes.append((start,close+1,replacement))
            else:
                if edit.node.tag in (W+"t",S+"t") and value != value.strip():
                    if b"xml:space" in head:
                        head = re.sub(rb"""xml:space\s*=\s*['"]default['"]""",b'xml:space="preserve"',head)
                    else:
                        head = head[:-1]+b' xml:space="preserve">'
                changes.append((start,end,head+encoded))
        if shared:
            # Counts are optional. Do not rewrite shared text used by other cells.
            path = self.pool_path
            start,_ = self.ranges[self.roots[path]]
            head = _head(self.parts[path],start)
            clean = re.sub(rb"""\s+(?:count|uniqueCount)\s*=\s*['"][0-9]+['"]""",b"",head)
            patches[path] = [(start,start+len(head),clean)]
        for path, changes in patches.items():
            raw = self.parts[path]
            offset = 0
            out = BytesIO()
            for start,end,replacement in sorted(changes):
                _check(offset <= start <= end)
                out.write(raw[offset:start])
                out.write(replacement)
                offset = end
            out.write(raw[offset:])
            self.parts[path] = out.getvalue()
        result = BytesIO()
        with zipfile.ZipFile(result,"w",zipfile.ZIP_DEFLATED,compresslevel=3) as archive:
            for path,data in self.parts.items():
                archive.writestr(path,data)
                _check(result.tell() <= MAX_OFFICE)
        return result.getvalue()


def _head(data,start):
    end = data.index(b">",start,start+8192)
    head = data[start:end+1]
    _check(not head.endswith(b"/>") and head.count(b'"')%2 == head.count(b"'")%2 == 0)
    return head


def _finite(value):
    return bool(value and len(value)<=64 and re.fullmatch(
        r"[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]{1,3})?",value)
        and math.isfinite(float(value)))


def _kind(name):
    _check(isinstance(name,str) and name and len(name) <= 4096)
    suffix = os.path.splitext(name)[1][1:].lower()
    return suffix if suffix in MAIN else "text"


def _plain(data):
    _check(isinstance(data,bytes) and len(data)<=MAX_TEXT)
    content = data.decode("utf-8-sig")
    _check(_valid_text(content))
    return content


def _office(kind,data):
    _check(isinstance(data,bytes))
    try:
        return Office(kind,data)
    except Exception:
        # ZIP, Expat and malformed attributes must all report the same safe UI error.
        raise ValueError("Invalid or unsupported document") from None


def preview(name: str, data: bytes) -> dict:
    """Read an authorized snapshot only. Field IDs belong to this exact snapshot."""
    kind = _kind(name)
    if kind == "text":
        text = _plain(data)
        field = dict(id="text", label="Text / 正文", text=text, editable=True)
        return dict(kind=kind, text=text, truncated=False, fields=[field], notice="")
    doc = _office(kind,data)
    text = "\n".join(f"{f['label']}  {f['text']}" for f in doc.fields)
    if doc.truncated:
        notice = "Partial preview · Read only / 内容已截断，仅供预览"
    elif not doc.edits:
        notice = "Body preview · Read only / 正文预览，只读"
    else:
        notice = "Body preview · Edit simple fields only / 正文预览，仅可编辑简单字段"
    return dict(kind=kind, text=text, truncated=doc.truncated, fields=doc.fields, notice=notice)


def render_copy(name: str, data: bytes, updates: dict) -> bytes:
    """Render and re-open a new copy. The caller must still verify the source version."""
    kind = _kind(name)
    _check(type(updates) is dict and 0 < len(updates) <= MAX_FIELDS and
           all(isinstance(k,str) and isinstance(v,str) for k,v in updates.items()))
    if kind == "text":
        source = _plain(data)
        _check(updates.keys()=={"text"} and len(updates["text"]) <= MAX_TEXT)
        value = updates["text"]
        if "\r\n" in source and "\n" not in source.replace("\r\n","") and "\r" not in value:
            value = value.replace("\n","\r\n")
        out = value.encode("utf-8-sig" if data.startswith(b"\xef\xbb\xbf") else "utf-8")
        _check(_plain(out)==value)
        return out
    doc = _office(kind,data)
    _check(updates.keys() <= doc.edits.keys() and sum(len(v) for v in updates.values()) <= MAX_VIEW)
    try:
        out = doc.rewrite(updates)
        expected = [dict(f,text=updates.get(f["id"],f["text"])) for f in doc.fields]
        after = Office(kind,out)
        _check(not after.truncated and after.fields==expected and after.parts==doc.parts)
    except Exception:
        raise ValueError("Unsupported document edit") from None
    return out


def save_copy(dir_fd: int, name: str, data: bytes, *, before_link=None) -> tuple[int, int]:
    """Publish a verified new leaf in the caller's authorized, still-open directory."""
    _check(isinstance(data, bytes) and len(data) <= MAX_OFFICE)
    return publish_copy(dir_fd, name, data, before_link=before_link)


def publish_copy(dir_fd: int, name: str, data: bytes, *, before_link) -> tuple[int, int]:
    """Shared create-only publication for approved local exports."""
    _check(type(dir_fd) is int and dir_fd >= 0 and stat.S_ISDIR(os.fstat(dir_fd).st_mode))
    _check(isinstance(name,str) and name and name.strip()==name and name.isprintable()
           and not any(c in name for c in "/\\:") and not BLOCKED_NAME.search(name)
           and len(name.encode()) <= 255)
    _check(isinstance(data,bytes) and len(data) <= 64 * MIB)
    temp = ".floe-copy-"+secrets.token_hex(16)
    flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
    owner = None
    fd = os.open(temp,flags,0o600,dir_fd=dir_fd)
    try:
        owner = os.fstat(fd)
        with os.fdopen(fd,"w+b",closefd=False) as stream:
            _check(stream.write(data)==len(data))
            stream.flush()
            os.fsync(fd)
            stream.seek(0)
            _check(stream.read(len(data)+1)==data)
            stamp = os.fstat(fd)
            current = os.stat(temp,dir_fd=dir_fd,follow_symlinks=False)
            _check(stat.S_ISREG(current.st_mode) and current.st_nlink==1 and
                   os.path.samestat(stamp,current) and stamp.st_size==len(data))
            if before_link is not None:
                # A slow final stat can outlive the editor's request. Its
                # optional last check must only inspect in-memory state.
                admit = before_link()
                current = os.stat(temp,dir_fd=dir_fd,follow_symlinks=False)
                _check(os.path.samestat(stamp,current) and current.st_nlink==1 and
                       stamp.st_ctime_ns==current.st_ctime_ns and current.st_size==len(data))
                if admit is not None:
                    admit()
            os.link(temp,name,src_dir_fd=dir_fd,dst_dir_fd=dir_fd,follow_symlinks=False)
    finally:
        try:
            current = os.stat(temp,dir_fd=dir_fd,follow_symlinks=False)
            if owner is not None and os.path.samestat(current,owner):
                os.unlink(temp,dir_fd=dir_fd)
        except FileNotFoundError:
            pass
        finally:
            os.close(fd)
    os.fsync(dir_fd)
    return owner.st_dev, owner.st_ino
