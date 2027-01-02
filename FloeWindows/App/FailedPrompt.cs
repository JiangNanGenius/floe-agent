// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.VisualTree;
using Microsoft.Data.Sqlite;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed partial class Store
{
    // One receipt per conversation. The original text lives only in messages.
    private void PreparePromptSources() => Exec("""
        CREATE TABLE IF NOT EXISTS local_prompt_sources(
          owner TEXT PRIMARY KEY, run TEXT NOT NULL, first_seq INTEGER NOT NULL,
          root TEXT NOT NULL, stamp INTEGER NOT NULL, mode TEXT NOT NULL, review INTEGER NOT NULL,
          digest TEXT, FOREIGN KEY(owner,run) REFERENCES device_runs(owner,run) ON DELETE CASCADE,
          FOREIGN KEY(first_seq) REFERENCES messages(seq) ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS answer_recovery(
          owner TEXT PRIMARY KEY REFERENCES local_prompt_sources(owner) ON DELETE CASCADE,
          run TEXT NOT NULL, nonce TEXT NOT NULL, profile TEXT NOT NULL,
          outcome TEXT NOT NULL, tail INTEGER NOT NULL, boundary INTEGER NOT NULL, answer_digest TEXT
        ) WITHOUT ROWID;
        """);

    private static string? PromptDigest(string text)
    {
        if (text.Length is 0 or > 131072 || string.IsNullOrWhiteSpace(text) ||
            text.Contains('\0') || text.Contains("⟨credential:", StringComparison.OrdinalIgnoreCase) ||
            text.StartsWith("--- ", StringComparison.Ordinal) || text.Contains("\n--- ", StringComparison.Ordinal) ||
            Regex.IsMatch(text, @"(?i)(?:\b(?:bearer\s+|sk-|gh[pousr]_|AIza)|(?:api[ _-]?key|password|secret|token|密钥|密码)\s*[:=：]|-----BEGIN .*PRIVATE KEY)",
                RegexOptions.NonBacktracking | RegexOptions.CultureInvariant)) return null;
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
    }

    // Called inside StartRun, only for an ordinary submission from the local editor.
    private void BindPromptSource(Conversation task, Message prompt)
    {
        if (task.Mode is not ("agent" or "chat") || prompt.Role != "user" ||
            !MaySaveDraft(task.Id) || PlanStamp(task.Root) is not long stamp) return;
        bool attached = prompt.Attachments != null || prompt.Images != null;
        var digest = attached ? null : PromptDigest(prompt.Content);
        if (!attached && digest == null) return;
        Exec("""
            INSERT INTO local_prompt_sources(owner,run,first_seq,root,stamp,mode,review,digest)
            SELECT owner,run,first_seq,@p2,@p3,@p4,@p5,@p6 FROM device_runs WHERE owner=@p0 AND run=@p1
            """, task.Id, task.Run, task.Root, stamp, task.Mode, (int)(ReviewPolicy(task.Id,task.Root) ?? FilePolicy.Model), digest);
    }

    internal sealed record PromptSource(long Sequence, long Stamp, string? Digest);

    internal PromptSource? FailedInput(Conversation task, out string? text, bool editing = false, bool recovery = false)
    {
        text = null;
        if ((recovery ? task.Outcome is not ("completed" or "failed" or "cancelled") :
                        task.Outcome is not ("failed" or "interrupted")) || task.Mode is not ("agent" or "chat") ||
            task.Run == null || !CanonicalTaskId(task.Id) || !CanonicalTaskId(task.Run) || !MaySaveDraft(task.Id)) return null;
        using var cmd = Cmd("""
            SELECT s.first_seq,s.digest,
                CASE WHEN s.digest IS NOT NULL AND m.images IS NULL AND a.seq IS NULL THEN m.content END,s.stamp
            FROM local_prompt_sources s
            JOIN threads t ON t.id=s.owner AND t.run=s.run AND t.mode=s.mode AND t.root=s.root
            JOIN device_runs d ON d.owner=s.owner AND d.run=s.run AND d.first_seq=s.first_seq
            JOIN messages m ON m.seq=d.first_seq AND m.owner=d.owner AND m.role='user'
            LEFT JOIN attachment_summaries a ON a.seq=m.seq
            WHERE s.owner=@p0 AND s.run=@p1 AND s.root=@p2 AND s.mode=@p3 AND t.outcome=@p4
              AND s.review=@p5 AND t.updated=@p6
              AND NOT EXISTS(SELECT 1 FROM device_runs WHERE owner=s.owner AND run<>s.run
                             AND (first_seq IS NULL OR first_seq>=s.first_seq))
              AND NOT EXISTS(SELECT 1 FROM history_flags WHERE owner=s.owner AND kind='archived')
              AND NOT EXISTS(SELECT 1 FROM plan_reviews WHERE owner=s.owner AND operation=s.run)
              AND (@p7=0 OR NOT EXISTS(SELECT 1 FROM composer_drafts WHERE owner=s.owner OR slot=s.owner))
            """, task.Id, task.Run, task.Root, task.Mode, task.Outcome,
            (int)(ReviewPolicy(task.Id,task.Root) ?? FilePolicy.Model), task.Updated, editing);
        using var row = cmd.ExecuteReader();
        // Never inspect a legacy path without a matching local submission.
        if (!row.Read() || row.GetValue(3) is not long stamp || PlanStamp(task.Root) != stamp) return null;
        long seq = row.GetInt64(0);
        if (row.IsDBNull(1)) return new(seq, stamp, null);
        if (row.GetValue(2) is not string value || PromptDigest(value) is not { } digest ||
            digest != row.GetString(1)) return null;
        if (editing) text = value;
        return new(seq, stamp, digest);
    }
}

