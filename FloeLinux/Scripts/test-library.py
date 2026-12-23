#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise project boundaries and durable native organization with the real owner socket."""

import importlib.util
import os
import tempfile
import threading
from contextlib import ExitStack, contextmanager
from http.server import ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("ops", Path(__file__).with_name("test-desktop-ops.py"))
ops = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ops)
from store import Store, uid
from host import query


class Provider(ops.res.Model):
    def response(self, prompt, results, tools):
        return "Project summary · 合成资料汇总"


@contextmanager
def lab():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Provider))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        host = ops.res.flow.Client(root / "state", server, stack, True)
        store = Store(host.root)
        projects = {}
        for name in ("Alpha", "Beta"):
            project = uid()
            folder = root / name
            (folder / "docs").mkdir(parents=True)
            (folder / "docs" / "notes.txt").write_text(name + " · 交期周五 / Friday")
            grant = host.run(
                "ui-grant", "--project", project, "--workspace", str(folder), "--name", "Lab", "--files"
            )["grantID"]
            projects[name] = (project, grant, folder)
        yield host, store, projects


def send(store, grant, prompt, op, prior=None):
    kwargs = dict(operationID=op, text=prompt, projectID=grant, action="compose")
    if prior:
        kwargs.update(mode="follow", task=prior["id"], run=prior["run"])
    else:
        kwargs.update(mode="start", files=[])
    t = query(store, **kwargs)

    def read():
        return query(store, action="compose", mode="read", task=t["id"])

    ops.res.flow.lab.wait_for(lambda: read()["status"] == "completed", 12)
    return read()


def run():
    reject = ops.rejected
    with lab() as (host, store, projects):
        project, g, folder = projects["Alpha"]
        _, b, other = projects["Beta"]

        def call(mode, **data):
            return query(store, action="compose", mode=mode, projectID=g, **data)

        doc = folder / "docs/notes.txt"
        (folder / "external").symlink_to(other)
        (folder / "symlink").symlink_to(doc)
        (folder / "large").write_bytes(b"a" * 131073)
        (folder / "binary").write_bytes(b"\0")
        (folder / "empty").touch()
        (folder / "token.txt").touch()
        (folder / "two").touch()
        os.link(folder / "two", folder / "three")
        nested = folder / "private"
        nested.mkdir()
        (nested / "report").write_text("private")
        denied = host.run("ui-grant", "--project", uid(), "--workspace", str(nested), "--name", "Lab")["grantID"]
        reject(lambda: query(store, action="compose", mode="files", projectID=denied, folder=""))
        assert {e["name"] for e in call("files", folder="")["entries"]} == {"binary", "docs", "large", "empty"}
        assert call("preview", path="empty")["content"] == ""
        assert call("preview", path="docs/notes.txt")["content"] == doc.read_text()
        for path in (
            "../Beta/docs/notes.txt",
            "/etc/hosts",
            "token.txt",
            "large",
            "binary",
            "external/docs/notes.txt",
            "symlink",
            "two",
            "private/report",
        ):
            reject(lambda: call("preview", path=path))
        reject(lambda: call("files", folder="private"))
        reject(lambda: call("files", folder="external"))
        call("renameProject", name="First", previous="Lab")
        reject(lambda: call("renameProject", name="Second", previous="Lab"))
        assert next(p for p in query(store, action="desktop")["projects"] if p["id"] == g) == dict(
            id=g, name="First", files=True, folder=str(folder)
        )
        print("PASS allowed folders, content, link/size/type/peer checks, rename preserved grant", flush=True)
        first = uid()
        t = send(store, g, "Find my phrase", first)
        last = send(store, g, "Continue", uid(), t)
        second = send(store, b, "Other", uid())

        def current():
            return call("read", task=last["id"])

        def change(t, action, **opts):
            return call(
                "organize",
                task=t["id"],
                run=t["run"],
                thread=t["thread"],
                metadata=t["metadata"],
                change=action,
                **opts,
            )

        reject(lambda: change(second, "delete", confirmed=True))
        reject(lambda: change(t, "archive"))
        reject(lambda: change(last, "rename", name=" "))
        change(last, "rename", name="Weekly notes")
        reject(lambda: change(last, "pin"))
        change(current(), "pin")
        change(current(), "archive")
        host.shutdown()
        host.start()
        archived = current()
        assert archived["archived"] and archived["pinned"] and not archived["follow"]
        assert archived["title"] == "Weekly notes" and archived["prompt"] == "Continue"
        hits = call("search", query="phrase")["hits"]
        assert len(hits) == 1 and hits[0]["id"] == t["id"]
        assert len(call("search", query="资料")["hits"]) == 2
        public = query(store, action="ui", method="GET", path="/api/state", body={})
        assert all("pinned" not in row and row["title"] != "Weekly notes" for row in public["tasks"])
        change(archived, "restore")
        assert current()["follow"]
        reject(lambda: change(current(), "delete"))
        change(current(), "delete", confirmed=True)
        for turn in (t, last):
            reject(lambda: call("read", task=turn["id"]))
        reject(lambda: send(store, g, "Find my phrase", first))
        # An explicit project must match the task, even if both projects are authorized.
        reject(lambda: call("read", task=second["id"]))
        other_task = query(store, action="compose", mode="read", projectID=b, task=second["id"])
        assert doc.read_text().startswith("Alpha") and other_task["title"] == "Other"
        host.run("ui-revoke", "--project", project)
        reject(lambda: call("preview", path="docs/notes.txt"))
        print(
            "PASS history, restart, body search, archive/restore, browser separation, chain deletion, no replay and revoke",
            flush=True,
        )


if __name__ == "__main__":
    run()
