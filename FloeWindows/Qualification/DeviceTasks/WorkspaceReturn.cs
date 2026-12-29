// SPDX-License-Identifier: MPL-2.0
using Floe.Windows;
using OpenVersion = Floe.Windows.WorkspaceTransfer.OpenVersion;

// A private profile, a synthetic project pair and no viewer, desktop or provider.
internal static class WorkspaceReturn
{
    internal static async Task Verify()
    {
        var root = Directory.CreateTempSubdirectory("floe-return-");
        try
        {
            Versions();
            await Schedules(root.FullName);
        }
        finally { root.Delete(true); }
    }

    private static void Check(bool valid, string name)
    {
        if (!valid) throw new InvalidDataException(name);
        Console.WriteLine("PASS " + name);
    }

    static void Versions()
    {
        var original = new OpenVersion("A/Plan.pdf",(7,33),100,200,123,null);
        var edited = original with { Modified=201, Length=135 };
        Check(original.MatchesPreview(original),"unchanged preview");
        Check(original.SameOriginal(edited) && !original.MatchesPreview(edited),"reload in-place edit only");
        Check(!original.SameOriginal(original with { Path="B/Plan.pdf" }),"different project");
        Check(!original.SameOriginal(original with { Path="A/Copy.pdf" }),"save as stays separate");
        Check(!original.SameOriginal(original with { Id=(7,34) }),"same name and stamp replacement");
        Check(!original.SameOriginal(original with { Id=(8,33) }),"different volume");
        Check(!original.SameOriginal(original with { Created=101 }),"recycled file id");
        var unknown = original with { Id=default };
        Check(!unknown.SameOriginal(unknown),"unverified identity");
        var drawing = original with { Path="A/Plan.dwg", Header="fixture" };
        Check(drawing.SameOriginal(drawing with { Header="edited", Modified=201 }) &&
            !drawing.MatchesPreview(drawing with { Modified=201 }),"drawing reloaded before next open");
    }

