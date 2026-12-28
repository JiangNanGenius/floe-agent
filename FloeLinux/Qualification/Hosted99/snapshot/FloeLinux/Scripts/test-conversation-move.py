#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Native owner socket, temporary database and synthetic local model. No GUI required."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import Mock

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Desktop"))
import move_panel
import tasks
import temporary
from types import SimpleNamespace
import workbench
from store import Reject, decode, encode, uid

ENGINE = (
    base["ENGINE"].split('if mode in ("chat", "plan"):')[0]
    + r"""
assert "exec.shell" not in names
if prompt == "read":
    assert not call(1,"files.read",path="read.txt")["error"]
if prompt == "personal":
    assert set(names)=={"user.question"}
    assert any(m["role"]=="assistant" and "reply" in m["content"] for m in start["messages"])
event("delta",text=mode+" reply")
event("done")
"""
)


class Move(unittest.TestCase):
    native = base["Modes"].native

    def setUp(self):
        base["Modes"].setUp(self)
        self.engine.write_text("#!/usr/bin/env python3\n" + ENGINE)
        self.other = self.base / "second"
        self.other.mkdir()
        with self.store.tx() as db:
            self.second = self.store.grant(
                db, "workbench", uid(), "Lab", self.other, False, False, workbench=True
            )
        self.home = workbench.draft(self.store, None, None)
        self.home = workbench.draft(self.store, None, None, dict(self.home, content="Home", anchor=1, cursor=3))

    def create(self, grant, mode="agent", prompt="first", prior=None):
        req = dict(action="compose", projectID=grant, operationID=uid(), text=prompt)
        if prior:
            req.update(mode="follow", task=prior["id"], run=prior["run"])
        else:
            req.update(mode="start", files=[], taskMode=mode)
            if grant is None:
                req.update(ordinary=True)
        task = self.native(**req)
        self.assertIn("id", task)
        self.assertTrue(self.worker.next_task())
        return self.row(task["id"])

    def row(self, key):
        return next(t for t in self.native(action="desktop")["tasks"] if t["id"] == key)

    def prepare(self, row, target):
        identity = move_panel.source(row)
        choices = self.native(**identity, mode="moveOptions")
        self.assertIn("targets", choices)
        choice = next(x for x in choices["targets"] if x["id"] == target)
        return dict(
            identity,
            mode="moveThread",
            operationID=uid(),
            confirmed=True,
            destinationID=target,
            revision=choice["revision"],
        )

    def write(self, row, value):
        d = workbench.draft(self.store, row["projectID"], row["id"])
        return workbench.draft(
            self.store, row["projectID"], row["id"], dict(d, content=value, anchor=2, cursor=0)
        )

    def dump(self):
        with self.store.tx() as db:
            return {
                name: [tuple(i) for i in db.execute("SELECT * FROM " + name + " ORDER BY rowid")]
                for name in ("tasks", "desktop_threads", "desktop_drafts", "local_ops", "grants")
            }

    def refuse(self, req):
        before = self.dump()
        self.assertIn("failure", self.native(**req))
        self.assertEqual(before, self.dump())

    def test_one_click_menu_and_cancel(self):
        row = self.create(self.grant)
        calls = []

        def call(**req):
            calls.append(req["mode"])
            return self.native(**req)

        win = SimpleNamespace(
            temp=None,
            busy=False,
            generation=1,
            page="center",
            project=None,
            task=None,
            closed=False,
            state=self.native(action="desktop"),
            snapshot=None,
            flush=lambda: True,
            scope_available=lambda *_: True,
            project_name=lambda x: x["folder"],
            call=call,
            input=Mock(),
            async_call=lambda work, done: done(work()),
            refresh=Mock(),
            page_overlay=Mock(),
        )
        ui = Mock()
        ui.tr = lambda en, zh: en
        ui.button = lambda title, fn, *args: SimpleNamespace(title=title, click=fn, set_sensitive=Mock())
        ui.label = lambda title, *args, **kw: SimpleNamespace(
            title=title, set_text=Mock(), set_max_width_chars=Mock()
        )

        def opened():
            dialog, col, choices = Mock(), Mock(), Mock()
            dialog.get_visible.side_effect = lambda: not dialog.close.called
            win.modal = Mock(return_value=(dialog, col))
            ui.box.return_value = choices
            move_panel.present(win, ui, row)
            win.modal.assert_called_once_with(row["title"], height=390, width=450)
            return dialog, [x.args[0] for x in choices.append.call_args_list] + [col.append.call_args.args[0]]

        dialog, buttons = opened()
        self.assertEqual([b.title for b in buttons][-2:], ["Personal Task", "Cancel"])
        self.assertIn(str(self.other), [b.title for b in buttons])
        self.assertNotIn(str(self.root), [b.title for b in buttons])
        buttons[-1].click()
        buttons[-2].click()
        self.assertEqual(calls, ["moveOptions"])
        dialog, buttons = opened()
        buttons[-2].click()
        buttons[-2].click()
        self.assertEqual(calls, ["moveOptions", "moveOptions", "moveThread"])
        self.assertTrue(dialog.close.called)
        self.assertEqual(win.move_result.title, "Moved to Personal Task")
        self.assertIsNone(self.row(row["id"])["projectID"])
        self.assertEqual(win.page, "center")

    def test_roundtrip(self):
        one = self.create(None, "chat")
        two = self.create(None, prompt="下一步", prior=one)
        for key, name in (("rename", "Title"), ("pin", None)):
            info = move_panel.source(two)
            info.pop("version")
            self.native(**info, mode="organize", change=key, name=name)
            two = self.row(two["id"])
        a = self.write(one, "一号")
        self.write(two, "二号")
        old = self.dump()
        req = self.prepare(two, self.grant)
        result = self.native(**req)
        self.assertEqual(result["projectID"], self.grant)
        self.assertEqual(self.native(**req), result)
        self.refuse(dict(req, destinationID=self.second))
        after = self.dump()
        self.assertEqual(old["grants"], after["grants"])
        for before, moved in zip(old["tasks"], after["tasks"]):
            self.assertEqual(before[0], moved[0])
            self.assertEqual(before[4:7], moved[4:7])
            data = decode(before[7])
            data.update(grant=self.grant, project=self.project, version=data["version"] + 1)
            data.pop("ordinary")
            self.assertEqual(data, decode(moved[7]))
        for oldrow, newrow in zip(old["desktop_drafts"], after["desktop_drafts"]):
            self.assertEqual(oldrow[3], newrow[3])
        self.assertEqual(workbench.draft(self.store, None, None), self.home)
        with self.assertRaises(Reject):
            workbench.draft(self.store, None, one["id"], a)
        row = self.row(two["id"])
        self.assertTrue(row["pinned"])
        self.assertEqual(row["title"], "Title")
        self.assertEqual(row["taskMode"], "chat")
        self.assertEqual(self.native(**self.prepare(row, self.second))["projectID"], self.second)
        self.assertIsNone(self.native(**self.prepare(self.row(two["id"]), None))["projectID"])
        self.refuse(req)
        self.refuse(dict(req, operationID=uid()))
        with self.assertRaises(Reject):
            workbench.draft(self.store, None, one["id"], a)
        self.assertEqual(workbench.draft(self.store, None, one["id"])["content"], "一号")
        self.assertEqual(workbench.draft(self.store, None, two["id"])["content"], "二号")
        follow = self.create(None, prompt="personal", prior=two)
        self.assertEqual(
            (follow["thread"], follow["taskMode"], follow["status"]), (one["id"], "chat", "completed")
        )
        self.assertFalse(list(self.other.iterdir()))

    def test_project_no_web_or_remote(self):
        row = self.create(None)
        self.native(action="web-scope", mode="set", projectID=self.grant, shared=True, files=True, revision="")
        self.assertEqual(self.native(**self.prepare(row, self.grant))["task"], row["id"])
        self.assertFalse(workbench.api(self.store, "GET", "/api/state", {})["tasks"])
        for suffix, method, data in [("", "GET", {}), ("/stop", "POST", dict(operationID=uid()))]:
            with self.assertRaises(Reject):
                workbench.api(self.store, method, "/api/tasks/" + row["id"] + suffix, data)
        with self.store.tx() as db, self.assertRaises(Reject):
            tasks.load(db, row["id"], "workbench", self.grant)
        self.assertIn("failure", self.native(action="compose", mode="read", task=row["id"], projectID=None))

    def test_source_and_target(self):
        row = self.create(self.grant)
        req = self.prepare(row, None)
        for bad in [
            dict(run=uid()),
            dict(projectID=self.second),
            dict(task=uid()),
            dict(version=-1),
            dict(thread=uid()),
            dict(metadata=uid()),
            dict(confirmed=False),
            dict(destinationID=self.grant),
            dict(destinationID=self.second),
            dict(destinationID=uid()),
            dict(revision="bad"),
            dict(files=[]),
        ]:
            self.refuse(dict(req, **bad))
        self.write(row, "更改")
        self.refuse(req)
        other = self.prepare(row, self.second)
        with self.store.tx() as db:
            db.execute("UPDATE grants SET name='Renamed' WHERE grantID=?", (self.second,))
        self.refuse(other)
        req = self.prepare(row, None)
        with self.store.tx() as db:
            db.execute("DELETE FROM grants WHERE grantID=?", (self.grant,))
        self.refuse(req)

    def test_changed_directories(self):
        row = self.create(self.grant)
        req = self.prepare(row, self.second)
        self.other.rename(self.base / "original")
        self.other.mkdir()
        self.refuse(req)
        req = self.prepare(row, None)
        self.root.rename(self.base / "first-root")
        self.root.mkdir()
        self.refuse(req)

    def test_real_file_read_prevents_later_move(self):
        one = self.create(self.grant, prompt="read")
        two = self.create(self.grant, prompt="later", prior=one)
        self.assertIn("failure", self.native(**move_panel.source(two), mode="moveOptions"))

    def test_older_turn_and_dependencies(self):
        one = self.create(self.grant)
        stale = self.prepare(one, None)
        two = self.create(self.grant, prompt="next", prior=one)
        self.refuse(stale)
        req = self.prepare(two, None)
        with self.store.tx() as db:
            original = tasks.load(db, one["id"], "workbench", local=True)
        for bad in [
            dict(phase="running"),
            dict(phase="waiting"),
            dict(phase="queued"),
            dict(phase="interrupted"),
            dict(queue=[{}]),
            dict(backlog=[{}]),
            dict(inFlight={}),
            dict(uncertain=[{}]),
            dict(card={}),
            dict(schedule={}),
            dict(goalLocal=True),
            dict(plan="draft"),
            dict(sourcePlan=uid()),
            dict(edits=[]),
            dict(attachments=[{}]),
            dict(webOrigin={}),
            dict(thread=uid()),
            dict(taskMode="plan"),
            dict(nextTask=uid()),
            dict(effectLog=0),
            dict(localOnly=False),
            dict(grantPeer="other"),
        ]:
            with self.subTest(fields=list(bad)):
                with self.store.tx() as db:
                    db.execute("UPDATE tasks SET body=? WHERE id=?", (encode(dict(original, **bad)), one["id"]))
                self.assertIn("failure", self.native(**move_panel.source(two), mode="moveOptions"))
                self.refuse(req)

    def test_rollback(self):
        a = self.create(self.grant)
        b = self.create(self.grant, prior=a)
        self.write(a, "保留")
        req = self.prepare(b, None)
        with self.store.tx() as db:
            db.execute(
                "CREATE TRIGGER fail_move BEFORE INSERT ON local_ops BEGIN SELECT RAISE(ABORT,'fixture'); END"
            )
        self.refuse(req)

    def test_native_only_and_same_names(self):
        row = self.create(None)
        state = self.native(action="desktop")
        win = SimpleNamespace(
            state=state,
            temp=None,
            busy=False,
            project_name=lambda item: item["folder"],
            scope_available=lambda _, key: True,
        )
        self.assertTrue(move_panel.available(win, row))
        win.temp = object()
        self.assertFalse(move_panel.available(win, row))
        win.temp = None
        state.pop("moveThread")
        self.assertFalse(move_panel.available(win, row))
        preview = self.native(**move_panel.source(row), mode="moveOptions")
        options = dict(
            (target["id"], label) for target, label in move_panel.destinations(win, None, preview["targets"])
        )
        self.assertEqual(options[self.grant], str(self.root))
        self.assertEqual(options[self.second], str(self.other))
        self.assertNotIn(None, options)
        req = self.prepare(row, self.grant)
        self.refuse(dict(req, action="desktopMove"))
        with self.assertRaises(Reject):
            workbench.api(self.store, "POST", "/api/tasks", req)
        self.assertIsNone(self.row(row["id"])["projectID"])

    def test_true_web_origin_cannot_move(self):
        self.native(action="web-scope", mode="set", projectID=self.grant, shared=True, files=False, revision="")
        target = workbench.api(self.store, "GET", "/api/state", {})["projects"][0]["id"]
        web = workbench.api(
            self.store, "POST", "/api/tasks", dict(projectID=target, text="browser", operationID=uid())
        )
        self.assertTrue(self.worker.next_task())
        row = self.row(web["id"])
        self.assertFalse(row["canMove"])
        self.assertIn("failure", self.native(**move_panel.source(row), mode="moveOptions"))
        self.native(
            action="web-scope", mode="set", projectID=self.grant, shared=False, files=False, revision=target
        )
        self.assertIn("failure", self.native(**move_panel.source(row), mode="moveOptions"))
        with self.assertRaises(Reject):
            workbench.api(self.store, "GET", "/api/tasks/" + row["id"], {})

    def test_chain_beyond_history_window_and_corruption(self):
        messages = [dict(role=role, content=str(i) + role) for i in range(12) for role in ("user", "assistant")]
        key = temporary.Promotion().keep(
            self.store.root, self.native(action="desktop")["modelBinding"], messages, "末尾"
        )
        row = self.row(key)
        preview = self.native(**move_panel.source(row), mode="moveOptions")
        self.assertEqual(preview["count"], 12)
        req = self.prepare(row, self.grant)
        with self.store.tx() as db:
            other = tasks.load(db, key, "workbench", local=True)
            other.update(id=uid(), run=uid())
            tasks.save(db, other)
        self.refuse(req)
        with self.store.tx() as db:
            db.execute("DELETE FROM tasks WHERE id=?", (other["id"],))
        self.assertEqual(self.native(**req)["task"], key)
        self.assertEqual(workbench.draft(self.store, self.grant, key)["content"], "末尾")
        with self.store.tx() as db:
            self.assertEqual(
                db.execute("SELECT count(*) FROM tasks WHERE grantID=?", (self.grant,)).fetchone()[0], 12
            )

    def test_uncertain_reply_and_reopen(self):
        row = self.create(self.grant)
        req = self.prepare(row, None)
        self.native(**req)
        first = self.dump()
        self.store = base["Store"](self.store.root)
        self.assertIsNone(self.native(**req)["projectID"])
        self.assertEqual(first, self.dump())
        self.refuse(dict(req, operationID=uid()))

    def test_concurrent(self):
        row = self.create(self.grant)
        requests = [self.prepare(row, target) for target in (None, self.second)]
        with ThreadPoolExecutor(max_workers=2) as pool:
            answers = list(pool.map(lambda data: self.native(**data), requests))
        self.assertEqual(sum("failure" not in answer for answer in answers), 1)
        self.assertIn(self.row(row["id"])["projectID"], (None, self.second))

    def test_archive_and_draft_collision(self):
        row = self.create(None)
        req = self.prepare(row, self.grant)
        with self.store.tx() as db:
            workbench._put(db, self.grant, row["id"], dict(content="other"))
        self.refuse(req)
        with self.store.tx() as db:
            workbench._remove(db, self.grant, row["id"])
        data = move_panel.source(row)
        data.pop("version")
        self.native(**data, mode="organize", change="archive", name=None)
        self.refuse(req)
        self.assertIn("failure", self.native(**move_panel.source(self.row(row["id"])), mode="moveOptions"))


if __name__ == "__main__":
    unittest.main()
