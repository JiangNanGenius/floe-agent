# SPDX-License-Identifier: MPL-2.0
"""State machine for the installed app's isolated chat-completions fixture."""
import json
import re
import sqlite3
import uuid
from contextlib import closing
from pathlib import Path

CASES = ("head", "middle", "tail", "gap", "other", "file")
READ = "tools.readResult"


def require(value):
    if not value:
        raise ValueError("long-output fixture mismatch")


# ProviderAdapter.cacheContext attaches the dispatch clock to the final
# user/tool message. Keep the preceding bytes exact, including a final newline.
LIVE = "\n\n[Floe runtime context; current app state, separate from the preceding user text or tool output]\n"
CLOCK = re.compile(
    r"Runtime clock at dispatch: \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ; timeZone=[^;\r\n]{1,128}; "
    r"utcOffsetSeconds=-?\d{1,6}; locale=[^\r\n]{0,128}\. "
    r"Use this clock instead of older timestamps when answering about now\.")


def fixture_messages(messages, role):
    last = messages[-1]
    require(last["role"] == role)
    content, marker, live = last["content"].rpartition(LIVE)
    clocks = live.split("\n\n")
    # Both the engine and chat adapter refresh the runtime clock.
    require(marker and len(clocks) == 2 and all(CLOCK.fullmatch(line) for line in clocks))
    return [*messages[:-1], dict(last, content=content)]


class LongResults:
    def __init__(self):
        self.complete = []
        self.calls = []
        self.old = None
        self.failed = False

    def step(self, body):
        sample = CASES[len(self.complete)]
        msgs = fixture_messages(body["messages"], "tool" if self.calls else "user")
        require([m["content"] for m in msgs if m["role"] == "user"] == [sample])
        source = "workspace.readFile" if sample == "file" else "jobs.result"
        names = [x["function"]["name"] for x in body["tools"]]
        def wire(name):
            n, = [n for n in names if n in (name, name.replace(".", "_"))]
            return n
        require(len(names) == (2 if self.calls else 1))
        observed = [x for m in msgs for x in m.get("tool_calls") or []]
        results = [m for m in msgs if m["role"] == "tool"]
        require(len(observed) == len(results) == len(self.calls))
        for (ident, name, args), called, reply in zip(self.calls, observed, results):
            require(called["id"] == ident == reply["tool_call_id"])
            require(called["function"]["name"] == name and json.loads(called["function"]["arguments"]) == args)

        def ask(name, args):
            ident = "once" if not self.calls else "read-" + str(len(self.calls))
            self.calls.append((ident, wire(name), args))
            return {"tool_calls": [{"index": 0, "id": ident, "type": "function",
                                     "function": {"name": wire(name), "arguments": json.dumps(args)}}]}, "tool_calls"

        if not results:
            return ask(source, {"path": "qa.txt"} if sample == "file" else {"jobID": "synthetic"})
        wire(source)
        wire(READ)
        first = results[0]["content"]
        require(len(first.encode()) < 20000 and "中段唯一" not in first and "末尾唯一" not in first)
        token, = re.findall(r"retained output ref=(tr_[a-zA-Z0-9_-]+)", first)
        size, = re.findall(r"showing \d+ of (\d+) bytes", first)
        size = int(size)
        require(size > 65536 and "persistence=memory-only-no-durable-root" in first)
        require(("the tool reported truncating its own output" in first) == (sample == "gap"))
        last = results[-1]["content"]
        if sample == "file":
            require("truncated=true" in first and "nextOffset=65535 " in first and "第二页" not in first)
        else:
            require("头部足够" in first and "stdoutBytes=1 stderrBytes=0 stdoutTruncated=true" in first and '"stdoutTruncated":false' in first)
        if sample in ("middle", "tail"):
            needle = "中段唯一" if sample == "middle" else "末尾唯一"
            if len(results) == 1:
                return ask(READ, {"query": needle})
            match, = re.findall(r"ref=" + re.escape(token) + r" [^\n]*matchOffset=(\d+) capture=complete", results[1]["content"])
            pos = int(match)
            require(65536 < pos < size and (pos > size * 0.9) == (sample == "tail"))
            if len(results) == 2:
                return ask(READ, {"ref": token, "offset": pos, "length": 12})
            require(last.startswith(f"status=ok ref={token} ") and "capture=complete" in last and f"offset={pos} returnedBytes=12 " in last and
                    last.endswith("\n--- output ---\n" + needle))
            if sample == "middle":
                self.old = token
        elif sample == "gap":
            if len(results) == 1:
                return ask(READ, {"ref": token, "offset": size - 10, "length": 10})
            require(last.startswith(f"status=ok ref={token} ") and "nextOffset=none" in last and "capture=executionOutputTruncated" in last and
                    last.endswith("\n[stderr]\n"))
        elif sample == "other":
            require(self.old and self.old != token)
            if len(results) == 1:
                return ask(READ, {"ref": self.old, "offset": 0, "length": 400})
            require("status=missing" in last and "reason=no-task-binding" not in last and "头部足够" not in last)
        require(len(self.calls) == dict(head=1, middle=3, tail=3, gap=2, other=2, file=1)[sample])
        self.complete.append(sample)
        self.calls.clear()
        return {"content": "ok-" + sample}, "stop"

    def verify(self, root):
        require(not self.failed and tuple(self.complete) == CASES and not self.calls)
        records = (root / "long-passed").read_text(encoding="utf-8").splitlines()
        require(len(records) == len(CASES))
        seen = set()
        for sample, row in zip(CASES, records):
            label, ident = row.split()
            require(sample == label and str(uuid.UUID(ident)) == ident and ident not in seen)
            seen.add(ident)
            path = root / "Tasks" / ident / "engine.sqlite"
            require(path.is_file())
            # The app has exited. A nonempty sidecar requires normal SQLite
            # recovery visibility. Never bypass a live journal with immutable=1.
            sidecars = [Path(str(path) + suffix) for suffix in ("-wal", "-journal")]
            options = "?mode=ro"
            if all(not f.exists() or f.stat().st_size == 0 for f in sidecars):
                options += "&immutable=1"
            with closing(sqlite3.connect(path.as_uri() + options, uri=True)) as db:
                require(db.execute("pragma integrity_check").fetchone() == ("ok",))
                rows = db.execute("select conversation_id,role,content from messages order by rowid").fetchall()
                require({str(uuid.UUID(owner)) for owner, _, _ in rows} == {ident})
                require([s for _, role, s in rows if role == "user"] == [sample])
                source, = [text for _, role, text in rows if role == "tool"]
                name = "workspace.readFile" if sample == "file" else "jobs.result"
                require(source.startswith(name + " once\n"))
                require([s for _, role, s in rows if role == "assistant" and s] == ["ok-" + sample])
                require(not any(mark in text for _, _, text in rows for mark in ("中段唯一", "末尾唯一", "ref=tr_", "--- output ---")))
            print("PASS installed long result", sample, "one source and one final")
