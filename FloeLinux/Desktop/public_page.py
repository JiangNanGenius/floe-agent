# SPDX-License-Identifier: MPL-2.0
"""Static HTTPS documents only. No task data, browser profile, cookies or proxy discovery."""

import http.client
from html.parser import HTMLParser
import ipaddress
import json
import re
import socket
import ssl
import sys
from urllib.parse import quote, unquote, urljoin, urlsplit, urlunsplit

LIMIT = 1024 * 1024
MAX_URL = 4096
MAX_TEXT = 65536
MAX_LINKS = 32
PRIVATE = re.compile(
    r"(?:^|[?&;/])(?:auth(?:orization)?|api[-_]?key|(?:access|id|refresh)[-_]?token|token|password|passwd|secret|key|credential|session(?:id)?|signature|sig|code|x-amz-[^=]+|x-goog-[^=]+)=|\bBearer\s+|\bsk-[a-zA-Z0-9_-]{12,}",
    re.I,
)
CONTROL_TEXT = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]")
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069\\]")


class Failure(Exception):
    pass


def public(address):
    ip = ipaddress.ip_address(address)
    if (
        not ip.is_global
        or ip.is_reserved
        or ip.is_multicast
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_unspecified
    ):
        return False
    if ip.version == 6:
        return ip in ipaddress.ip_network("2000::/3") and all(
            ip not in ipaddress.ip_network(block) for block in ("2001::/23", "2002::/16", "3fff::/20")
        )
    return all(ip not in ipaddress.ip_network(block) for block in ("192.0.0.0/24", "192.88.99.0/24"))


def url(value, base=None):
    if not value or len(value) > MAX_URL or CONTROL.search(value):
        raise Failure("address")
    value = value.strip()
    if not value or value.startswith("#") or any(c.isspace() for c in value):
        raise Failure("address")
    if base:
        value = urljoin(base, value)
    elif "://" not in value:
        value = "https://" + value
    try:
        u = urlsplit(value)
        if (
            u.scheme != "https"
            or u.port not in (443, None)
            or "@" in u.netloc
            or not u.hostname
            or "%" in u.netloc
            or u.netloc.endswith(":")
        ):
            raise Failure("address")
        host = u.hostname.encode("idna").decode("ascii").lower().rstrip(".")
        try:
            ip = ipaddress.ip_address(host)
        except ValueError:
            if (
                not re.fullmatch(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}", host)
                or len(host) > 253
                or host.endswith(
                    (".local", ".localhost", ".internal", ".home.arpa", ".onion", ".invalid", ".test", ".lan")
                )
            ):
                raise Failure("address")
        else:
            if not public(host):
                raise Failure("address")
            host = f"[{ip}]" if ip.version == 6 else str(ip)
        raw = u.path + "?" + u.query
        for _ in range(3):
            if CONTROL.search(raw) or PRIVATE.search(raw):
                raise Failure("address")
            raw = unquote(raw, errors="strict").replace("+", " ")
        path = quote(u.path or "/", safe="/%:;@&=+$,~!*'()")
        query = quote(u.query, safe="/?%:;@&=+$,~!*'()")
        value = urlunsplit(("https", host, path, query, ""))
        if len(value) > MAX_URL:
            raise Failure("address")
        return value
    except (ValueError, UnicodeError) as e:
        raise Failure("address") from e


def addresses(host):
    # Validate every answer and connect to the chosen numeric sockaddr without a second lookup.
    items = socket.getaddrinfo(host if ":" in host else host + ".", 443, type=socket.SOCK_STREAM)
    if not items or any(
        fam not in (socket.AF_INET, socket.AF_INET6)
        or not public(addr[0])
        or addr[1] != 443
        or (len(addr) > 3 and addr[3])
        for fam, _, _, _, addr in items
    ):
        raise Failure("address")
    return sorted(items, key=lambda row: row[0] != socket.AF_INET)


class Connection(http.client.HTTPSConnection):
    def connect(self):
        for family, kind, proto, _, address in addresses(self.host):
            sock = socket.socket(family, kind, proto)
            try:
                sock.settimeout(self.timeout)
                sock.connect(address)
                self.sock = self._context.wrap_socket(sock, server_hostname=self.host)
                return
            except ssl.SSLError:
                sock.close()
                raise
            except OSError:
                sock.close()
        raise Failure("network")


BLOCK = {
    "p",
    "div",
    "li",
    "br",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "section",
    "article",
    "main",
    "blockquote",
    "pre",
    "tr",
    "td",
    "hr",
}
HIDE = {
    "script",
    "style",
    "iframe",
    "form",
    "template",
    "noscript",
    "object",
    "svg",
    "canvas",
    "audio",
    "video",
    "button",
    "textarea",
    "select",
    "head",
    "title",
}
VOID = {
    "area",
    "base",
    "br",
    "col",
    "embed",
    "hr",
    "img",
    "input",
    "link",
    "meta",
    "param",
    "source",
    "track",
    "wbr",
}


