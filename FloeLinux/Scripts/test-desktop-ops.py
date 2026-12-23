#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise the native-only channel with the shipped engine and a loopback model."""

import importlib.util
import io
import os
import tempfile
import threading
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("resident", Path(__file__).with_name("test-resident.py"))
res = importlib.util.module_from_spec(spec)
spec.loader.exec_module(res)
from host import query
from store import Reject, Store, decode, encode, uid
from workbench import draft
from desktop_ops import verify_attachments, binding


class Provider(res.Model):
    turns = []
    answers = []

    def do_POST(self):
        stream = self.rfile
        raw = stream.read(int(self.headers["Content-Length"]))
        messages = decode(raw)["messages"]
        self.answers.append([m["content"] for m in messages if m["role"] == "assistant" and m.get("content")])
        self.turns.append(
            [m["content"].split("\n\n[Floe runtime context")[0] for m in messages if m["role"] == "user"]
        )
        self.rfile = io.BytesIO(raw)
        try:
            super().do_POST()
        finally:
            self.rfile = stream

    def response(self, prompt, results, tools):
        if "hold" in self.turns[-1][-1] and not results:
            return "user.question", dict(question="Choose", options=["A", "B", "C"], multiple=True, allowNote=True)
        if results:
            assert decode(results[-1].splitlines()[0].encode()) == dict(selected=["B", "C"], note="Both")
        return "OK"


def rejected(fn):
    try:
        fn()
    except (Reject, OSError, ValueError):
        return
    raise AssertionError("unexpected acceptance")