internal sealed partial class Workbench
{
    private Border failedPrompt = new();
    private void RefreshFailedPrompt()
    {
        RefreshRecovery();
        failedPrompt.IsVisible = false;
        failedPrompt.Child = null;
        if (selected is not { Outcome: "failed" or "interrupted" } task || task.Mode != mode ||
            app.Active != null || TemporaryChatActive || OnPage || Exiting || closing) return;
        Store.PromptSource? source;
        try { source = db.FailedInput(task, out _); }
        catch (Exception ex) when (ex is SqliteException or InvalidCastException) { return; }
        if (source == null) return;
        failedPrompt.IsVisible = true;
        if (source.Digest == null)
        {
            failedPrompt.Child = Text(T("无法恢复原附件，请重新选择。", "Original attachments unavailable. Select them again."), 13);
            return;
        }

        var editor = input;
        var label = T("编辑失败任务的提示词", "Edit the Failed Run’s Prompt");
        Button button = null!;
        button = Do(label, () =>
        {
            if (failedPrompt.Child != button || input != editor || selected != task || mode != task.Mode ||
                project != task.Root || OnPage || !button.IsAttachedToVisualTree() || !button.IsEffectivelyVisible ||
                batch != null || !CanEditFailedInput() || TextFlowView.Composing(editor)) return;
            // Recheck the original receipt at the point of use. No async callback,
            // retry, attachment resolution, draft consumption or run admission.
            string? text = null;
            Store.PromptSource? current = null;
            try { current = db.FailedInput(task, out text, editing: true); }
            catch (Exception ex) when (ex is SqliteException or InvalidCastException) { }
            if (current != source || text == null)
            {
                RefreshFailedPrompt();
                Notice(T("任务或草稿已变化，请重新核对。", "The task or draft changed. Check it again."), true);
                return;
            }
            editor.Text = text;
            editor.Focus();
            editor.SelectionStart = editor.SelectionEnd = editor.CaretIndex = text.Length;
            button.IsEnabled = false;
        });
        button.Foreground = Accent;
        button.IsEnabled = CanEditFailedInput();
        Hint(button, label);
        AutomationProperties.SetAutomationId(button, "composer.editFailedPrompt");
        failedPrompt.Child = button;
    }

    private bool CanEditFailedInput() => !closing && !Exiting && !updating && !preparing && !startingPlan &&
        !scheduleStarting && !TemporaryChatActive && !DraftUnavailable && !draftWriteFailed &&
        app.Active == null && app.Pending == null && !app.Installing &&
        string.IsNullOrEmpty(input.Text) && attachments.Count == 0;
}
