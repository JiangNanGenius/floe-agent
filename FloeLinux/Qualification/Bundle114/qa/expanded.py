import hashlib, os, pathlib, sys
q=pathlib.Path('/work/qa')
assert hashlib.sha256((q/'cloud-upgrade.py').read_bytes()).hexdigest()=='c80a32148fdba033f7463e43fc96f7b7ede9a8acb0c3f1b4b9e60fb916c520dd'
s=(q/'cloud-upgrade.py').read_text()
def inject(a,b):
    global s
    assert s.count(a)==1,a
    s=s.replace(a,b)
inject('os.environ.clear()', '''display={k:os.environ[k] for k in ("DISPLAY","XAUTHORITY","GDK_BACKEND","GSETTINGS_SCHEMA_DIR","GDK_PIXBUF_MODULE_FILE","GTK_A11Y","GSETTINGS_BACKEND","GSK_RENDERER","NO_AT_BRIDGE")}
assert display["DISPLAY"].startswith(":")
os.environ.clear()''')
inject('    seed = SimpleNamespace(server_port=1)','''    import time, threading
    from http.server import ThreadingHTTPServer
    from store import Store
    from host import query
    spec = importlib.util.spec_from_file_location("resident", scripts / "test-resident.py")
    res=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(res)
    class Example(res.Model):
        requests=0
        def response(self,prompt,results,tools):
            type(self).requests+=1
            return "Done"
    seed=ThreadingHTTPServer(("127.0.0.1",0),Example)
    threading.Thread(target=seed.serve_forever,daemon=True).start()''')
inject('        sender = Endpoint', '''        exits.callback(seed.server_close)
        exits.callback(seed.shutdown)
        sender = Endpoint''')
inject('        host.run("grant", "--peer", sender.id, "--project", flow.uid(), "--workspace",','''        project_id=flow.uid()
        grant=host.run("grant", "--peer", sender.id, "--project", project_id, "--workspace",''')
inject('str(project), "--name", "Fixture", "--files")', '''str(project), "--name", "Fixture", "--files")["grantID"]
        scope=["--peer",host.id,"--project",project_id,"--grant",grant]
        plan=flow.uid()
        sender.run("follow-start",*scope,"--id",plan,"--folder",".","--kind","brief","--daily")
        def info():
            return host.run("follow-show","--peer",sender.id,"--plan",plan)
        flow.lab.wait_for(lambda: info()["checks"],10)
        receipt=sender.run("receipt",*scope,"--id",plan)["receipt"]
        assert receipt==dict(operationID=plan,planID=plan,state="accepted")
        change=flow.uid()
        ack=sender.run("follow-control",*scope,"--plan",plan,"--id",change,"--revision","1","--change","pause")["receipt"]
        assert ack==dict(operationID=change,planID=plan,state="accepted")
        assert "nextAt" not in info() and len(info()["checks"])==1''')
inject('        saved = draft_check(True)', '''        store=Store(state)
        def compose(mode,**fields):
            return query(store,action="compose",mode=mode,projectID=local_id,**fields)
        started=compose("start",text="Baseline check",files=[],operationID=flow.uid())
        def read():
            return compose("read",task=started["id"])
        flow.lab.wait_for(lambda: read()["status"]=="completed",28)
        result=read()
        assert "Done" in result["answer"] and Example.requests==1
        sched=dict(action="task-schedule",projectID=local_id,task=result["id"],thread=result["thread"],run=result["run"])
        original=query(store,**sched,mode="list")
        due=int(time.time())+86400*20
        assert original["plan"] is None and original["available"]
        query(store,**sched,mode="create",operationID=flow.uid(),confirmed=True,binding=original["binding"],revision=original["revision"],due=due,text="Future check",hours=1)
        saved = draft_check(True)
        def extra():
            row=query(store,**sched,mode="list")
            assert row["plan"]["due"]==due and row["plan"]["state"]=="active"
            assert row["plan"]["hours"]==1 and row["available"] and Example.requests==1
            task=read()
            assert task["status"]=="completed" and task["answer"]==result["answer"]
            follow=info()
            assert len(follow["checks"])==1 and "nextAt" not in follow
            shown=query(store,action="desktop")["tasks"]
            assert len(shown)==1 and shown[0]["id"]==result["id"]
            return [row,follow,task["id"],task["run"],task["thread"]]
        baseline=extra()''')
inject('            return host.id, rights, probe["config"], host.run("tasks")','''            assert extra()==baseline
            print("VERIFIED single owner + original scope + receipt-backed paused follow + completed task + future plan + unchanged synthetic draft and model calls",flush=True)
            return host.id, rights, probe["config"], host.run("tasks")''')
