# SPDX-License-Identifier: MPL-2.0
"""Explicit peer/project selection for device task commands."""

import base64
import hashlib
import os
import sys
import tempfile
from pathlib import Path

from host import query
from store import check, member, text, uid

ACTIONS = (
    "projects",
    "follow-start",
    "follow-status",
    "follow-control",
    "create",
    "receipt",
    "progress",
    "result",
    "approve",
    "deny",
    "answer",
    "cancel-question",
    "steer",
    "stop",
)


def arguments(sub):
    for action in ACTIONS:
        title = "Cross-device follow-ups / 跨设备项目跟进" if action.startswith("follow-") else "Remote tasks / 远程任务"
        p = sub.add_parser(action, allow_abbrev=False, description=title + " · Beta")
        p.add_argument("--peer", required=True, type=member)
        if action == "projects":
            continue
        p.add_argument("--project", required=True, type=uid)
        p.add_argument("--grant", required=True, type=uid)
        if action.startswith("follow-"):
            if action != "follow-status":
                p.add_argument("--id", required=True, type=uid)
            if action == "follow-start":
                p.add_argument("--kind", required=True, choices=("quote", "brief"))
                p.add_argument("--folder", required=True)
                mode = p.add_mutually_exclusive_group(required=True)
                mode.add_argument("--once", action="store_true")
                mode.add_argument("--daily", action="store_true")
            else:
                p.add_argument("--plan", required=True, type=uid)
                if action == "follow-control":
                    p.add_argument("--change", required=True, choices=("pause", "resume", "stop"))
                    p.add_argument("--revision", required=True, type=int)
                else:
                    p.add_argument("--after")
            continue
        if action not in ("progress", "result"):
            p.add_argument("--id", required=True, type=uid, help="Stable operation UUID / 本次操作的固定 UUID")
        if action not in ("create", "receipt"):
            p.add_argument("--task", required=True, type=uid)
            if action != "progress":
                p.add_argument("--run", required=True, type=uid)
        if action == "progress":
            p.add_argument("--after")
        if action in ("approve", "deny"):
            p.add_argument("--call", required=True)
        if action in ("answer", "cancel-question"):
            p.add_argument("--request", required=True)
        if action == "answer":
            p.add_argument("--question", required=True)
            p.add_argument("--revision", required=True, type=int)
        if action == "result":
            p.add_argument("--path")
            p.add_argument("--output", type=Path, required=True)


class ResultPublished(OSError):
    """The destination link was created. Never retry or remove it here."""


def _receive(request, ref, stream):
    offset = 0
    checksum = hashlib.sha256()
    expected = None
    while True:
        reply = request("result", **ref, offset=offset)
        size = reply["size"]
        check(type(size) is int and offset <= size <= 32 * 1024 * 1024, "tooLarge")
        check(type(reply["offset"]) is int and reply["offset"] == offset)
        pair = (size, reply["digest"])
        check(expected is None or expected == pair, "conflict")
        expected = pair
        data = base64.b64decode(reply["bytes"], validate=True)
        check(len(data) <= 393216 and offset + len(data) <= size and (data or size == offset))
        offset += len(data)
        check(reply["hasMore"] is (offset < size))
        if stream.write(data) != len(data):
            raise OSError("short write")
        checksum.update(data)
        if offset == size:
            break
    check(checksum.hexdigest() == expected[1], "conflict")
    return dict(size=offset, digest=checksum.hexdigest())


def fetch(request, ref, output):
    # Client-selected local destination, never a path suggested by the peer.
    check(not os.path.lexists(output), "conflict")
    published = False
    try:
        with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as stream:
            temp = Path(stream.name)
            try:
                receipt = _receive(request, ref, stream)
                stream.flush()
                os.fsync(stream.fileno())
                original = os.fstat(stream.fileno())
                check(original.st_size == receipt["size"] and os.path.samestat(original, temp.lstat()), "conflict")
                os.link(temp, output, follow_symlinks=False)
                published = True
            finally:
                temp.unlink()
            # Verify the exact published descriptor, never reopen a possibly
            # replaced destination or ask the peer to send any bytes again.
            stream.seek(0)
            remaining = receipt["size"]
            actual = hashlib.sha256()
            while remaining:
                block = stream.read(min(393216, remaining))
                if not block:
                    raise OSError("incomplete output")
                remaining -= len(block)
                actual.update(block)
            if stream.read(1) or actual.hexdigest() != receipt["digest"]:
                raise OSError("output changed")
        # A different file at the same name must never be opened or removed.
        current = output.lstat()
        if not os.path.samestat(original, current) or current.st_size != original.st_size:
            raise OSError("destination changed")
    except OSError as exc:
        if not published:
            raise
        raise ResultPublished(exc.errno, "output needs verification") from exc
    return receipt


def run(store, args):
    def request(op, **kw):
        body = dict(version=2, operation=op, **kw)
        if op != "directory":
            body.update(projectID=args.project, grantID=args.grant)
        return query(store, action="request", peer=args.peer, operation="deviceTask", request=body)

    def stdin(limit):
        return text(sys.stdin.buffer.read(limit + 1).decode(), limit)

    action = args.action
    if action == "projects":
        return request("directory")
    if action == "follow-start":
        return request(
            "followStart",
            operationID=args.id,
            folder=args.folder,
            kind=args.kind,
            **({"once": True} if args.once else {}),
        )
    if action == "follow-control":
        return request(
            "followControl", operationID=args.id, planID=args.plan, action=args.change, revision=args.revision
        )
    if action == "follow-status":
        result = request(
            "followStatus",
            planID=args.plan,
            **({"after": text(args.after, 160)} if args.after is not None else {}),
        )
        check(type(result["changed"]) is bool and result["changed"] == ("plan" in result))
        check((text(result["nextCursor"], 160) != args.after) == result["changed"])
        if result["changed"]:
            check(uid(result["plan"]["planID"]) == args.plan)
        return result
    if action == "progress":
        extra = {"after": text(args.after, 160)} if args.after is not None else {}
        result = request("progress", conversationID=args.task, **extra)
        check(type(result["changed"]) is bool and result["changed"] == ("detail" in result))
        if result["changed"]:
            check(uid(result["detail"]["conversationID"]) == args.task)
        else:
            check(result["nextCursor"] == args.after)
        return result
    if action == "result":
        ref = dict(conversationID=args.task, runID=args.run)
        if args.path:
            ref["path"] = args.path
        return fetch(request, ref, args.output)
    if action == "receipt":
        return request("receipt", operationID=args.id)
    if action == "create":
        return request("create", operationID=args.id, text=stdin(65536))
    cmd = dict(version=1, operationID=args.id)
    ref = dict(conversationID=args.task, runID=args.run)
    if action == "answer":
        cmd.update(
            operation="answerQuestion",
            target=dict(**ref, requestID=args.request, questionID=args.question, expectedRevision=args.revision),
            answer=dict(selectedOptionIDs=[], freeText=stdin(8192)),
        )
    else:
        cmd.update(**ref, operation=action)
        if action in ("approve", "deny"):
            cmd.update(operation="resolveApproval", callID=args.call, decision=dict(allow=action == "approve"))
        if action == "cancel-question":
            cmd.update(operation="cancelQuestion", requestID=args.request)
        if action == "steer":
            cmd["text"] = stdin(16384)
    return request("control", operationID=args.id, command=cmd)
