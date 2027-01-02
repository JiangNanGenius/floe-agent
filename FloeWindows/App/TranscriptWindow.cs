// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.VisualTree;
using System.Text.Json;

namespace Floe.Windows;

internal readonly record struct TranscriptRange(long First, long Last, long Checklist);
internal readonly record struct TranscriptRow(long Seq, Message Message);

// Presentation only. Never put these labels into the answer, its copy or a future prompt.
internal readonly record struct ReplyMarker(long Seq, string? Digest, bool Limited)
{
    internal bool AppliesTo(TranscriptRow row) => row.Seq == Seq && row.Message.Role == "assistant" &&
        row.Message.Content.Length != 0 && (Digest == null || Digest == Convert.ToHexString(
            System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(row.Message.Content))));
}

internal sealed partial class Store
{
    // A digest authenticates the resumable text. Only a completed run with
    // that boundary indicates a model length limit. A failed stream may
    // continue from its own tail or reference a previous part.
    internal ReplyMarker? CurrentReplyMarker(Conversation task)
    {
        if (task.Run == null || task.Outcome is not ("completed" or "failed" or "cancelled")) return null;
        try { return ReadMarker(task); }
        catch (Exception ex) when (ex is System.Data.Common.DbException or InvalidCastException) { return null; }
    }

    private ReplyMarker? ReadMarker(Conversation task)
    {
        using var c = Cmd("""
            SELECT a.tail,CASE WHEN a.tail=a.boundary THEN a.answer_digest END
            FROM answer_recovery a
            JOIN threads t ON t.id=a.owner AND t.run=a.run AND t.outcome=a.outcome
            JOIN local_prompt_sources p ON p.owner=a.owner AND p.run=a.run
            JOIN messages m ON m.owner=a.owner AND m.seq=a.tail AND m.role='assistant'
            WHERE a.owner=@p0 AND a.run=@p1 AND a.outcome=@p2
              AND a.tail=(SELECT MAX(seq) FROM messages WHERE owner=a.owner)
              AND a.boundary>=p.first_seq
              AND ((a.outcome IN ('completed','failed') AND a.tail=a.boundary AND a.boundary>p.first_seq
                    AND typeof(a.answer_digest)='text' AND length(a.answer_digest)=64)
                OR (a.outcome IN ('failed','cancelled') AND a.tail>a.boundary))
            """,task.Id,task.Run,task.Outcome);
        using var row = c.ExecuteReader();
        if (!row.Read()) return null;
        return new ReplyMarker(row.GetInt64(0),row.IsDBNull(1) ? null : row.GetString(1),task.Outcome == "completed");
    }

    internal TranscriptRange TranscriptBounds(string owner)
    {
        using var command = Cmd("""
            SELECT (SELECT min(seq) FROM messages WHERE owner=@p0 AND (role IS NOT 'checklist' OR
                    seq=(SELECT max(seq) FROM messages WHERE owner=@p0 AND role='checklist'))),
                   (SELECT max(seq) FROM messages WHERE owner=@p0),
                   (SELECT max(seq) FROM messages WHERE owner=@p0 AND role='checklist')
            """, owner);
        using var rows = command.ExecuteReader();
        if (!rows.Read() || rows.IsDBNull(0)) return default;
        return new(rows.GetInt64(0), rows.GetInt64(1), rows.IsDBNull(2) ? 0 : rows.GetInt64(2));
    }

    // Keyset pagination. Never fetch raw attachment bodies as a fallback for damaged metadata.
    internal List<TranscriptRow> TranscriptPage(string owner, TranscriptRange range, long pivot, bool earlier, int count, bool restore = false)
    {
        using var command = Cmd($"""
            SELECT seq,role,CASE WHEN summary IS NULL THEN content END,summary
            FROM messages LEFT JOIN attachment_summaries USING(seq)
            WHERE owner=@p0 AND seq BETWEEN @p1 AND @p2
              AND (role IS NOT 'checklist' OR seq=@p3)
            ORDER BY seq {(earlier ? "DESC" : "ASC")} LIMIT @p4
            """, owner, earlier ? range.First : pivot, earlier ? pivot : range.Last, range.Checklist, count);
        using var reader = command.ExecuteReader();
        List<TranscriptRow> page = [];
        int remaining = 512 * 1024;
        while (reader.Read())
        {
            var entry = DisplayMessage(reader.GetValue(1) as string, reader.GetValue(2) as string, reader.GetValue(3));
            page.Add(new(reader.GetInt64(0), entry));
            remaining -= entry.Content.Length;
            if (remaining <= 0 && !restore) break;
        }
        if (earlier) page.Reverse();
        return page;
    }

