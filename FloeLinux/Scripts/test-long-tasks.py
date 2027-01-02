#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Exercise real workbench tasks and the packaged Swift host with a loopback provider."""
import os
import runpy
import sys
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

scripts = Path(__file__).resolve().parent
engine = os.getenv("FLOE_TEST_CORE_HOST")
if engine:
    sys.path.insert(0, str(Path(engine).resolve().parent / "Device"))
    import agent
    import desktop_ops

modes = runpy.run_path(str(scripts / "test-conversation-modes.py"))
device = runpy.run_path(str(scripts / "test-device.py"))
import agent
from store import Store, Reject, uid


class LongTasks(unittest.TestCase):
    call = modes["Modes"].call
    start = modes["Modes"].start
    read = modes["Modes"].read

    def setUp(self):
        modes["Modes"].setUp(self)

    def test_worker_and_duplicate_ids(self):
        prefix = modes["ENGINE"].split('if mode in ("chat", "plan"):')[0]
        self.engine.write_text("#!/usr/bin/env python3\n" + prefix + """
for i in range(150):
    assert not call(i, "files.read", path="read.txt")["error"]
if prompt == "duplicate":
    call(0, "files.read", path="read.txt")
event("delta", text="done")
event("done")
""")
        for prompt, status in [("normal", "completed"), ("duplicate", "failed")]:
            task = self.start(prompt=prompt)
            self.assertTrue(self.worker.next_task())
            self.assertEqual(self.read(task)["status"], status)
            self.assertEqual(len(self.activities(task)), 150)

    def activities(self, task):
        with self.store.tx() as db:
            return agent.load(db, task["id"], "workbench", local=True)["activities"]

    def test_confirmed_plan_runs_as_agent(self):
        plan = self.start("plan")
        self.assertTrue(self.worker.next_task())
        proposal = self.read(plan)
        task = modes["Modes"].native(self, action="compose", mode="executePlan", task=plan["id"],
                                     run=plan["run"], projectID=self.grant, confirmed=True,
                                     planRevision=proposal["planRevision"], operationID=uid())
        prefix = modes["ENGINE"].split('if mode in ("chat", "plan"):')[0]
        self.engine.write_text("#!/usr/bin/env python3\n" + prefix + """
import os
assert mode == "agent" and os.environ["FLOE_LIMITED_TURN"] == "0"
for i in range(65):
    assert not call(i, "files.read", path="read.txt")["error"]
event("delta", text="done")
event("done")
""")
        self.assertTrue(self.worker.next_task())
        self.assertEqual(self.read(task)["status"], "completed")
        self.assertEqual(len(self.activities(task)), 65)

    def test_goal_remains_limited(self):
        prefix = modes["ENGINE"].split('if mode in ("chat", "plan"):')[0]
        self.engine.write_text("#!/usr/bin/env python3\n" + prefix + """
import os
assert os.environ["FLOE_LIMITED_TURN"] == "1"
for i in range(65):
    assert not call(i, "files.read", path="read.txt")["error"]
event("delta", text="unexpected")
event("done")
""")
        native = modes["Modes"].native
        task = native(self, action="compose", mode="goalStart", operationID=uid(),
                      projectID=self.grant, confirmed=True, objective="Review",
                      criteria=["Read the document"], modelBinding=native(self, action="desktop")["modelBinding"])
        self.assertTrue(self.worker.next_task())
        self.assertEqual(len(self.activities(task)), 64)
        self.assertNotEqual(self.read(task)["status"], "completed")

    def test_only_interactive_timeout_renews(self):
        for idle in (False, True):
            reader, writer = os.pipe()
            with os.fdopen(reader, "rb") as stream, os.fdopen(writer, "wb", buffering=0) as send:
                now = [0]
                with patch.object(agent.time, "monotonic", lambda: now[0]):
                    events = agent.lines(SimpleNamespace(stdout=stream), lambda: None, timeout=10, idle=idle)
                    now[0] = 1
                    send.write(b"a\n")
                    self.assertEqual(next(events), b"a")
                    now[0] = 9
                    send.write(b"b\n")
                    self.assertEqual(next(events), b"b")
                    now[0] = 12
                    send.write(b"c\n")
                    if idle:
                        self.assertEqual(next(events), b"c")
                    else:
                        with self.assertRaisesRegex(Reject, "timeout"):
                            next(events)
                    events.close()

    def exchange(self, tools):
        calls = []
        with device["DeviceTests"].model_server(calls, tools) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                with self.store.tx() as db:
                    Store.update(db, baseUrl=f"http://127.0.0.1:{server.server_port}")
                worker = agent.Worker(self.store, engine, self.stop, uid())
                task = self.start()
                self.assertTrue(worker.next_task())
                result = self.read(task)
                self.assertEqual((result["status"], result["answer"]), ("completed", "Done"), len(calls))
                self.assertEqual(len(calls), len(tools) + 1)
                actions = self.activities(task)
                self.assertTrue(all(x["state"] == "completed" for x in actions))
                return calls, actions
            finally:
                server.shutdown()

    @unittest.skipUnless(engine, "set FLOE_TEST_CORE_HOST to the packaged host")
    def test_productive(self):
        tools = []
        for n in range(150):
            path = f"note{n}.txt"
            (self.root / path).write_text(f"observation-{n}")
            tools.append(("files.read", dict(path=path)))
        calls, actions = self.exchange(tools)
        self.assertEqual(len(actions), 150)
        self.assertIn("observation-149", str(calls[-1]["messages"]))
        self.assertTrue(calls[-1].get("tools"))

    @unittest.skipUnless(engine, "set FLOE_TEST_CORE_HOST to the packaged host")
    def test_pagination(self):
        (self.root / "large.txt").write_text("".join(f"line{i:08d}" for i in range(4000)))
        tools = [("files.read", dict(path="large.txt"))]
        tools.extend(("tools.readResult", dict(callID="call_0", offset=i * 12, length=12)) for i in range(35))
        calls, actions = self.exchange(tools)
        self.assertEqual(len(actions), 1)
        for i, call in enumerate(calls[2:]):
            self.assertIn(f"line{i:08d}", call["messages"][-1]["content"])
        self.assertTrue(calls[-1].get("tools"))

    @unittest.skipUnless(engine, "set FLOE_TEST_CORE_HOST to the packaged host")
    def test_no_progress(self):
        (self.root / "second.txt").write_text("second")
        for paths in (["read.txt"], ["read.txt", "second.txt"]):
            calls, actions = self.exchange([("files.read", dict(path=path)) for path in paths] * 3)
            self.assertEqual(len(actions), 3 * len(paths))
            self.assertFalse(calls[-1].get("tools"))


if __name__ == "__main__":
    unittest.main()