class Article(HTMLParser):
    def __init__(self, base):
        super().__init__(convert_charrefs=True)
        self.base = base
        self.parts = []
        self.links = {}
        self.hidden = []
        self.anchor = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "body" and self.hidden == ["head"]:
            self.hidden.clear()
        if tag in HIDE or "hidden" in attrs or attrs.get("aria-hidden") == "true":
            if tag not in VOID:
                self.hidden.append(tag)
            return
        if self.hidden:
            return
        if tag in BLOCK:
            self.parts.append("\n")
        if tag == "a" and len(self.links) < MAX_LINKS and "download" not in attrs:
            try:
                link = url(attrs.get("href"), self.base)
                self.anchor = (link, len(self.parts))
            except (ValueError, Failure):
                self.anchor = None

    def handle_endtag(self, tag):
        if self.hidden:
            if tag == self.hidden[-1]:
                self.hidden.pop()
            return
        if tag in BLOCK:
            self.parts.append("\n")
        if tag == "a" and self.anchor:
            link, index = self.anchor
            caption = " ".join("".join(self.parts[index:]).split())[:100]
            if caption:
                self.links[link] = CONTROL_TEXT.sub("", caption)
            self.anchor = None

    def handle_data(self, data):
        if not self.hidden:
            self.parts.append(re.sub(r"\s+", " ", data))


def parse(address, kind, data, charset):
    if charset.lower() not in (
        "utf-8",
        "utf8",
        "us-ascii",
        "iso-8859-1",
        "windows-1252",
        "gb18030",
        "gbk",
        "big5",
    ):
        raise Failure("format")
    content = data.decode(charset, errors="strict").lstrip("\ufeff")
    content = CONTROL_TEXT.sub("", content)
    links = []
    if kind != "text/plain":
        parser = Article(address)
        parser.feed(content)
        parser.close()
        content = "\n\n".join(s.strip() for s in "".join(parser.parts).splitlines() if s.strip())
        links = list(parser.links.items())
        content = CONTROL_TEXT.sub("", content)
    content = content.strip()
    if not content:
        raise Failure("empty")
    return dict(address=address, body=content[:MAX_TEXT], partial=len(content) > MAX_TEXT, links=links)


def fetch(value):
    address = url(value)
    visited = set()
    for _ in range(5):
        if address in visited:
            raise Failure("redirect")
        visited.add(address)
        u = urlsplit(address)
        conn = Connection(u.hostname, 443, timeout=5, context=ssl.create_default_context())
        try:
            conn.request(
                "GET",
                u.path + ("?" + u.query if u.query else ""),
                headers={
                    "Accept": "text/html, text/plain, application/xhtml+xml",
                    "Accept-Encoding": "identity",
                    "User-Agent": "Floe Reader",
                    "Connection": "close",
                },
            )
            with conn.getresponse() as response:
                if response.status in (301, 302, 303, 307, 308):
                    address = url(response.getheader("Location"), address)
                    continue
                if response.status != 200:
                    raise Failure("status")
                headers = response.headers
                kind = headers.get_content_type()
                if (
                    not headers.get("Content-Type")
                    or kind not in ("text/plain", "text/html", "application/xhtml+xml")
                    or headers.get("Content-Disposition")
                    or headers.get("Content-Encoding", "identity").lower() != "identity"
                ):
                    raise Failure("format")
                if response.length is not None and response.length > LIMIT:
                    raise Failure("large")
                raw = response.read(LIMIT + 1)
                if len(raw) > LIMIT:
                    raise Failure("large")
                if response.length:
                    raise Failure("network")
                return parse(address, kind, raw, headers.get_content_charset("utf-8"))
        finally:
            conn.close()
    raise Failure("redirect")


def main():
    import resource

    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    resource.setrlimit(resource.RLIMIT_CPU, (5, 6))
    if sys.platform == "linux":
        resource.setrlimit(resource.RLIMIT_AS, (192 << 20, 192 << 20))
    try:
        page = fetch(sys.stdin.buffer.read(MAX_URL + 1).decode())
    except Failure as exc:
        page = dict(error=str(exc))
    except (TimeoutError, socket.timeout):
        page = dict(error="timeout")
    except UnicodeError:
        page = dict(error="format")
    except Exception:
        page = dict(error="network")
    sys.stdout.buffer.write(json.dumps(page, ensure_ascii=False).encode())


if __name__ == "__main__":
    main()
