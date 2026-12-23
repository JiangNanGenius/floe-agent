# SPDX-License-Identifier: MPL-2.0
"""One private text turn in temporary.child. No disk, tools, session or replay."""

import http.client
import socket
import ssl
import time
from urllib.parse import quote, urlsplit

import models
from store import Reject, check, decode, encode, text

_PATH = {"chat": "chat/completions", "responses": "responses", "anthropic": "v1/messages"}
_LINE = 256 * 1024
_EVENT = 512 * 1024
_WIRE = 8 * 1024 * 1024
_REPLY = 128 * 1024
_IDLE = 45


def _request(cfg, key, messages):
    cfg = models.validate(cfg)
    provider = cfg["provider"]
    url = urlsplit(cfg["baseUrl"])
    check(isinstance(messages, list) and len(messages) <= 63 and len(messages) % 2 == 1)
    for i, message in enumerate(messages):
        check(type(message) is dict and set(message) == {"role", "content"})
        check(message["role"] == ("assistant" if i % 2 else "user"))
        text(message["content"], _REPLY if i % 2 else 16384)
    check(len(encode(messages)) <= 524288, "tooLarge")
    check(isinstance(key, str) and len(key) <= 8192)
    check(not key or (key.isascii() and key.isprintable() and key == key.strip()))

    # Device model settings are base URLs, unlike the standalone chat CLI.
    path = quote(url.path.rstrip("/"), safe="/%:@!$&'()*+,;=-._~")
    path += "/" + _PATH[provider]
    headers = {"Content-Type": "application/json", "Accept": "text/event-stream",
               "Cache-Control": "no-store", "Connection": "close"}
    body = dict(model=cfg["model"], stream=True)
    if provider == "anthropic":
        headers["anthropic-version"] = "2023-06-01"
        if key:
            headers["x-api-key"] = key
        body.update(messages=messages, max_tokens=4096)
    else:
        if key:
            headers["Authorization"] = "Bearer " + key
        if provider == "responses":
            body.update(input=messages, store=False)
        else:
            body.update(messages=messages, store=False)
    return provider, url, path, headers, encode(body)


def _events(response, deadline):
    total = size = 0
    data = []
    event = ""
    while True:
        check(time.monotonic() < deadline, "timeout")
        line = response.readline(_LINE + 1)
        total += len(line)
        size += len(line)
        check(total <= _WIRE and size <= _EVENT and len(line) <= _LINE, "tooLarge")
        check(line.endswith(b"\n"), "disconnected")
        if total == len(line):
            line = line.removeprefix(b"\xef\xbb\xbf")
        line = line[:-1].removesuffix(b"\r")
        check(b"\r" not in line)
        if not line:
            if data:
                yield event, b"\n".join(data)
            data, event, size = [], "", 0
            continue
        field, _, value = line.partition(b":")
        value = value.removeprefix(b" ")
        if field == b"event":
            event = value.decode("utf-8")
            check(event != "error", "providerFailure")
        elif field == b"data":
            data.append(value)


def _consume(provider, events, emit):
    total = 0
    useful = finished = False
    blocks = {}
    for event, raw in events:
        if provider == "chat" and raw.strip() == b"[DONE]":
            break
        data = decode(raw)
        check(not data.get("error"), "providerFailure")
        kind = data.get("type", event)
        check(not event or event == "message" or event == kind)
        part = ""
        if provider == "chat":
            choices = data["choices"]
            check(type(choices) is list and len(choices) <= 1)
            if not choices:  # final usage frame
                continue
            choice = choices[0]
            check(not finished and choice.get("index", 0) == 0)
            delta = choice.get("delta", {})
            check(delta.get("role", "assistant") == "assistant")
            check(not any(delta.get(k) for k in ("tool_calls", "function_call", "refusal")))
            part = delta.get("content")
            if part is None:
                part = ""
            reason = choice.get("finish_reason")
            check(reason in (None, "stop"), "providerFailure")
            finished = reason == "stop"
        elif provider == "responses":
            check(isinstance(kind, str) and kind.startswith("response."))
            check(kind not in ("response.failed", "response.incomplete", "response.cancelled",
                               "response.refusal.delta", "response.refusal.done"), "providerFailure")
            if kind == "response.completed":
                final = data.get("response", {})
                check(final.get("status", "completed") == "completed" and not final.get("error"))
                check(all(item["type"] in ("message", "reasoning") for item in final.get("output", [])))
                break
            if kind in ("response.output_item.added", "response.output_item.done"):
                check(data["item"]["type"] in ("message", "reasoning"))
            check("_call" not in kind)
            if kind == "response.output_text.delta":
                part = data["delta"]
        else:
            check(kind != "error", "providerFailure")
            if kind == "message_stop":
                check(not blocks, "disconnected")
                break
            if kind == "message_delta":
                reason = data["delta"].get("stop_reason")
                check(reason in (None, "end_turn", "stop_sequence"), "providerFailure")
                finished = reason is not None
            elif kind == "content_block_start":
                block = data["content_block"]
                index = data["index"]
                check(not finished and index not in blocks and len(blocks) < 64)
                check(block["type"] in ("text", "thinking", "redacted_thinking"))
                blocks[index] = block["type"]
                if block["type"] == "text":
                    part = block.get("text", "")
            elif kind == "content_block_delta":
                delta = data["delta"]
                check(not finished and delta["type"] != "input_json_delta")
                if delta["type"] == "text_delta":
                    check(blocks.get(data["index"]) == "text")
                    part = delta["text"]
            elif kind == "content_block_stop":
                del blocks[data["index"]]
        check(isinstance(part, str) and "\0" not in part)
        if part:
            total += len(part.encode())
            check(total <= _REPLY, "tooLarge")
            useful = useful or bool(part.strip())
            emit(part)
    else:
        raise Reject("disconnected")
    check(useful, "providerFailure")


def _turn(cfg, key, messages, emit):
    provider, url, path, headers, body = _request(cfg, key, messages)
    # No default opener, redirects, proxy credentials, cookie jar or TLS key logging.
    if url.scheme == "https":
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.load_default_certs()
        conn = http.client.HTTPSConnection(url.hostname, url.port, timeout=_IDLE, context=context)
    else:
        conn = http.client.HTTPConnection(url.hostname, url.port, timeout=_IDLE)
    deadline = time.monotonic() + 115  # outer owner enforces 120s including DNS and slow reads
    try:
        conn.request("POST", path, body, headers)
        with conn.getresponse() as response:
            check(response.status == 200, "providerFailure")
            check(response.headers.get_content_type() == "text/event-stream", "providerFailure")
            check(response.getheader("Content-Encoding", "identity").lower() == "identity")
            length = response.getheader("Content-Length")
            if length is not None:
                check(length.isdigit() and not response.getheader("Transfer-Encoding"))
                check(int(length) <= _WIRE, "tooLarge")
            _consume(provider, _events(response, deadline), emit)
    finally:
        conn.close()


def stream(cfg, key, messages, emit):
    """Emit only assistant text. Return normally only on a complete, non-empty turn."""
    try:
        return _turn(cfg, key, messages, emit)
    except Reject as exc:
        reason = str(exc) if str(exc) in ("tooLarge", "timeout", "disconnected", "cancelled") else "providerFailure"
    except (TimeoutError, socket.timeout):
        reason = "timeout"
    except (OSError, http.client.HTTPException):
        reason = "disconnected"
    except Exception:
        reason = "providerFailure"
    # Even chained parse/HTTP errors can carry private bytes.
    raise Reject(reason)
