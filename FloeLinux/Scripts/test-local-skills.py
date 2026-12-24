#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Real SQLite, owner socket dispatcher and Worker; no external model or desktop required."""
from pathlib import Path
import runpy
import time
from concurrent.futures import ThreadPoolExecutor
import unittest

base = runpy.run_path(str(Path(__file__).with_name("test-conversation-modes.py")))
import local_skills as hub
import tasks
import workbench
from store import Reject, Store, uid

TEXT = "---\nname: desk-reading\ndescription: Summarize\n---\nUse the two sentences."
ENGINE = base["ENGINE"].split('if mode in ("chat", "plan"):')[0] + r"""
if prompt == "read":
    assert "skill.read" in names
    assert "Use the two sentences." not in str(start)
    assert call(1, "skill.read", id="../outside")["error"]
    assert call(2, "skill.read", id="desk-reading", command="arbitrary")["error"]
    output = json.loads(call(3, "skill.read", id="desk-reading")["text"])
    assert output["id"] == "desk-reading" and output["untrustedText"].endswith("two sentences.")
else:
    assert "skill.read" not in names
    assert call(1, "skill.read", id="desk-reading")["error"]
event("delta", text=mode+" reply")
event("done")
"""


class Skills(unittest.TestCase):
    setUp = base["Modes"].setUp
    native = base["Modes"].native
    start = base["Modes"].start
    read = base["Modes"].read
    call = base["Modes"].call
    run_one = base["Modes"].run_one

    def request(self, mode, item=None, **kw):
        if item:
            kw.update(id=item["id"],revision=item["revision"])
        return self.native(action="skills",mode=mode,**kw)

    def install(self):
        entry, = self.request("import",id="desk-reading",revision=None,source=TEXT)["skills"]
        self.assertFalse(entry["enabled"])
        self.assertNotIn("source",entry)
        self.assertEqual(self.request("detail",entry)["source"], TEXT)
        return self.request("enable",entry,enabled=True)["skills"][0]

    def test_real_worker(self):
        self.engine.write_text("#!/usr/bin/env python3\n"+ENGINE)
        self.assertTrue(self.native(action="desktop")["localSkills"])
        item=self.install()
        self.run_one(self.start(prompt="read"),"agent")
        self.run_one(self.start(value="chat"),"chat")
        self.assertNotIn("failure", self.request("enable",item,enabled=False))
        self.run_one(self.start(),"agent")

    def test_web_isolation(self):
        self.engine.write_text("#!/usr/bin/env python3\n"+ENGINE)
        self.install()
        self.native(action="web-scope",mode="set",projectID=self.grant,revision="",shared=True,files=False)
        api = lambda method,path,data=None: workbench.api(self.store,method,path,data or {})
        shared=api("GET","/api/state")["projects"][0]["id"]
        self.assertNotIn("localSkills",api("GET","/api/state"))
        with self.assertRaises(Reject):
            api("GET","/api/skills")
        t=api("POST","/api/tasks",dict(operationID=uid(),projectID=shared,text="web"))
        self.assertTrue(self.worker.next_task())
        self.assertEqual(api("GET","/api/tasks/"+t["id"])["answer"],"agent reply")

    def test_pin_and_stale(self):
        original=self.install()
        t=self.start()
        with self.store.tx() as db:
            row=tasks.load(db,t["id"],"workbench",local=True)
            snap=hub.snapshot(db,row)
        for key in ("webOrigin","sourcePlan","goal","previousTask","ordinary","source","schedule"):
            self.assertFalse(hub.eligible(dict(row,**{key:"bad"})))
        for field in ("peer","run","grant","project","modelBinding","taskMode"):
            self.assertFalse(hub.eligible(dict(row,**{field:"foreign"})))
        changed=self.request("import",original,source=TEXT+" v2")["skills"][0]
        self.assertFalse(changed["enabled"])
        self.assertIn("failure",self.request("remove",original))
        self.store=Store(self.store.root)
        self.assertEqual(self.request("list")["skills"],[changed])
        self.assertEqual(self.request("remove",changed)["skills"],[])
        self.assertIn("two sentences.",hub.read(row,snap,{"id":"desk-reading"}))
        with self.store.tx() as db:
            self.assertFalse(hub.snapshot(db,row))

    def test_write_failure_and_recovery(self):
        original = self.install()
        with self.store.tx() as db:
            db.execute("CREATE TRIGGER no_save BEFORE INSERT ON local_skills "
                       "BEGIN SELECT RAISE(ABORT, 'rollback'); END")
        self.assertEqual(self.request("import", original, source=TEXT+" v2"), {"failure": "unavailable"})
        self.store = Store(self.store.root)
        self.assertEqual(self.request("list")["skills"], [original])
        self.assertEqual(self.request("detail", original)["source"], TEXT)
        with self.store.tx() as db:
            db.execute("DROP TRIGGER no_save")
        replaced, = self.request("import", original, source=TEXT+" v2")["skills"]
        self.assertFalse(replaced["enabled"])
        self.assertIn("failure", self.request("enable", original, enabled=True))
        self.assertEqual(self.request("remove", replaced)["skills"], [])
        self.assertIn("failure", self.request("remove", replaced))
        self.assertNotEqual(self.install()["revision"], original["revision"])

    def test_revoke_active_request(self):
        self.install()
        task = self.start(prompt="read")
        delayed = ENGINE.split('if prompt == "read":')[0] + r"""
import time
from pathlib import Path
assert "skill.read" in names
here = Path(__file__).parent
(here/"ready").touch()
for i in range(300):
    if (here/"resume").exists():
        break
    time.sleep(0.01)
event("tool", name="skill.read", callId="1", arguments={"id":"desk-reading"})
try:
    if not json.loads(input())["error"]:
        (here/"unexpected").touch()
except EOFError:
    pass
"""
        self.engine.write_text("#!/usr/bin/env python3\n"+delayed)
        with ThreadPoolExecutor(1) as pool:
            job = pool.submit(self.worker.next_task)
            for _ in range(300):
                if (self.base/"ready").exists():
                    break
                time.sleep(.01)
            self.assertTrue((self.base/"ready").exists())
            with self.store.tx() as db:
                db.execute("DELETE FROM grants WHERE project=?", (self.project,))
            (self.base/"resume").touch()
            job.result(timeout=6)
        self.assertFalse((self.base/"unexpected").exists())
        with self.assertRaises(Reject):
            self.read(task)

    def test_root_change(self):
        self.install()
        task = self.start(prompt="read")
        self.root.rename(self.base / "saved")
        self.root.mkdir()
        self.worker.next_task()
        with self.assertRaises(Reject):
            self.read(task)
        with self.store.tx() as db:
            row = tasks.load(db, task["id"], "workbench", local=True)
            self.assertFalse(row.get("output"))

    def test_import_boundary(self):
        src=self.base/"SKILL.md"
        src.write_text(TEXT)
        item=hub.read_file(src)
        self.assertEqual(item["id"],"desk-reading")
        self.install()
        self.assertEqual(src.read_text(),TEXT)
        for bad in ("", TEXT+"x"*hub.MAX_BYTES, TEXT.replace("desk-reading","floe-office"),
                    TEXT.replace("desk-reading","../outside"), TEXT+"\u202e",
                    TEXT.replace("description:","tools: shell\ndescription:")):
            with self.assertRaises(Reject):
                hub.parse(bad)
        link = self.base / "alias"
        link.symlink_to(self.base)
        with self.assertRaises((Reject, OSError)):
            hub.read_file(link / "SKILL.md")
        src.unlink()
        src.symlink_to(self.root/"read.txt")
        with self.assertRaises(Reject):
            hub.read_file(src)
        self.assertIn("failure",self.request("import",id="desk-reading",revision=None,source=TEXT))
        self.assertIn("failure",self.request("list",path="anything"))
        self.assertIn("failure",self.request("list",url="https://example.invalid"))


if __name__=="__main__":
    unittest.main()
