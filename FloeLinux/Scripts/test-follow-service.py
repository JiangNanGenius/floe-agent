#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Two CLI endpoints on loopback. No provider, remote control, shell or project writes."""

import importlib.util
import os
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location("flow", Path(__file__).with_name("test-flow.py"))
flow = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flow)
from store import Store, uid


def test():
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        root = Path(tmp).resolve()
        work = root / "Quotes"
        notes = work / "notes"
        notes.mkdir(parents=True)
        sheet = work / "offers.csv"
        sheet.write_text("项目,数量,单价\n支架,3,14\n")
        (notes / "brief.md").write_text("交期周五")

        def files():
            return {
                p.relative_to(work): (p.read_bytes(), p.stat().st_mtime_ns) for p in work.rglob("*") if p.is_file()
            }

        original = files()
        unused = SimpleNamespace(server_port=1)
        host = flow.Client(root / "host", unused, stack, True)
        sender = flow.Client(root / "sender", unused, stack)
        for a, b in [(sender, host), (host, sender)]:
            a.run("pair", "--peer", b.id, data=b.ticket)
        project = uid()
        g = host.run(
            "grant",
            "--peer",
            sender.id,
            "--project",
            project,
            "--workspace",
            str(work),
            "--name",
            "Quotes",
            "--files",
        )["grantID"]
        scope = ["--peer", host.id, "--project", project, "--grant", g]
        (capability,) = sender.run("projects", "--peer", host.id)["projects"]
        assert capability["followVersion"] == 1 and capability["grantID"] == g
        (peer,) = host.run("list")["peers"]
        assert not peer["remote"]
        oid = uid()
        start = ["follow-start", *scope, "--id", oid, "--folder", ".", "--kind", "quote", "--daily"]
        sender.run(*start)  # caller discards first receipt
        sender.shutdown()

        def local(plan=oid):
            return host.run("follow-show", "--peer", sender.id, "--plan", plan)

        def until(test):
            flow.lab.wait_for(test, 10)

        until(lambda: local()["checks"])
        first = local()
        draft = first["checks"][0]["draft"]
        assert "支架" in draft and "42" in draft and "交期周五" not in draft
        assert first["nextAt"] == first["checks"][0]["at"] + 86400
        assert files() == original
        sender.start()
        r = sender.run("receipt", *scope, "--id", oid)["receipt"]
        assert r == dict(operationID=oid, planID=oid, state="accepted")
        assert sender.run(*start)["receipt"] == r
        assert len(host.run("follow-list")["plans"]) == 1

        def status(*options, plan=oid):
            return sender.run("follow-status", *scope, "--plan", plan, *options)

        result = status()
        assert result["plan"] == first
        assert status("--after", result["nextCursor"])["changed"] is False
        print(
            "PASS no global remote, sending CLI exited, 支架 3 × 14 = 42, receipt first, same plan, same cursor",
            flush=True,
        )

        def command(action, rev):
            op = uid()
            args = [
                "follow-control",
                *scope,
                "--plan",
                oid,
                "--id",
                op,
                "--revision",
                str(rev),
                "--change",
                action,
            ]
            receipt = sender.run(*args)["receipt"]
            assert receipt == dict(operationID=op, planID=oid, state="accepted")
            assert sender.run(*args)["receipt"] == receipt

        command("pause", 1)
        assert "nextAt" not in local()
        command("resume", 2)
        until(lambda: len(local()["checks"]) == 2)
        assert local()["checks"][-1]["outcome"] == "unchanged"
        assert files() == original
        sender.shutdown()
        host.shutdown()
        # Simulate elapsed time, never change the guest clock. Add a new input while both are off.
        with Store(host.root).tx() as db:
            db.execute("UPDATE follow_plans SET due=? WHERE id=?", (int(time.time()) - 3 * 86400, oid))
        (work / "update.md").write_text("补充报价，单价待确认")
        updated = files()
        host.start()
        until(lambda: len(local()["checks"]) == 3)
        check = local()["checks"][-1]
        assert check["outcome"] == "draft" and "补充报价" in check["draft"] and "支架" not in check["draft"]
        assert "42" not in check["draft"] and files() == updated
        sender.start()
        sender.run("pair", "--peer", host.id, data=host.ticket)
        assert status("--after", result["nextCursor"])["plan"] == local()
        command("stop", 3)
        assert local()["state"] == "stopped" and len(local()["checks"]) == 3
        print(
            "PASS pause, unchanged after resume, simulated overdue clock, service restart while sender offline, new data only, stop",
            flush=True,
        )
        once = uid()
        sender.run("follow-start", *scope, "--id", once, "--folder", "notes", "--kind", "brief", "--once")
        until(lambda: local(once)["state"] == "stopped")
        brief = status(plan=once)["plan"]
        assert brief["once"] and brief["revision"] == 1 and "nextAt" not in brief
        assert "交期周五" in brief["checks"][0]["draft"] and "支架" not in brief["checks"][0]["draft"]
        manual = uid()
        sender.run("follow-start", *scope, "--id", manual, "--folder", "notes", "--kind", "brief", "--daily")
        host.run("follow-stop", "--peer", sender.id, "--plan", manual, "--revision", "1")
        assert status(plan=manual)["plan"]["state"] == "stopped"
        host.run("revoke", "--peer", sender.id, "--project", project)
        sender.run("follow-status", *scope, "--plan", oid, denied=True)
        sender.run("receipt", *scope, "--id", oid, denied=True)
        assert not host.run("follow-list")["plans"] and not host.run("tasks")["tasks"]
        assert files() == updated
        print(
            "PASS once brief 交期周五, local CLI stop, revoked status and receipt denied, zero ordinary tasks and project changes",
            flush=True,
        )


if __name__ == "__main__":
    os.umask(0o077)
    test()
