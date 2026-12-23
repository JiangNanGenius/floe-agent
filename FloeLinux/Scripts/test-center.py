#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native task center selection against a real resident host and two identically named grants."""

import importlib.util
from pathlib import Path

spec = importlib.util.spec_from_file_location("library_lab", Path(__file__).with_name("test-library.py"))
lab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lab)
from tasks import load, save


def snapshot(t):
    return dict(task=t["id"], **{k: t[k] for k in ("projectID", "thread", "run", "version", "metadata")})


def run():
    with lab.lab() as (host, store, projects):
        _, a, _ = projects["Alpha"]
        other, b, _ = projects["Beta"]
        query = lambda **kw: lab.query(store, **kw)

        def rows():
            data = query(action="desktop")
            assert data["bulkArchive"]
            return {t["id"]: t for t in data["tasks"]}

        def batch(*entries, change="archive"):
            return query(action="compose", mode="bulkOrganize", items=list(entries), change=change)["changed"]

        def item(i):
            return snapshot(rows()[ids[i]])

        def change(i, op, **kw):
            ref = item(i)
            del ref["version"]
            query(action="compose", mode="organize", change=op, **ref, **kw)

        def update(i, **kw):
            with store.tx() as db:
                row = load(db, ids[i], "workbench", local=True)
                row.update(kw)
                save(db, row)

        ids = [
            lab.send(store, g, "Report " + str(i), lab.uid())["id"]
            for i, g in enumerate([a, a, a, a, a, b, a])
        ]
        change(0, "rename", name="Selected")
        change(0, "pin")
        original = [item(i) for i in range(len(ids))]
        for invalid in [
            (),
            (original[0], original[0]),
            (dict(original[1], version=True),),
            tuple(original * 15),
        ]:
            lab.ops.rejected(lambda: batch(*invalid))
        lab.ops.rejected(lambda: batch(original[0], change="delete"))
        for key in ("thread", "projectID", "run", "metadata"):
            assert not batch(dict(original[0], **{key: lab.uid()}))
        assert not batch(original[0], change="restore")
        assert not any(t["archived"] for t in rows().values())
        print("PASS shape, duplicates, limits, action, identity and direction", flush=True)
        update(1, output="Changed")
        change(2, "rename", name="Relabeled")
        change(3, "delete", confirmed=True)
        head = lab.send(store, a, "Next", lab.uid(), rows()[ids[4]])
        host.run("ui-revoke", "--project", other)
        assert batch(*original[:6]) == [ids[0]]
        assert not batch(*original[:6])
        assert {i for i, t in rows().items() if t["archived"]} == {ids[0]}
        assert head["id"] in rows() and ids[3] not in rows()
        print(
            "PASS partial result, version drift, rename, deletion, new turn, revocation, replay and unselected",
            flush=True,
        )
        for drift in (
            dict(queue=[{}]),
            dict(uncertain=True),
            dict(phase="interrupted"),
            dict(phase="running"),
        ):
            update(1, phase="completed", queue=[], uncertain=False)
            update(1, **drift)
            assert not batch(item(1))
        update(1, phase="completed")
        kept = item(0)
        host.shutdown()
        host.start()
        current = rows()[ids[0]]
        assert current["archived"] and current["pinned"] and current["title"] == "Selected"
        assert batch(kept, change="restore") == [ids[0]]
        assert not batch(kept, change="restore") and not batch(original[0])
        assert rows()[ids[0]]["pinned"] and not rows()[ids[0]]["archived"]
        assert set(batch(item(0), item(6))) == {ids[0], ids[6]}
        update(0, phase="interrupted")
        assert batch(item(0), item(6), change="restore") == [ids[6]]
        assert rows()[ids[0]]["archived"]
        print(
            "PASS unsafe states, restart, restore, pinned title, stale restore and independent grants",
            flush=True,
        )
        public = query(action="ui", method="GET", path="/api/state", body={})
        assert "bulkArchive" not in public and all("version" not in t for t in public["tasks"])
        print("PASS native scope only", flush=True)


if __name__ == "__main__":
    run()
