#!/usr/bin/python3 -I
# SPDX-License-Identifier: MPL-2.0
"""Offline tools shared by the Linux CLI and GTK. No service or model dependency."""

import argparse
import base64
import hashlib
import json
import math
import os
import re
import stat
import subprocess
import sys
import tempfile
from decimal import Decimal, InvalidOperation
from pathlib import Path
from urllib.parse import quote, unquote

MIB = 1 << 20
LIMITS = {"base64-decode": 2 * MIB, "url-decode": 3 * MIB}
ACTIONS = ("pretty", "compact", "sort", "base64-encode", "base64-decode", "url-encode", "url-decode")


class Problem(ValueError):
    def __init__(self, english, chinese):
        super().__init__(english)
        self.chinese = chinese


def require(ok, en, zh):
    if not ok:
        raise Problem(en, zh)


def bounded(s, size):
    require(isinstance(s, str) and len(s) <= size and len(s.encode()) <= size, "Input too long", "输入过长")
    require("\0" not in s, "Text contains a null character", "文本含空字符")
    return s


NUM = r"(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"
TOKEN = re.compile(NUM + r"|[a-z]+|[()+*/^-]|\s+")
FUNCTIONS = {
    "sqrt": math.sqrt,
    "cbrt": getattr(math, "cbrt", lambda x: math.copysign(abs(x) ** (1 / 3), x)),
    "log": math.log10,
    "ln": math.log,
    "exp": math.exp,
    "sin": math.sin,
    "cos": math.cos,
    "tan": math.tan,
    "asin": math.asin,
    "acos": math.acos,
    "atan": math.atan,
}


def calculate(source, radians=False):
    """Bounded expression parser. Powers associate right and bind above unary minus."""
    expr = bounded(source, 1024).translate(str.maketrans({"π": "pi", "−": "-", "×": "*", "÷": "/"}))
    tokens = TOKEN.findall(expr)
    syntax = ("Check the expression", "请检查算式")
    require("".join(tokens) == expr, *syntax)
    tokens = [v for v in tokens if not v.isspace()]
    require(0 < len(tokens) <= 256, *syntax)
    tokens.append("")
    pos = 0

    def finite(x):
        require(math.isfinite(x), "Number out of range", "数值超出范围")
        return x

    def parse(priority=0, depth=0):
        nonlocal pos
        require(depth < 48 and bool(tokens[pos]), *syntax)
        t = tokens[pos]
        pos += 1
        if t in ("+", "-"):
            x = parse(3, depth + 1) * (-1 if t == "-" else 1)
        elif t in ("pi", "e"):
            x = math.pi if t == "pi" else math.e
        elif t == "(" or t in FUNCTIONS:
            if t != "(":
                require(tokens[pos] == "(", *syntax)
                pos += 1
            x = parse(0, depth + 1)
            require(tokens[pos] == ")", *syntax)
            pos += 1
            if t != "(":
                if t in ("sin", "cos", "tan") and not radians:
                    x = math.radians(x)
                x = finite(FUNCTIONS[t](x))
                if t == "tan":
                    require(abs(x) <= 1e15, "Undefined tangent", "正切无定义")
                if t in ("asin", "acos", "atan") and not radians:
                    x = math.degrees(x)
        else:
            require(bool(re.fullmatch(NUM, t)), *syntax)
            x = finite(float(t))
        while (weight := {"+": 1, "-": 1, "*": 2, "/": 2, "^": 4}.get(tokens[pos], -1)) >= priority:
            op = tokens[pos]
            pos += 1
            y = parse(weight if op == "^" else weight + 1, depth + 1)
            if op == "+":
                x += y
            elif op == "-":
                x -= y
            elif op == "*":
                x *= y
            elif op == "/":
                x /= y
            else:
                x = math.pow(x, y)
            finite(x)
        return x

    try:
        result = parse()
        require(not tokens[pos], *syntax)
        return format(result or 0, ".15g")
    except Problem:
        raise
    except (ArithmeticError, ValueError):
        raise Problem("Undefined or out of range", "无定义或超出范围") from None