inject('        host.switch(desktop)', '''        host.switch(desktop)
        for lang in ("zh","en"):
            e=dict(os.environ,**display,DBUS_SESSION_BUS_ADDRESS="unix:path=/tmp/nonexistent",XDG_DATA_HOME=str(root/"ui-data"))
            p=subprocess.Popen([str(desktop/"floe-linux"),"desktop","--state-root",str(state),"--language",lang],env=e,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
            def key(*args):
                return subprocess.run(["xdotool",*args],env=e,capture_output=True,timeout=4)
            try:
                def ready():
                    if p.poll() is not None:raise RuntimeError("UI quit early")
                    return key("search","--onlyvisible","--name","^Floe Agent$").returncode==0
                flow.lab.wait_for(ready,16)
                time.sleep(1.0)
                win,=key("search","--onlyvisible","--name","^Floe Agent$").stdout.decode().split()
                assert key("windowfocus","--sync",win).returncode==0
                assert key("key","--clearmodifiers","ctrl+q").returncode==0
                assert p.wait(timeout=10)==0
                assert b"Traceback" not in p.stderr.read()
                print("VERIFIED visible installed GTK window and keyboard exit",lang,flush=True)
            finally:
                if p.poll() is None:p.terminate();p.wait(timeout=8)''')
# Disposable QA only. The two existing state moves share one readiness check.
inject('            def key(*args):', '''            windows.append(p)
            def key(*args):''')
inject('        previous = snapshot()', '''        windows = []
        def state_ids(path):
            assert path.resolve(strict=True) == path
            result = []
            for name in (".", "identity", "devices.sqlite3", "service.lock"):
                st = (path / name).lstat()
                assert st.st_uid == os.geteuid()
                if name == ".":
                    assert stat.S_ISDIR(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o700
                else:
                    assert stat.S_ISREG(st.st_mode) and st.st_nlink == 1
                    assert stat.S_IMODE(st.st_mode) == 0o600
                    if name == "identity":
                        assert st.st_size == 32
                result.append((st.st_dev, st.st_ino))
            assert len(set(result)) == 4
            return tuple(result)

        def listeners(path):
            entries = Path("/proc/net/unix").read_text().splitlines()
            assert entries[0].split()[3:7] == ["Flags", "Type", "St", "Inode"]
            return [int(x[6]) for line in entries[1:] if len(x := line.split(None, 7)) == 8
                    and x[7] == str(path) and int(x[3], 16) & 0x10000 and x[4] == "0001"]

        def cutover(target, bundle, window_count):
            child = host.service
            control = state / "control.sock"
            original = state_ids(state)
            assert host.root == state and Path(host.cmd[0]) == bundle / "floe-linux"
            assert child.poll() is None and sender.service.poll() == 0
            assert len(windows) == window_count and all(w.poll() == 0 for w in windows)
            proc = Path("/proc") / str(child.pid)
            assert proc.stat().st_uid == os.geteuid()
            assert control.is_socket() and not control.is_symlink()
            listener, = listeners(control)
            for fd in (proc / "fd").iterdir():
                try:
                    if os.readlink(fd) == f"socket:[{listener}]":
                        break
                except FileNotFoundError:
                    continue  # Short-lived data sockets can close during enumeration.
            else:
                raise AssertionError("control listener owner")
            dev, ino = original[-1]
            key = f"{os.major(dev):02x}:{os.minor(dev):02x}:{ino}"
            locks = [line.split() for line in Path("/proc/locks").read_text().splitlines()]
            assert [x[1:] for x in locks if key in x] == [
                ["FLOCK", "ADVISORY", "WRITE", str(child.pid), key, "0", "EOF"]]
            with (state / "service.lock").open("rb") as handle:
                st = os.fstat(handle.fileno())
                assert (st.st_dev, st.st_ino) == original[-1]

                def ready():
                    assert state_ids(state) == original and not os.path.lexists(target)
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        return False
                    assert child.poll() == 0 and not proc.exists()
                    assert not os.path.lexists(control) and not listeners(control)
                    return True

                assert ready() is False
                assert child.poll() is None and listeners(control) == [listener]
                host.shutdown()
                assert ready() is True
                state.rename(target)
                assert state_ids(target) == original
            return original

        previous = snapshot()''')
inject('''        host.shutdown()
        backup = root / "offline"
        state.rename(backup)''', '''        backup = root / "offline"
        saved_ids = cutover(backup, old, 0)''')
inject('        shutil.copytree(backup, state)', '''        shutil.copytree(backup, state)
        copied_ids = state_ids(state)
        assert set(copied_ids).isdisjoint(saved_ids)''')
inject('''        host.shutdown()
        state.rename(root / "kept-new")
        backup.rename(state)''', '''        assert state_ids(state) == copied_ids
        cutover(root / "kept-new", desktop, 2)
        assert state_ids(backup) == saved_ids
        backup.rename(state)
        assert state_ids(state) == saved_ids''')
exec(compile(s,"cloud-upgrade-expanded.py","exec"))
