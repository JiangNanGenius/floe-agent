#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
import argparse
import base64
import os
import resource
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import client
from data_location import Location
import follow
import models
import workbench
from agent import sandbox_binary
from continuation import access_task, cancel_private, project_changes, resume
from files import export_revision
from host import ERRORS, daemon, query
from link import native, string
from network import validate_address
from store import (
    Reject,
    Store,
    check,
    decode,
    encode,
    endpoint,
    https,
    member,
    text,
    uid,
)
from tasks import Tasks, detail, fields, load

BASE = Path(__file__).resolve().parents[1]


def parse():
    p = argparse.ArgumentParser(
        prog="floe-linux device",
        description="Device Link / 设备互联 · Beta",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""Host / 本机
  init configure serve status diagnose
  list ticket members pair allow unpair
  grant revoke request
Tasks / 任务
  tasks inspect changes export-revision
  cancel-local resume-local
Follow-ups / 项目跟进
  follow-list follow-show follow-stop
Workbench / 工作台
  web {status,pair,on,off,auto}
  ui-grant ui-revoke ui-review ui-answer
  web-project --project UUID --access {off,text,files}
Remote / 远端
  projects create receipt progress result
  follow-start follow-status follow-control
  answer cancel-question approve deny steer stop
""",
        allow_abbrev=False,
    )
    p.add_argument("--state-root", required=True, type=Path)
    sub = p.add_subparsers(dest="action", required=True, metavar="COMMAND")
    link = "Device Link / 设备互联 · Beta"
    follow_help = "Cross-device follow-ups / 跨设备项目跟进 · Beta"
    for name in ("init", "ticket", "members", "status", "diagnose", "list", "tasks"):
        sub.add_parser(name, description=link if name in ("ticket", "members", "list") else None)
    sub.add_parser("follow-list", help="Local follow-ups / 本机跟进计划", description=follow_help)
    for name in ("follow-show", "follow-stop"):
        local = sub.add_parser(name, allow_abbrev=False, description=follow_help)
        local.add_argument("--peer", required=True, type=member)
        local.add_argument("--plan", required=True, type=uid)
        if name == "follow-stop":
            local.add_argument("--revision", required=True, type=int)
    for name in ("inspect", "cancel-local", "resume-local"):
        cmd = sub.add_parser(
            name,
            allow_abbrev=False,
            help={
                "inspect": "Local task status / 本机进度和结果",
                "resume-local": "Review interrupted work before confirming / 先核对中断任务，再确认续办",
                "cancel-local": "Stop a local run / 停止本机任务",
            }[name],
        )
        cmd.add_argument("--task", required=True, type=uid)
        cmd.add_argument("--run", required=True, type=uid)
        if name == "inspect":
            cmd.add_argument("--after")
        elif name == "resume-local":
            cmd.add_argument(
                "--confirm",
                metavar="REVIEW_SHA256",
                help="Review first without this option, then send a new instruction via stdin / 先省略此项核对，再从标准输入提供新指令",
            )
            cmd.add_argument("--id", type=uid)
        else:
            cmd.add_argument("--id", required=True, type=uid)
    changes = sub.add_parser("changes", allow_abbrev=False)
    changes.add_argument("--peer", required=True, type=member)
    changes.add_argument("--project", required=True, type=uid)
    changes.add_argument("--grant", required=True, type=uid)
    changes.add_argument("--offset", type=int, default=0)
    restore = sub.add_parser("export-revision", allow_abbrev=False)
    restore.add_argument("--approval", required=True, type=uid)
    serve = sub.add_parser("serve")
    serve.add_argument("--loopback", action="store_true")
    serve.add_argument("--key-stdin", action="store_true")
    config = sub.add_parser("configure")
    for role in ("center", "executor", "forwarder"):
        config.add_argument("--" + role, choices=["on", "off"])
    for key in ("primary", "backup", "name", "model", "relay"):
        config.add_argument("--" + key)
    config.add_argument("--base-url", dest="baseUrl")
    config.add_argument("--provider", choices=["chat", "responses", "anthropic"])
    for name in ("pair", "unpair", "allow", "grant", "revoke", "request"):
        cmd = sub.add_parser(name, allow_abbrev=False, description=link)
        cmd.add_argument("--peer", required=True, type=member)
        if name == "allow":
            for key in ("remote", "directory", "forward"):
                cmd.add_argument("--" + key, choices=["on", "off"])
        if name in ("grant", "revoke"):
            cmd.add_argument("--project", required=True, type=uid)
        if name == "grant":
            cmd.add_argument("--workspace", required=True, type=Path)
            cmd.add_argument("--name", required=True)
            cmd.add_argument("--files", action="store_true")
            cmd.add_argument("--shell", action="store_true")
        if name == "request":
            cmd.add_argument(
                "--operation", choices=["deviceTask", "deviceNetwork", "remoteControl"], default="deviceTask"
            )
    workbench.arguments(sub)
    client.arguments(sub)
    return p.parse_args()


def main():
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    a = parse()
    check(os.geteuid() != 0, "run as an unprivileged user")
    with Location().session(a.state_root) as root:
        return run(a, root)


def run(a, root):
    op = a.action
    store = Store(root, op == "init")
    library = BASE / "libfloe_link_native.so"
    engine = BASE / "FloeCoreHost"
    peer = getattr(a, "peer", None)
    if op in ("follow-list", "follow-show", "follow-stop"):
        return follow.local(store, a)
    if op in workbench.ACTIONS:
        return workbench.cli(store, a, query)
    if op in client.ACTIONS:
        return client.run(store, a)
    if op == "export-revision":
        return export_revision(store.root, a.approval)
    if op == "changes":
        with store.tx() as db:
            return project_changes(store, db, a)
    if op in ("inspect", "cancel-local", "resume-local"):
        instruction = None
        if op == "resume-local" and a.confirm is not None:
            check(a.id and len(a.confirm) == 64)
            instruction = text(sys.stdin.buffer.read(16385).decode(), 16384)
        with store.tx() as db:
            row = db.execute("SELECT peer FROM tasks WHERE id=? AND run=?", (a.task, a.run)).fetchone()
            check(row, "notShared")
            t = load(db, a.task, row["peer"], local=True)
            grant = access_task(store, db, t)
            if op == "resume-local":
                return resume(store, db, t, grant, a, instruction)
            if op == "cancel-local" and t.get("localOnly"):
                return cancel_private(db, t, a.id)
            if op == "inspect":
                cursor = "c" + str(t["version"])
                if a.after == cursor:
                    return dict(nextCursor=cursor, changed=False)
                return dict(
                    changed=True,
                    nextCursor=cursor,
                    phase=t["phase"],
                    reason=t.get("reason"),
                    detail=detail(t),
                    resultAvailable=t["phase"] == "completed",
                    output=t["output"],
                    edits=t.get("edits", []),
                    activities=t["activities"],
                    localOnly=bool(t.get("localOnly")),
                    source=t.get("source"),
                )
        # Use the same durable receipt and cancellation path as the remote operator.
        cmd = dict(version=1, operation="stop", operationID=a.id, conversationID=a.task, runID=a.run)
        return Tasks(store).handle(
            t["peer"],
            dict(
                version=2,
                operation="control",
                projectID=t["project"],
                grantID=t["grant"],
                operationID=a.id,
                command=cmd,
            ),
        )
    if op == "serve":
        session = models.Session(store)
        if a.key_stdin:
            check(not sys.stdin.isatty())
            key = text(sys.stdin.buffer.readline(8194).decode().rstrip("\r\n"), 8192)
            check(key.isascii() and key.isprintable())
            if session.configured:
                session.startup = key
            del key
        return daemon(store, library, engine, session, a.loopback)
    if op in ("members", "status", "ticket"):
        return query(store, action=op)
    if op == "request":
        raw = sys.stdin.buffer.read(720 * 1024 + 1)
        check(len(raw) <= 720 * 1024, "tooLarge")
        return query(store, action=op, peer=peer, operation=a.operation, request=decode(raw))
    if op == "pair":
        line = sys.stdin.buffer.readline(8194).strip()
        check(line.startswith(b"floe-device:") and len(line) <= 8192)
        ticket = decode(base64.b64decode(line[12:], validate=True))
        fields(ticket, "version address")
        check(type(ticket["version"]) is int and ticket["version"] == 1)
        addr = validate_address(ticket["address"])
        fields(addr, "endpointID directAddresses", "relayURL")
        lib = native(library)
        check(
            endpoint(addr["endpointID"]) == peer
            and endpoint(string(lib, lib.floe_canonical_endpoint_id, addr["endpointID"].encode())) == peer
        )
    with store.tx() as db:
        cfg = store.config(db)
        if op == "configure":
            for key, value in vars(a).items():
                if key in ("action", "state_root") or value is None:
                    continue
                if key in ("center", "executor", "forwarder"):
                    value = value == "on"
                elif key in ("primary", "backup"):
                    value = None if value == "off" else store.peer(db, value)["id"]
                elif key == "relay" and value not in ("off", "public"):
                    value = https(value)
                elif key == "baseUrl":
                    value = models.endpoint(value)
                else:
                    text(value, 128 if key == "name" else 512)
                cfg[key] = value
            check(not cfg["primary"] or cfg["primary"] != cfg["backup"])
            models.configure(db, cfg)
            store.update(db, **cfg)
        elif op == "pair":
            if db.execute("SELECT 1 FROM peers WHERE id=?", (peer,)).fetchone():
                store.revoke(db, peer)
            db.execute("INSERT INTO peers(id,address,epoch) VALUES(?,?,?)", (peer, encode(addr), uid()))
        elif op == "allow":
            store.peer(db, peer)
            for key in ("remote", "directory", "forward"):
                value = getattr(a, key)
                if value is not None:
                    db.execute(f"UPDATE peers SET {key}=?,epoch=? WHERE id=?", (value == "on", uid(), peer))
        elif op == "grant":
            return dict(
                grantID=store.grant(db, peer, a.project, a.name, a.workspace, a.files, a.shell),
                projectID=a.project,
            )
        elif op in ("revoke", "unpair"):
            store.revoke(db, peer, getattr(a, "project", None))
        elif op == "tasks":
            return dict(
                tasks=[
                    dict(r)
                    for r in db.execute(
                        "SELECT id,peer,project,run,phase,updated FROM tasks ORDER BY updated DESC LIMIT 200"
                    )
                ]
            )
        elif op == "list":
            return dict(
                peers=[dict(r) for r in db.execute("SELECT id,remote,directory,forward FROM peers")],
                grants=[dict(r) for r in db.execute("SELECT peer,project,grantID,name,files,shell FROM grants")],
            )
        elif op == "diagnose":
            return dict(
                config=cfg,
                transport=library.is_file(),
                engine=engine.is_file(),
                shell=bool(sandbox_binary()),
                integrity=db.execute("PRAGMA quick_check").fetchone()[0],
            )
        return dict(ok=True, config=store.config(db))


def entrypoint():
    try:
        response = main()
        if response is not None:
            print(encode(response).decode())
    except ERRORS as exc:
        error = dict(failure=str(exc) if isinstance(exc, Reject) else "unavailable")
        if isinstance(exc, client.ResultPublished):
            error["message"] = (
                "The file was created, but cleanup or verification failed. "
                "Check the destination file first. Do not overwrite or fetch it again. / "
                "目标文件已创建，但清理或核对时出错。请先检查目标文件，不要覆盖或重复获取。"
            )
        print(encode(error).decode(), file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    entrypoint()