# Symbols follow EverydayMeasurements.swift. Preserve the case of storage units.
UNITS = {
    "length": {
        "mm": 0.001,
        "cm": 0.01,
        "m": 1,
        "km": 1000,
        "in": 0.0254,
        "ft": 0.3048,
        "yd": 0.9144,
        "mi": 1609.344,
    },
    "area": {
        "mm²": 0.000001,
        "cm²": 0.0001,
        "m²": 1,
        "km²": 1e6,
        "ha": 10000,
        "ft²": 0.09290304,
        "ac": 4046.8564224,
    },
    "volume": {
        "mL": 0.000001,
        "L": 0.001,
        "cm³": 0.000001,
        "m³": 1,
        "ft³": 0.028316846592,
        "gal": 0.003785411784,
    },
    "temperature": {"°C": 1, "°F": 1, "K": 1},
    "pressure": {
        "Pa": 1,
        "kPa": 1000,
        "bar": 100000,
        "atm": 101325,
        "psi": 6894.757293168,
        "mmHg": 133.322387415,
    },
    "mass": {"mg": 0.000001, "g": 0.001, "kg": 1, "t": 1000, "oz": 0.028349523125, "lb": 0.45359237},
    "speed": {"m/s": 1, "km/h": 1 / 3.6, "mph": 0.44704, "kn": 0.514444, "ft/s": 0.3048},
    "time": {"ms": 0.001, "s": 1, "min": 60, "h": 3600, "d": 86400, "wk": 604800},
    "storage": {
        "B": 1,
        "kB": 1000,
        "MB": 10**6,
        "GB": 10**9,
        "TB": 10**12,
        "KiB": 1024,
        "MiB": 2**20,
        "GiB": 2**30,
        "TiB": 2**40,
    },
}


def convert(value, source, target):
    value = bounded(value, 128).strip().replace("−", "-")
    require(re.fullmatch("[+-]?" + NUM, value), "Enter a number", "请输入数值")
    table = next((g for g in UNITS.values() if source in g and target in g), None)
    require(table, "Units do not match", "单位类别不一致")
    try:
        n = Decimal(value)
        require(-308 <= n.adjusted() <= 308, "Number out of range", "数值超出范围")
        if table is UNITS["temperature"]:
            c = (n - 32) * 5 / 9 if source == "°F" else n - Decimal("273.15") if source == "K" else n
            require(c >= Decimal("-273.15"), "Below absolute zero", "低于绝对零度")
            out = c * 9 / 5 + 32 if target == "°F" else c + Decimal("273.15") if target == "K" else c
        else:
            out = n * Decimal(str(table[source])) / Decimal(str(table[target]))
        require(abs(out) <= 10**15 and (not out or float(out) != 0), "Result out of range", "结果超出范围")
        return format(float(out) or 0, ".15g")
    except InvalidOperation:
        raise Problem("Enter a number", "请输入数值") from None


class Number(str):
    """Keep the exact input token, including large integers and decimal precision."""


def json_text(raw, action):
    def reject(*_):
        raise Problem("Invalid JSON number", "JSON 数字无效")

    def unique(pairs):
        obj = dict(pairs)
        require(len(obj) == len(pairs), "Duplicate key", "键名重复")
        return obj

    try:
        data = json.loads(
            raw, parse_int=Number, parse_float=Number, parse_constant=reject, object_pairs_hook=unique
        )
    except json.JSONDecodeError as e:
        raise Problem(f"Line {e.lineno}, column {e.colno}", f"第 {e.lineno} 行，第 {e.colno} 列") from None
    except RecursionError:
        raise Problem("Too deeply nested", "嵌套过深") from None
    output = bytearray()

    def emit(text):
        output.extend(text.encode())
        require(len(output) <= 8 * MIB, "Result too large", "结果过大")

    pretty = action != "compact"

    def render(obj, level):
        if not isinstance(obj, (list, dict)):
            emit(obj if type(obj) is Number else json.dumps(obj, ensure_ascii=False))
            return
        require(level < 128, "Too deeply nested", "嵌套过深")
        mapping = isinstance(obj, dict)
        emit("{" if mapping else "[")
        items = sorted(obj) if mapping and action == "sort" else obj
        for index, v in enumerate(items):
            if index:
                emit(",")
            if pretty:
                emit("\n" + "  " * (level + 1))
            if mapping:
                emit(json.dumps(v, ensure_ascii=False))
                emit(": " if pretty else ":")
            render(obj[v] if mapping else v, level + 1)
        if pretty and obj:
            emit("\n" + "  " * level)
        emit("}" if mapping else "]")

    render(data, 0)
    return output.decode()


