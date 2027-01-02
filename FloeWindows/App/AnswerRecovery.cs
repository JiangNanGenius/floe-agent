// SPDX-License-Identifier: MPL-2.0
using System.Security.Cryptography;
using System.Text.Json;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;

namespace Floe.Windows;

// A one-use reference to the original input or the last length-limited answer.
// No copied prompt, attachment or draft. A failed continuation retries its own boundary.
internal sealed record AnswerRecovery(Conversation Task, string Nonce, long Through, string? AnswerDigest)
{
    public bool Continue => AnswerDigest != null;
}

internal sealed partial class Store
{
    private static string ModelStamp(ModelProfile model) =>
        Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(model)));

    private static string AnswerDigest(string text) =>
        Convert.ToHexString(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(text)));

    internal AnswerRecovery? RecoveryFor(Conversation task, ModelProfile model)
    {
        if (FailedInput(task, out _, recovery: true) is not { Digest: not null } source ||
            InspectorScope(task) == null || ReviewFor(task) != null) return null;
        using var c = Cmd("""
            SELECT a.nonce,a.boundary,m.role,a.answer_digest,m.content FROM answer_recovery a
            JOIN messages m ON m.owner=a.owner AND m.seq=a.boundary
            WHERE a.owner=@p0 AND a.run=@p1 AND a.profile=@p2 AND a.outcome=@p3
              AND a.tail=(SELECT MAX(seq) FROM messages WHERE owner=a.owner)
              AND a.boundary BETWEEN @p4 AND a.tail
              AND ((a.boundary=@p4 AND m.role='user' AND a.outcome<>'completed')
                OR (a.boundary>@p4 AND m.role='assistant' AND length(m.content)>0
                    AND (a.outcome<>'completed' OR a.boundary=a.tail)))
              AND NOT EXISTS(SELECT 1 FROM run_steps WHERE owner=a.owner AND run=a.run)
              AND NOT EXISTS(SELECT 1 FROM pending_inputs WHERE owner=a.owner)
              AND NOT EXISTS(SELECT 1 FROM messages WHERE owner=a.owner AND seq>@p4
                             AND (role NOT IN ('assistant','error') OR images IS NOT NULL))
            """, task.Id, task.Run, ModelStamp(model), task.Outcome, source.Sequence);
        using var row = c.ExecuteReader();
        if (!row.Read()) return null;
        string? digest = row.IsDBNull(3) ? null : row.GetString(3);
        if (row.GetString(2) == "assistant" ? digest != AnswerDigest(row.GetString(4)) : digest != null) return null;
        return new(task,row.GetString(0),row.GetInt64(1),digest);
    }

    internal void ResumeAnswer(Conversation current, AnswerRecovery action, ModelProfile model)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (RecoveryFor(action.Task,model) != action ||
                Exec("DELETE FROM answer_recovery WHERE owner=@p0 AND nonce=@p1",current.Id,action.Nonce) != 1 ||
                Exec("UPDATE inspector_runs SET outcome=NULL,ended=NULL WHERE owner=@p0 AND run=@p1 AND outcome=@p2",
                    current.Id,current.Run,action.Task.Outcome) != 1) throw new InvalidOperationException();
            Put(current);
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }

    internal void FinishAnswer(Conversation task, string answer, ModelProfile model, bool limited, AnswerRecovery? action)
    {
        Exec("BEGIN IMMEDIATE");
        try
        {
            if (answer.Length > 0) Append(task.Id,new("assistant",answer));
            Put(task);
            bool cut = (limited && task.Outcome == "completed" || task.Outcome == "failed") &&
                !string.IsNullOrWhiteSpace(answer);
            if (cut || task.Outcome is "failed" or "cancelled")
                Exec("""
                    INSERT INTO answer_recovery(owner,run,nonce,profile,outcome,tail,boundary,answer_digest)
                    SELECT owner,run,@p2,@p3,@p4,
                        (SELECT MAX(seq) FROM messages WHERE owner=@p0),
                        CASE WHEN @p5 THEN (SELECT MAX(seq) FROM messages WHERE owner=@p0)
                             ELSE COALESCE(@p6,first_seq) END,@p7
                    FROM local_prompt_sources WHERE owner=@p0 AND run=@p1 AND digest IS NOT NULL
                        AND NOT EXISTS(SELECT 1 FROM run_steps WHERE owner=@p0 AND run=@p1)
                    """, task.Id,task.Run,Uuid(),ModelStamp(model),task.Outcome,cut,action?.Through,
                    cut ? AnswerDigest(answer) : action?.AnswerDigest);
            Exec("COMMIT");
        }
        catch { Exec("ROLLBACK"); throw; }
    }
}

internal sealed partial class Workbench
{
    private Border recoverySlot = new();
    private MenuItem? recoveryItem;

    private void RefreshRecovery()
    {
        retry.IsVisible = false;
        recoverySlot.Child = null;
        var menu = more.Flyout as MenuFlyout;
        if (recoveryItem != null) menu?.Items.Remove(recoveryItem);
        recoveryItem = null;
        if (selected is not { } task || task.Mode != mode || project != task.Root || OnPage ||
            TemporaryChatActive || Exiting || closing || app.Active != null || prefs.Current() is not { } model) return;
        AnswerRecovery? action;
        try { action = db.RecoveryFor(task,model); }
        catch (Exception ex) when (ex is SqliteException or InvalidCastException) { return; }
        if (action == null) return;
        var editor = input;
        var label = action.Continue ? T("继续","Continue") : T("重试","Retry");
        Button button = null!;
        async Task Resume()
        {
            if (button != retry || recoverySlot.Child != button || input != editor || selected != task ||
                task.Mode != mode || task.Root != project || !button.IsAttachedToVisualTree() ||
                !button.IsEffectivelyVisible || TemporaryChatActive || OnPage || Exiting || closing ||
                preparing || updating || startingPlan || scheduleStarting || batch != null ||
                app.Active != null || app.Pending != null || app.Installing || TextFlowView.Composing(editor)) return;
            if (model != prefs.Current() || db.RecoveryFor(task,model) != action)
            {
                RefreshRecovery();
                Notice(T("任务已变化，请重新核对。","The task changed. Check it again."),true);
                return;
            }
            await app.Run(task,new("user",""),recovery: action);
        }
        retry = button = ButtonOf(label,Resume);
        button.Foreground = Accent;
        recoverySlot.IsVisible = true;
        recoverySlot.Child = button;
        recoveryItem = Item(label,Resume);
        menu?.Items.Insert(0,recoveryItem);
    }
}
