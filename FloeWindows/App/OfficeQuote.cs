// SPDX-License-Identifier: MPL-2.0
using System.Text;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed class QuoteTooLong : Exception;

    // Same visible projection as the editor. Never quote document XML, hidden
    // rows or pending edits. Bound the entire body before building a draft.
    private static string OfficeExcerpt(string filename, DocumentFlow.Preview preview, CancellationToken token)
    {
        const int limit = 128 * 1024;
        var body = new StringBuilder();
        foreach (var field in preview.Fields)
        {
            token.ThrowIfCancellationRequested();
            string part = field.Value.Trim();
            if (part.Length == 0) continue;
            if (body.Length != 0) body.Append('\n');
            if (part.Length > limit - body.Length) throw new QuoteTooLong();
            body.Append(part);
        }
        return SourceQuote(filename,body.ToString());
    }

    private static string SourceQuote(string filename, string text)
    {
        if (string.IsNullOrWhiteSpace(text) || SensitiveTaskText(filename) || SensitiveTaskText(text)) return "";
        string value = text.ReplaceLineEndings("\n");
        return filename.ReplaceLineEndings(" ") + "\n\n> " + value.Replace("\n","\n> ");
    }

    // File and page excerpts append to the draft. Preserve both selection
    // endpoints unless the caret was already following the end.
    private bool TryAppendQuote(ComposerDraft before, long version, string quote, TextBlock info)
    {
        var after = Snapshot();
        if (version != draftMenuVersion || before != (after with { Files = before.Files }) ||
            !before.Files.SequenceEqual(after.Files))
        {
            info.Text = T("草稿已更改，请重试。","Draft changed. Try again.");
            return false;
        }
        string text = before.Text.Length == 0 ? quote : before.Text + "\n\n" + quote;
        bool followEnd = before.Start == before.Text.Length && before.End == before.Text.Length;
        var next = before with { Text = text, Start = followEnd ? text.Length : before.Start,
            End = followEnd ? text.Length : before.End };
        try { db.WriteDraft(next); }
        catch (Exception e) when (e is not OutOfMemoryException) { info.Text = DraftFailure; return false; }
        input.Text = text;
        input.SelectionStart = next.Start;
        input.SelectionEnd = next.End;
        return true;
    }

    private async Task AppendPreviewText(WorkspaceFolder folder, string relative, WorkspaceFolder.Document document,
        Func<string> excerpt, WrapPanel actions, TextBlock info, Func<bool> current, CancellationToken token)
    {
        if (!actions.IsEffectivelyEnabled || !actions.IsEffectivelyVisible || !current()) return;
        var editor = input;
        var before = Snapshot();
        long version = draftMenuVersion;
        int attempt = submission;
        bool Live() => !token.IsCancellationRequested && input == editor && submission == attempt && current();
        actions.IsEnabled = false;
        try
        {
            var quote = await Task.Run(() =>
            {
                string result = excerpt();
                var bytes = folder.Read(relative,WorkspaceFolder.MaxBytes,token);
                if (!bytes.AsSpan().SequenceEqual(document.Bytes)) throw new DocumentFlow.Changed();
                return result;
            },token);
            if (!Live()) return;
            if (quote.Length == 0)
            {
                info.Text = T("没有可安全引用的正文。","No text available to quote safely.");
                return;
            }
            if (Store.PlanStamp(project) != folder.Version) throw new DocumentFlow.Changed();
            if (!TryAppendQuote(before,version,quote,info)) return;
            ReturnFromFilePreview();
        }
        catch (QuoteTooLong)
        {
            if (Live()) info.Text = T("正文过长，无法完整引用。","The full document is too long to quote.");
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            if (Live()) info.Text = T("原件已变化或不可用，请重新打开。","Source changed or unavailable. Reopen it.");
        }
        finally { if (!token.IsCancellationRequested) actions.IsEnabled = true; }
    }
}