def transform(raw, action):
    require(action in ACTIONS, "Unknown operation", "操作无效")
    try:
        bounded(raw, LIMITS.get(action, MIB))
        require(raw, "Enter text", "请输入文本")
        if action in ("pretty", "compact", "sort"):
            return json_text(raw, action)
        if action == "base64-encode":
            return base64.b64encode(raw.encode()).decode()
        if action == "base64-decode":
            data = base64.b64decode(raw, validate=True)
            require(base64.b64encode(data).decode() == raw, "Invalid Base64", "Base64 无效")
            result = data.decode()
        elif action == "url-encode":
            return quote(raw, safe="")
        else:
            require(not re.search(r"%(?![a-fA-F0-9]{2})", raw), "Invalid percent escape", "百分号编码无效")
            result = unquote(raw, errors="strict")
        return bounded(result, MIB)
    except Problem:
        raise
    except (ValueError, UnicodeError):
        raise Problem("Invalid encoding or UTF-8", "编码或 UTF-8 无效") from None


HEX = r"[a-fA-F0-9]{64}"


def expected(text, filename):
    """Manifest entries are labels only. Never open paths from the clipboard."""
    if not text:
        return None
    bounded(text, MIB)
    if re.fullmatch(HEX, text.strip()):
        return text.strip().lower()
    hits = []
    for line in text.splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        gnu = re.fullmatch(f"({HEX}) [ *](.+)", line)
        bsd = re.fullmatch(r"SHA-?256 \((.+)\) = (" + HEX + ")", line)
        require(gnu or bsd, "Invalid SHA-256 list", "校验清单格式无效")
        name, digest = bsd.groups() if bsd else gnu.groups()[::-1]
        if name.rsplit("/", 1)[-1] == filename:
            hits.append(digest.lower())
    require(hits, "Filename not listed", "清单没有此文件")
    require(len(hits) == 1, "Ambiguous filename", "清单中有多个同名文件")
    return hits[0]


def checksum(path, manifest="", cancel=None, progress=None):
    path = Path(path)
    wanted = expected(manifest, path.name)

    def check():
        require(not cancel or not cancel.is_set(), "Cancelled", "已取消")

    def version(st):
        require(stat.S_ISREG(st.st_mode), "Choose a regular file", "请选择普通文件")
        return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)

    check()
    original = version(path.lstat())
    digest = hashlib.sha256()
    count = 0
    changed = ("File changed. Retry.", "文件已更改，请重试")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), "rb", buffering=0) as stream:
        require(version(os.fstat(stream.fileno())) == original, *changed)
        while count < original[2]:
            check()
            block = stream.read(min(MIB, original[2] - count))
            require(block, *changed)
            count += len(block)
            digest.update(block)
            if progress:
                progress(count, original[2])
        check()
        require(
            not stream.read(1) and version(os.fstat(stream.fileno())) == original == version(path.lstat()),
            *changed,
        )
    actual = digest.hexdigest()
    return actual, None if not wanted else actual == wanted


QR = Path("/usr/bin/qrencode")
LEVELS = ("L", "M", "Q", "H")


def has_qr():
    try:
        info = QR.lstat()
        return (
            stat.S_ISREG(info.st_mode)
            and info.st_uid == 0
            and not info.st_mode & 0o022
            and os.access(QR, os.X_OK)
        )
    except OSError:
        return False