    static async Task Schedules(string home)
    {
        var profile = Path.Combine(home,"fixture");
        using var db = new Store(profile);
        db.PrepareQueue();
        db.PrepareSchedules();
        var model = new ModelProfile(Store.Uuid(),"Offline","","fixture","fixture",Tools:false,Vision:false);
        var preferences = new Preferences { Models = [model], Selected = model.Id, Chinese = false };
        var app = new Floe.Windows.Runtime(db,preferences);
        long now = Store.Now;
        const string title = "Studio";
        string Folder(string name) => Directory.CreateDirectory(Path.Combine(home,"tmp",name,title)).FullName;
        var a = db.New(title,Folder("A"),"chat");
        var b = db.New(title,Folder("B"),"chat");
        var file = new FileReference(b.Root,Path.Combine(b.Root,"pending.txt"),null,null,null);
        db.WriteDraft(new(b.Id,"draft B","chat",1,4,[file]));
        db.WriteDraft(new(a.Id,"draft A","chat",2,5,[]));

        ScheduleEntry Plan(Conversation owner, bool future)
        {
            var pattern = new SchedulePattern(ScheduleKind.Once,DateTime.UnixEpoch,"UTC",1,null);
            var plan = new SchedulePlan(title,"Weekly",pattern,owner.Root,SchedulePlan.FolderStamp(owner.Root),
                owner.Mode,model.Name,SchedulePlan.Fingerprint(model));
            var entry = new ScheduleEntry(Store.Uuid(),owner.Id,plan,future ? now + 60000 : now);
            db.CreateSchedule(entry,null);
            return entry;
        }
        Conversation Begin(Conversation task, string run, bool image = false)
        {
            var started = task with { Run=run, Outcome="running", Updated=++now };
            db.StartRun(started,new Message("user","Weekly",image ? new[] { "AA==" } : null),null);
            return started;
        }
        Conversation End(Conversation task, bool failed = false)
        {
            db.Append(task.Id,failed ? new Message("error","fixture failure") : new Message("assistant","Same answer"));
            var finished = task with { Outcome=failed ? "failed" : "completed", Updated=++now };
            db.Put(finished);
            return finished;
        }
        var previous = End(Begin(a,Store.Uuid(),true));
        var failed = Plan(previous,false);
        var reserved = db.RecordSchedule(failed,++now,"running");
        if (model.Vision || !db.History(a.Id,true).Any(m => m.Role=="user" && m.Images?.Length > 0))
            throw new InvalidDataException("image precondition");
        try
        {
            // Only the production pre-admission guard. No provider, core or user profile.
            await app.Run(previous,new Message("user",failed.Plan.Prompt),reserved);
            throw new InvalidDataException("unexpected admission");
        }
        catch (InvalidOperationException ex) when (ex.Message == "Choose a model with image support.")
        {
            db.ScheduleLaunchFailed(reserved,++now);
        }
        var receipt = db.ScheduleHistory(failed.Id).Single();
        var failedRow = db.ScheduleEntries().Single();
        Check(receipt.Run == reserved && receipt.State == "failed" && failedRow.State == "review" &&
            app.Active == null && db.History(a.Id).Count == 2 && db.ScheduleDestination(failedRow,receipt) == null,
            "rejected before StartRun");
        Check(db.ScheduleLaunchOwner(failed,reserved) == null,"unadmitted return decision");
        Check(db.ScheduleDestination(failedRow,null)?.Chat == previous,"explicit chat remains available");
        try
        {
            db.RecordSchedule(failed,++now,"running");
            throw new InvalidDataException("stale admission");
        }
        catch (InvalidOperationException) { }
        Check(db.ScheduleHistory(failed.Id).Single() == receipt,"stale slot not readmitted");

        var manual = Plan(b,true);
        var ticket = db.RecordSchedule(manual,++now,"running",manual:true);
        var live = Begin(b,ticket);
        Check(db.ScheduleLaunchOwner(manual,ticket) == live,"running manual");
        var done = End(live);
        Check(db.ScheduleLaunchOwner(manual,ticket) == done,"completed before close");
        Check(db.ScheduleLaunchOwner(manual,Store.Uuid()) == null,"unknown run");
        var newer = End(Begin(done,Store.Uuid()));
        Check(db.ScheduleLaunchOwner(manual,ticket) == null,"same prompt later turn");
        var timer = Plan(newer,false);
        var due = db.RecordSchedule(timer,++now,"running");
        var rejected = End(Begin(newer,due),true);
        Check(db.ScheduleLaunchOwner(timer,due) == rejected,"admitted failed due turn");
        Check(db.ScheduleLaunchOwner(failed,due) == null,"other project ticket");
        Check(db.ScheduleLaunchOwner(timer,ticket) == null,"older plan same task");
        var current = db.ScheduleEntries().Single(row => row.Id == timer.Id);
        db.UpdateSchedule(current with { Plan=current.Plan with { Title="Renamed" } });
        Check(db.ScheduleLaunchOwner(timer,due) == null,"changed plan revision");
        var drafts = db.ReadDrafts();
        Check(drafts.Count == 2 && drafts.Single(d => d.Slot == a.Id) is { Text:"draft A", Start:2, End:5 } &&
            drafts.Single(d => d.Slot == b.Id) is { Text:"draft B", Start:1, End:4 } kept &&
            kept.Files.SequenceEqual(new[] { file }),"draft text selection and attachment reference");
        Check(db.ScheduleHistory(null).Count == 3 && db.ScheduleHistory(manual.Id).Single().Run == ticket &&
            db.ScheduleHistory(timer.Id).Single().Run == due && db.History(b.Id).Count == 6 &&
            db.History(a.Id).Count == 2 && !Directory.Exists(Path.Combine(profile,"Tasks")),"no replay or provider setup");
    }
}