def run():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Provider))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        host = res.flow.Client(root / "state", server, stack, True)
        store = Store(host.root)
        proj = uid()
        work = root / "project"
        folder = work / "docs"
        folder.mkdir(parents=True)
        doc = folder / "plan.txt"
        doc.write_text("visible-to-model")
        (work / "secret.txt").write_text("not selected")
        (work / "link").symlink_to(doc)
        (work / "alias").symlink_to(folder)
        (work / "large").write_bytes(b"x" * 32769)
        (work / "blob").write_bytes(b"a\0b")
        g = host.run("ui-grant", "--project", proj, "--workspace", str(work), "--name", "Lab", "--files")[
            "grantID"
        ]

        def call(mode, **kw):
            return query(store, action="compose", mode=mode, projectID=g, **kw)

        def wait(t, phase):
            res.flow.lab.wait_for(lambda: call("read", task=t)["status"] == phase, 12)
            return call("read", task=t)

        def start(prompt, files=None):
            return call("start", operationID=uid(), files=files or [], text=prompt)

        def op(t, mode, **kw):
            return call(mode, task=t["id"], run=t["run"], operationID=uid(), **kw)

        assert call("browse", folder="docs")["entries"] == [dict(name="plan.txt", folder=False)]
        rejected(lambda: call("browse", folder="alias"))
        for name in ("link", "../docs", "alias/plan.txt", "/etc/hosts", "large", "blob", "secret.txt"):
            rejected(lambda: call("attach", path=name))
        meta = call("attach", path="docs/plan.txt")
        old = draft(store, g, None)
        saved = draft(store, g, None, dict(old, files=[meta]))
        assert draft(store, g, None)["files"] == [meta]
        draft(store, g, None, dict(saved, files=[]))
        assert not draft(store, g, None)["files"]
        doc.rename(folder / "old")
        doc.write_text("visible-to-model")
        rejected(lambda: start("stale", [meta]))
        with store.tx() as db:
            rejected(lambda: verify_attachments(binding(store, db, g), [meta]))
        assert not Provider.turns
        meta = call("attach", path="docs/plan.txt")
        start_data = dict(text="hold", files=[meta], operationID=uid())
        t = call("start", **start_data)
        waiting = wait(t["id"], "waiting")
        (entry,) = query(store, action="desktop")["tasks"]
        assert entry["pending"] == "question" and entry["run"] == waiting["run"] and entry["projectID"] == g
        assert "visible-to-model" in Provider.turns[0][0]
        doc.unlink()
        assert call("start", **start_data)["id"] == t["id"]
        public = query(store, action="ui", method="GET", path="/api/tasks/" + t["id"], body={})
        assert b"plan.txt" not in encode(public) and b"visible-to-model" not in encode(public)
        print(
            "PASS scoped attachment selection, removal, version, model input, local metadata and retry", flush=True
        )
        a = op(t, "enqueue", text="draft")
        op(t, "edit", text="first", item=a["backlog"][0]["id"], revision=a["revision"])
        op(t, "enqueue", text="second")
        op(t, "enqueue", text="delete")
        d = op(t, "enqueue", text="guide")

        def move(t, mode, i):
            return op(t, mode, item=t["backlog"][i]["id"], revision=t["revision"])

        rejected(lambda: move(a, "remove", 0))
        ordered = move(d, "up", 1)
        ordered = move(ordered, "down", 0)
        ordered = move(ordered, "up", 1)
        ordered = move(ordered, "remove", 2)
        promoted = move(ordered, "promote", 2)
        assert [v["text"] for v in promoted["backlog"]] == ["second", "first"]
        assert [v["text"] for v in promoted["guidance"]] == ["guide"]
        restored = op(t, "demote", item=promoted["guidance"][0]["id"], revision=promoted["revision"])
        assert not restored["guidance"] and restored["backlog"][-1]["text"] == "guide"
        promoted = move(restored, "promote", 2)
        q = query(store, action="pending", task=t["id"])["card"]["pendingQuestion"]
        assert waiting["pendingID"] == q["requestID"] and "pendingID" not in public
        args = dict(task=t["id"], run=t["run"], request=q["requestID"], id=uid())

        def answer(options):
            return query(store, action="resolve", args=args, answer=dict(selected=options, note="Both"))

        for invalid in ([], ["A", "A"], ["D"]):
            rejected(lambda: answer(invalid))
        assert len(Provider.turns) == 1
        assert answer(["B", "C"]) == answer(["B", "C"])
        parent = wait(t["id"], "completed")
        rejected(lambda: op(t, "demote", item=promoted["guidance"][0]["id"], revision=promoted["revision"]))
        child = wait(parent["nextTask"], "completed")
        last = wait(child["nextTask"], "completed")
        assert not last["nextTask"] and child["previousTask"] == parent["id"]
        assert Provider.turns[1].count("guide") == 1
        assert Provider.turns[2:] == [["hold", "second"], ["hold", "second", "first"]]
        assert Provider.answers[-1] == ["OK", "OK"]
        assert len(query(store, action="desktop")["tasks"]) == 1
        assert parent["thread"] == last["thread"] == child["thread"] == parent["id"]
        assert [turn["id"] for turn in last["history"]] == [parent["id"], child["id"]]
        follow = dict(task=last["id"], run=last["run"], text="follow", operationID=uid())
        manual = call("follow", **follow)
        assert call("follow", **follow)["id"] == manual["id"]
        rejected(lambda: call("follow", **dict(follow, operationID=uid())))
        wait(manual["id"], "completed")
        assert Provider.turns[-1] == ["hold", "second", "first", "follow"]
        assert call("start", **start_data)["answer"] == "OK"
        other = root / "other"
        other.mkdir()
        gid = host.run("ui-grant", "--project", uid(), "--workspace", str(other), "--name", "Lab")["grantID"]
        rejected(
            lambda: query(
                store,
                action="compose",
                mode="follow",
                projectID=gid,
                task=manual["id"],
                run=manual["run"],
                text="wrong",
                operationID=uid(),
            )
        )
        print(
            "PASS multi-select, note, ordering, promotion, single thread with prior user and assistant turns, stable receipts",
            flush=True,
        )
        t = start("hold cancel")
        wait(t["id"], "waiting")
        op(t, "enqueue", text="never cancel")
        query(
            store, action="ui", method="POST", path="/api/tasks/" + t["id"] + "/stop", body=dict(operationID=uid())
        )
        assert not wait(t["id"], "cancelled")["nextTask"]
        t = start("hold restart")
        wait(t["id"], "waiting")
        op(t, "enqueue", text="never restart")
        host.service.kill()
        host.service.wait(timeout=10)
        host.start()
        assert not wait(t["id"], "interrupted")["nextTask"]
        center = query(store, action="desktop")["tasks"]
        assert len(center) == 3 and sum(row["needsReview"] for row in center) == 2
        assert next(row for row in center if row["thread"] == parent["id"])["id"] == manual["id"]
        assert all(not row.get("pending") for row in center)
        print("PASS task center grouping, original request binding, interrupted and unsent review", flush=True)
        assert len(host.run("tasks")["tasks"]) == 6
        assert len(Provider.turns) == 7
        print("PASS cancel, hard restart, no pending item auto-replayed", flush=True)

        # Simulate a pre-upgrade project draft. It must not join shared home text implicitly.
        doc.write_text("project-only")
        meta = call("attach", path="docs/plan.txt")
        legacy = dict(content="old text", cursor=5, anchor=2, files=[meta], operationID=uid())
        with store.tx() as db:
            db.execute("INSERT INTO desktop_drafts VALUES(?,?,?,?)", (g, "", uid(), encode(legacy)))
        home = draft(store, None, None)
        saved = draft(store, None, None, dict(home, content="new text", cursor=7, anchor=1, operationID=uid()))
        first = draft(store, g, None)
        assert first["legacy"] and first["content"] == "new text" and not first["files"]
        rejected(lambda: draft(store, g, None, restore=first))
        rejected(lambda: draft(store, gid, None, restore=first))
        assert draft(store, None, None) == saved
        assert draft(store, gid, None)["legacy"] is None
        blank = draft(store, g, None, dict(first, content="", cursor=0, anchor=0, operationID=uid()))
        rejected(lambda: draft(store, g, None, restore=first))
        restored = draft(store, g, None, restore=blank)
        assert not restored["legacy"] and restored["files"] == [meta]
        assert restored["cursor"] == 5 and restored["anchor"] == 2
        rejected(lambda: draft(store, g, None, restore=blank))
        rejected(lambda: draft(store, gid, None, restored))
        host.shutdown()
        host.start()
        assert len(host.run("tasks")["tasks"]) == 6
        assert draft(store, g, None) == restored
        for scope in (None, gid):
            other_home = draft(store, scope, None)
            assert other_home["content"] == "old text" and not other_home["files"]
            assert other_home["cursor"] == 5 and other_home["anchor"] == 2

        def send(data):
            return call(
                "start",
                operationID=data["operationID"],
                draftRevision=data["revision"],
                files=data["files"],
                text=data["content"],
            )

        updated = draft(store, g, None, dict(restored, content="latest", operationID=uid()))
        rejected(lambda: send(restored))
        rejected(lambda: send(dict(updated, files=[])))
        assert len(host.run("tasks")["tasks"]) == 6
        assert draft(store, g, None) == updated
        created = send(updated)
        assert send(updated)["id"] == created["id"]
        wait(created["id"], "completed")
        assert len(host.run("tasks")["tasks"]) == 7 and "project-only" in Provider.turns[-1][0]
        assert not draft(store, g, None)["files"] and not draft(store, gid, None)["content"]
        stored = draft(store, g, None, dict(draft(store, g, None), files=[meta]))
        host.run("ui-revoke", "--project", proj)
        rejected(lambda: draft(store, g, None, stored))
        with store.tx() as db:
            assert not db.execute("SELECT 1 FROM desktop_drafts WHERE grantID=?", (g,)).fetchone()
        print(
            "PASS explicit legacy restore, stale and cross-grant rejection, restart, selection, single delivery and revocation",
            flush=True,
        )


if __name__ == "__main__":
    os.umask(0o077)
    run()