def qr_png(text, level="M", scale=8):
    require(has_qr(), "Install qrencode", "请安装 qrencode")
    bounded(text, 1024)
    require(
        text and level in LEVELS and type(scale) is int and 1 <= scale <= 64,
        "Invalid QR settings or text",
        "请检查二维码设置或文本",
    )

    def render(size):
        try:
            process = subprocess.run(
                [str(QR), "-8", "-t", "PNG", "-l", level, "-s", str(size), "-m", "4", "-o", "-"],
                input=text.encode(),
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=6,
                env={"LC_ALL": "C"},
            )
        except (OSError, subprocess.TimeoutExpired):
            raise Problem("Could not generate QR code", "二维码生成失败") from None
        png = process.stdout
        require(
            not process.returncode and png.startswith(b"\x89PNG\r\n\x1a\n") and len(png) >= 33,
            "Could not generate QR code",
            "二维码生成失败",
        )
        width = int.from_bytes(png[16:20], "big")
        require(0 < width <= 4096 and png[16:20] == png[20:24], "Invalid QR image", "二维码图片无效")
        return png, width

    # Inspect the actual symbol first so an oversized bitmap is never allocated.
    unit, modules = render(1)
    require(modules * scale <= 4096, "Reduce the scale", "请减小倍率")
    if scale == 1:
        return unit
    png, width = render(scale)
    require(width == modules * scale, "Invalid QR scale", "二维码倍率无效")
    return png


def save_png(path, png):
    """Publish one complete local PNG without replacing an existing path."""
    output = Path(path)
    require(output.suffix.lower() == ".png", "Choose a .png file", "请选择 .png 文件名")
    require(png and png.startswith(b"\x89PNG\r\n\x1a\n"), "Generate first", "请先生成二维码")
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix=".floe-qr-") as f:
        f.write(png)
        f.flush()
        os.fsync(f.fileno())
        try:
            os.link(f.name, output)
        except FileExistsError:
            raise Problem("Choose a new filename", "文件已存在，请换一个文件名") from None


def main():
    cli = argparse.ArgumentParser(prog="floe-tools", description="Offline toolbox / 离线工具箱")
    commands = cli.add_subparsers(dest="tool", required=True)
    calc = commands.add_parser("calc", help="Expression on stdin / 标准输入算式")
    calc.add_argument("--radians", action="store_true")
    unit = commands.add_parser("convert", help="Convert a number from stdin / 换算标准输入数值")
    unit.add_argument("source")
    unit.add_argument("target")
    commands.add_parser("units", help="List units / 单位列表")
    commands.add_parser("text", help="UTF-8 on stdin / 标准输入文本").add_argument("action", choices=ACTIONS)
    sha = commands.add_parser("sha256", help="Check a local file / 校验本地文件")
    sha.add_argument("path")
    sha.add_argument(
        "--check", action="store_true", help="Read digest or manifest on stdin / 标准输入摘要或清单"
    )
    if has_qr():
        qr = commands.add_parser("qr", help="PNG from UTF-8 stdin / 标准输入生成二维码")
        qr.add_argument("--level", choices=LEVELS, default="M")
        qr.add_argument("--scale", type=int, default=8)
        qr.add_argument("--output", required=True, type=Path)
    args = cli.parse_args()

    def read(size=MIB):
        return bounded(sys.stdin.buffer.read(size + 1).decode(), size)

    if args.tool == "qr":
        save_png(args.output, qr_png(read(1024), args.level, args.scale))
    elif args.tool == "units":
        for name, g in UNITS.items():
            print(name, *g)
    elif args.tool == "calc":
        print(calculate(read(1024), args.radians))
    elif args.tool == "convert":
        print(convert(read(128), args.source, args.target))
    elif args.tool == "text":
        sys.stdout.buffer.write(transform(read(LIMITS.get(args.action, MIB)), args.action).encode())
    else:
        raw = read() if args.check else ""
        require(not args.check or raw.strip(), "Enter a digest", "请输入摘要")
        digest, match = checksum(args.path, raw)
        print(digest)
        if match is False:
            print("Mismatch / 不一致", file=sys.stderr)
            return 1
        if match:
            print("Match / 一致", file=sys.stderr)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Problem as exc:
        print(str(exc), "/", exc.chinese, file=sys.stderr)
        sys.exit(2)
    except (OSError, UnicodeError, MemoryError, OverflowError):
        print("Check the file or input / 请检查文件或输入", file=sys.stderr)
        sys.exit(2)