    private static Message DisplayMessage(string? role, string? body, object metadata)
    {
        if (role != null && metadata is DBNull && body != null) return new(role, body);
        if (role == "user" && metadata is string json)
        {
            try
            {
                if (JsonSerializer.Deserialize<AttachmentSummary>(json) is { Text: not null, Names: not null } summary &&
                    summary.Names.All(n => n != null))
                {
                    string visible = (summary.Text.Length > 0 ? summary.Text + "\n\n" : "") +
                        string.Join("\n", summary.Names.Select(name => "▤  " + name));
                    return new(role, visible, Attachments: summary);
                }
            }
            catch (JsonException) { }
        }
        return new("unreadable", "");
    }
}

internal sealed partial class Workbench
{
    private const int PageSize = 24;
    private readonly SortedDictionary<long, Control> mounted = [];
    private TranscriptRange bounds;
    private bool moreRecent;
    private int pageVersion;

    void ReadHistory()
    {
        RefreshPlanPanel();
        RefreshGoalPanel();
        live = Plain("");
        if (selected == null)
        {
            pageVersion++;
            mounted.Clear();
            transcript.Children.Clear();
            moreRecent = false;
            return;
        }
        if (textFlow is { Reading: true, ReadingWindow: { } window })
        {
            bounds = db.TranscriptBounds(selected.Id);
            var rows = db.TranscriptPage(selected.Id, bounds with { Last = window.Last }, window.First, false, 2 * PageSize, restore: true);
            if (rows.Count > 0) MountHistory(selected, rows);
            else ShowHistory(null);
        }
        else ShowHistory(null);
        TextFlowHistoryChanged();
    }

    // A null cursor means follow the newest messages. Keep the boundary row when turning a page.
    private void ShowHistory(long? start)
    {
        if (selected is not { } owner) return;
        bounds = db.TranscriptBounds(owner.Id);
        var rows = db.TranscriptPage(owner.Id, bounds, start ?? bounds.Last, start == null, PageSize);
        if (rows.Count == 0 && start != null) { ShowHistory(null); return; }
        MountHistory(owner, rows);
    }

    private void MountHistory(Conversation owner, List<TranscriptRow> rows)
    {
        int version = ++pageVersion;
        transcript.Children.Clear();
        mounted.Clear();
        bool local = db.MaySaveDraft(owner.Id);
        moreRecent = rows.Count != 0 && rows[^1].Seq < bounds.Last;

        void Pager(bool back)
        {
            long edge = back ? rows[0].Seq : rows[^1].Seq;
            var button = Do(back ? T("加载更早的消息", "Load Earlier Messages") : T("加载更新的消息", "Load Newer Messages"), () =>
            {
                if (version != pageVersion || selected?.Id != owner.Id || TemporaryChatActive ||
                    OnPage || closing || Exiting || textFlow == null) return;
                var anchor = mounted[edge];
                var top = anchor.TranslatePoint(default, scroll)?.Y;
                if (top == null) return;
                // Read strictly past the boundary even when one message consumes the entire page budget.
                var page = db.TranscriptPage(owner.Id, bounds, back ? edge - 1 : edge + 1, back, PageSize - 1);
                if (page.Count == 0) return;
                if (back) page.AddRange(rows.Take(PageSize));
                else page.InsertRange(0, rows.TakeLast(PageSize));
                MountHistory(owner, page);
                textFlow.TurnPage(edge, top.Value);
            });
            AutomationProperties.SetAutomationId(button, back ? "history.earlier" : "history.newer");
            button.HorizontalAlignment = HorizontalAlignment.Center;
            transcript.Children.Add(button);
        }
        if (rows.Count > 0)
        {
            if (textFlow != null) textFlow.ReadingWindow = (rows[0].Seq, rows[^1].Seq);
            if (rows[0].Seq > bounds.First) Pager(true);
        }
        var marker = db.CurrentReplyMarker(owner);
        foreach (var row in rows)
        {
            var view = RenderMessage(row.Message, local, row.Seq);
            if (marker is { } note && note.AppliesTo(row) && view is StackPanel stack)
            {
                var label = Text(note.Limited
                    ? T("本段回复已达长度上限。", "This part reached the reply length limit.")
                    : T("仅显示中断前收到的内容。", "Only the text received before interruption is shown."), 13);
                AutomationProperties.SetAutomationId(label, note.Limited ? "reply.length" : "reply.partial");
                stack.Children.Insert(0,label);
            }
            mounted.Add(row.Seq, view);
            transcript.Children.Add(view);
        }
        if (moreRecent) Pager(false);
        else transcript.Children.Add(live);
    }
}
