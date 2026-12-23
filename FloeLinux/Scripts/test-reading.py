#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real desktop store with synthetic, loopback-only projects."""

import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("projects", Path(__file__).with_name("test-library.py"))
projects = importlib.util.module_from_spec(spec)
spec.loader.exec_module(projects)
sys.path.insert(0, str(Path(sys.argv[1]).resolve() / "Desktop"))
import local_reading as local
from store import Reject, uid


def denied(fn):
    try:
        fn()
    except (Reject, OSError, ValueError):
        return
    raise AssertionError("expected refusal")


def active():
    return True


def run():
    with projects.lab() as (host, store, spaces):
        project, g, folder = spaces["Alpha"]
        b = spaces["Beta"][1]
        doc = folder / "docs" / "notes.txt"
        src = doc.read_bytes()
        path = "docs/notes.txt"

        def read():
            return local.read_document(host.root, g, path, active)

        snapshot = read()

        meta = snapshot["attachment"]
        first = projects.query(
            store, action="compose", mode="start", projectID=g, operationID=uid(), text="review", files=[meta]
        )
        task = first["id"]
        projects.ops.res.flow.lab.wait_for(
            lambda: projects.query(store, action="compose", mode="read", task=task)["status"] == "completed", 12
        )
        assert local.attachment(host.root, g, task, meta) == src.decode()
        denied(lambda: local.attachment(host.root, b, task, meta))
        saved = local.draft(store, g, task)
        span = (src.decode().index("交期"), src.decode().index("周五") + 2)

        def append(row, project=g, owner=task, snap=snapshot):
            return local.append_preview(host.root, project, owner, path, snap, span, row)

        assert local.matches_preview(host.root, g, path, snapshot["stamp"])
        denied(lambda: append(saved, project=b))
        denied(lambda: append(saved, owner=None))
        denied(lambda: append(saved, snap=dict(snapshot, view=dict(snapshot["view"], truncated=True))))
        inserted = append(saved)
        assert inserted["content"] == "交期周五" and inserted["cursor"] == inserted["anchor"] == 4
        denied(lambda: append(saved))
        assert local.draft(store, g, task) == inserted
        assert local.attachment(host.root, g, task, meta) == src.decode()
        assert not local.draft(store, None, None)["content"]
        print("PASS preview selection, draft revision, original attachment and scoped access", flush=True)
        local.export(host.root, g, task, "Old", "old.txt", True, active)
        out = (folder / "old.txt").read_text()
        assert src.decode() not in out and "notes.txt" not in out

        def save(leaf="New.txt", current=active):
            return local.copy_document(host.root, g, path, snapshot, leaf, {"text": "First"}, current)

        for leaf in ("notes.txt", "../Outside.txt", "other.md", "secret.txt", "/tmp/item.txt"):
            denied(lambda: save(leaf))
        denied(lambda: save(current=lambda: False))
        assert save() == "docs/New.txt" and (doc.parent / "New.txt").read_text() == "First"
        denied(save)
        doc.parent.rename(folder / "old")
        doc.parent.mkdir()
        (folder / "old" / "notes.txt").rename(doc)
        denied(lambda: save("changed.txt"))
        denied(lambda: append(inserted))
        snapshot = read()
        doc.write_bytes(src + b"!")
        denied(lambda: local.attachment(host.root, g, task, meta))
        print("PASS attachment version and grant binding, no file content in transcript", flush=True)
        denied(lambda: save("changed.txt"))
        assert not (doc.parent / "changed.txt").exists()
        print(
            "PASS explicit copy, collision, changed source, replaced directory, escape and cancellation",
            flush=True,
        )
        turn = None
        for i in range(10):
            turn = projects.send(store, g, f"test {i} Test", uid(), turn)
        cid = turn["id"]
        assert len(turn["history"]) == 8

        def search():
            return local.search(host.root, g, cid, "TEST", active)

        turns, stamp, hits = search()
        assert len(turns) == 10 and len(hits) == 20 and hits[1] == (0, "prompt", 7, 11)
        assert local.recheck(host.root, g, cid, stamp, active)
        assert local.message(host.root, g, cid, cid, "answer") == turns[-1]["answer"]
        assert local.message(host.root, g, cid, turns[1]["id"], "prompt") == "test 1 Test"
        recent = [row["id"] for row in turn["history"]]
        assert recent == [row["id"] for row in turns[1:-1]]
        older, more, _ = local.earlier(host.root, g, cid, turn["run"], turn["thread"], recent, 1, active)
        assert not more and [row["id"] for row in older] == [turns[0]["id"]]
        assert older[0]["prompt"] == local.message(host.root, g, cid, older[0]["id"], "prompt") == "test 0 Test"
        denied(lambda: local.message(host.root, g, task, older[0]["id"], "prompt"))
        denied(lambda: local.message(host.root, b, cid, cid, "answer"))
        denied(lambda: local.message(host.root, g, cid, cid, "activities"))
        denied(lambda: local.message(host.root, g, turns[0]["id"], cid, "prompt"))
        print("PASS eight recent turns, earlier page, same-project isolation, scope, wrong field and chain rejection", flush=True)
        denied(lambda: local.search(host.root, b, cid, "Test", active))
        for ext in ("txt", "md"):
            leaf = "copy." + ext

            def export():
                return local.export(host.root, g, cid, "Test", leaf, True, active)

            denied(lambda: local.export(host.root, g, cid, "Test", leaf, True, lambda: False))
            assert export()[0] == leaf
            data = (folder / leaf).read_text()
            assert "test 0 Test" in data and "test 9 Test" in data and cid not in data and str(folder) not in data
            denied(export)
        print(
            "PASS ten full turns, 20 matches, cross-project rejection, TXT and MD readback, collision", flush=True
        )
        projects.send(store, g, "next", uid(), turn)
        denied(lambda: local.recheck(host.root, g, cid, stamp, active))
        snapshot = read()
        host.run("ui-revoke", "--project", project)
        denied(search)
        denied(lambda: append(inserted, snap=snapshot))
        denied(lambda: local.message(host.root, g, cid, cid, "answer"))
        denied(read)
        denied(lambda: save("revoked.txt"))
        assert not (folder / "docs" / "revoked.txt").exists()
        print("PASS stale chain and revoked grant", flush=True)


if __name__ == "__main__":
    run()
