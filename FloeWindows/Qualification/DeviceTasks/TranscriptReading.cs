// SPDX-License-Identifier: MPL-2.0
using Floe.Windows;

internal static class TranscriptReading
{
    private static void Check(bool valid, string name)
    {
        if (!valid) throw new InvalidDataException(name);
        Console.WriteLine("PASS " + name);
    }

    internal static void Verify()
    {
        // Force the UTF-16 tail to begin inside a surrogate pair or a CRLF.
        var exact = ActivityTail.Append(null,new string('中',32767));
        Check(!exact.Clipped && exact.Text.Length == 32768,"exact activity limit");
        var tail = ActivityTail.Append("🌊",new string('文',32766));
        Check(tail.Clipped && tail.Text == new string('文',32766) + "\n","whole activity characters");
        var lines = ActivityTail.Append("\r\n",new string('甲',32766));
        Check(lines.Clipped && lines.Text.StartsWith('甲'),"whole line separator");

        var root = Directory.CreateTempSubdirectory("floe-read-");
        try { Reading(root.FullName); }
        finally { root.Delete(true); }
    }

    private static void Reading(string path)
    {
        var model = new ModelProfile("fixture","Offline","","fixture","chat",Tools:false);
        const string prompt = "同一段文字";
        string answer = new string('前',65535) + "🌊中段" + new string('中',460000) + "唯一末尾";
        static Conversation Begin(Store store,Conversation task)
        {
            var active = task with { Run = Store.Uuid(), Outcome = "running", Updated = Store.Now };
            store.StartRun(active, new("user",prompt),null,
                consumedDraft:new(task.Id,"",task.Mode,0,0,[]),localEditor:true);
            return active;
        }
        Conversation task;
        using (var store = new Store(path))
        {
            store.PrepareQueue();
            task = Begin(store,store.New("Same","","chat")) with { Outcome="completed" };
            store.FinishAnswer(task,answer,model,true,null);
        }
        using var db = new Store(path);
        db.PrepareQueue();
        var bounds = db.TranscriptBounds(task.Id);
        var last = db.TranscriptPage(task.Id,bounds,bounds.Last,true,24).Single();
        var first = db.TranscriptPage(task.Id,bounds,last.Seq-1,true,23).Single();
        var next = db.TranscriptPage(task.Id,bounds,first.Seq+1,false,23).Single();
        Check(first.Message.Content == prompt && next == last && next.Message.Content == answer,
            "complete Chinese message across page budget");
        var marker = db.CurrentReplyMarker(task) ?? throw new InvalidDataException("no length marker");
        Check(marker.Limited && marker.AppliesTo(last) && !marker.AppliesTo(first),"exact row after reopen");
        Check(!marker.AppliesTo(last with { Message=new("assistant",answer+"变") }) &&
            !marker.AppliesTo(last with { Message=new("user",answer) }),"role and digest");
        Check(db.CurrentReplyMarker(task with { Run=Store.Uuid() }) == null,"other run not labelled");
        var same = Begin(db,db.New("Same","","chat")) with { Outcome="completed" };
        db.FinishAnswer(same,"maxTokens · 已达长度上限",model,false,null);
        Check(db.CurrentReplyMarker(same) == null && db.CurrentReplyMarker(task)==marker,"no text inference");
        var pending = db.RecoveryFor(task,model);
        Check(pending is { Continue:true } && db.History(task.Id).Count==2 &&
            db.TranscriptBounds(task.Id)==bounds,"read only, no resume or replay");
        var later = Begin(db,task) with { Outcome="failed" };
        db.Append(task.Id,new("error","fixture"));
        db.FinishAnswer(later,"已收到的部分",model,false,null);
        var updated = db.TranscriptBounds(task.Id);
        var partial = db.TranscriptPage(task.Id,updated,updated.Last,true,1).Single();
        Check(db.CurrentReplyMarker(task) == null && db.CurrentReplyMarker(later) is { Limited:false } note &&
            note.AppliesTo(partial) && !note.AppliesTo(last) &&
            !note.AppliesTo(partial with { Message=new("assistant","已收到的部分变") }) &&
            db.RecoveryFor(later,model) is { Continue:true } retry && retry.Through==partial.Seq,
            "new failed part not old length");
        var empty = Begin(db,later) with { Outcome="cancelled" };
        db.FinishAnswer(empty,"",model,false,null);
        Check(db.CurrentReplyMarker(empty)==null && db.CurrentReplyMarker(later)==null,"stop without text");
        var stopped = Begin(db,empty) with { Outcome="cancelled" };
        db.FinishAnswer(stopped,"仅收到开头",model,false,null);
        Check(db.CurrentReplyMarker(stopped) is { Limited:false } stoppedNote &&
            stoppedNote.Seq == db.TranscriptBounds(task.Id).Last,"stop after text");
    }
}
