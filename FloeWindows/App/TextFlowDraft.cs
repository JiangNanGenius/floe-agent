// SPDX-License-Identifier: MPL-2.0
using Avalonia.Input;

namespace Floe.Windows;

internal sealed partial class Store
{
    internal HashSet<string> WebDraftOwners()
    {
        using var cmd = Cmd("SELECT owner FROM web_runs");
        using var rows = cmd.ExecuteReader();
        HashSet<string> ids = [];
        while (rows.Read()) ids.Add(rows.GetString(0));
        return ids;
    }
}

internal sealed partial class Workbench
{
    private Window? moveDraftDialog;

    // Only a text draft can move. Keep file authorizations, queues and modes with their owner.
    private async Task MoveComposerDraft()
    {
        if (moveDraftDialog != null || textFlow == null || !textFlow.CanMove) return;
        if (selected is not { } from || string.IsNullOrWhiteSpace(input.Text))
        {
            Notice(T("请先在会话中输入草稿。", "Write a draft in a conversation first."));
            return;
        }
        var source = input.Text;
        var editor = input;
        var flow = textFlow;
        var sourceMode = mode;
        var sourceProject = project;
        bool SameOwner() => textFlow == flow && flow.CanMove && editor == input && selected == from &&
            DraftKey == from.Id && project == sourceProject && input.Text == source && mode == sourceMode &&
            app.Active == null && app.Pending == null && !preparing && !updating && !closing && !Exiting;
        bool HasFiles(string id) => (id == DraftKey ? attachments.Count > 0 :
            drafts.TryGetValue(id, out var stored) && stored.Files.Length > 0) ||
            workspaceAttachments.Keys.Any(file => file.Draft == id);
        void FilesBlocked() => Notice(T("草稿含附件。请先处理附件再移动。",
            "Remove attachments before moving a draft."), true);
        if (!SameOwner()) return;
        if (HasFiles(from.Id)) { FilesBlocked(); return; }

        List<Conversation> Eligible()
        {
            var flags = db.HistoryFlags();
            var remote = db.DeviceOrigins(out _);
            var web = db.WebDraftOwners();
            // A normal stored local conversation in the same project and mode is required on both ends.
            var local = db.Threads().Where(t => t.Root == sourceProject && t.Mode == sourceMode &&
                t.Mode is "agent" or "chat" or "plan" && t.Outcome != "running" &&
                flags.GetValueOrDefault(t.Id) != "archived" && !remote.ContainsKey(t.Id) && !web.Contains(t.Id)).ToList();
            if (!local.Contains(from)) return [];
            return local.Where(t => t.Id != from.Id &&
                (!drafts.TryGetValue(t.Id, out var existing) || existing.Mode == sourceMode)).ToList();
        }

        var choices = Eligible();
        if (choices.Count == 0)
        {
            Notice(T("没有同项目、同模式的本机会话可供移动。", "No local conversations in this project and mode."));
            return;
        }
        var list = new ListBox { ItemsSource = choices.Select(t => t.Title).ToList(), Height = 230 };
        var panel = new StackPanel { Spacing = 14, Children = { list } };
        var window = Dialog(T("移动草稿", "Move draft"), panel, 490, 390);
        var accept = Do(T("移动", "Move"), () => window.Close(true), true);
        accept.IsEnabled = false;
        list.SelectionChanged += (_, _) => accept.IsEnabled = list.SelectedIndex >= 0;
        var controls = Row(Do(T("取消", "Cancel"), () => window.Close(false)), accept);
        controls.HorizontalAlignment = HorizontalAlignment.Right;
        panel.Children.Add(controls);
        window.KeyDown += (_, e) => { if (e.Key == Key.Escape) window.Close(false); };
        moveDraftDialog = window;
        try
        {
            if (!await window.ShowDialog<bool>(this) || !SameOwner() || list.SelectedIndex < 0) return;
            var target = choices[list.SelectedIndex];
            if (HasFiles(target.Id) || HasFiles(from.Id)) { FilesBlocked(); return; }
            bool hadDraft = drafts.TryGetValue(target.Id, out var before);
            var original = before.Text ?? "";
            if (original.Length > 0)
            {
                var confirmation = new StackPanel { Spacing = 16 };
                var confirm = Dialog(T("追加草稿", "Append draft"), confirmation);
                confirmation.Children.Add(Plain(T($"“{target.Title}”已有草稿。将文字追加到末尾？",
                    $"“{target.Title}” already has a draft. Append to it?")));
                confirmation.Children.Add(Row(Do(T("取消", "Cancel"), () => confirm.Close(false)),
                    Do(T("追加", "Append"), () => confirm.Close(true), true)));
                confirm.KeyDown += (_, e) => { if (e.Key == Key.Escape) confirm.Close(false); };
                moveDraftDialog = confirm;
                if (!await confirm.ShowDialog<bool>(this)) return;
            }
            if (!SameOwner()) return;
            if (!Eligible().Contains(target) || HasFiles(target.Id) || HasFiles(from.Id) ||
                drafts.TryGetValue(target.Id, out var current) != hadDraft || current != before)
            {
                Notice(T("会话或草稿已变化，请重新选择。", "The conversation or draft changed. Choose again."), true);
                return;
            }
            var combined = original.Length == 0 ? source : original + "\n\n" + source;
            if (DraftUnavailable || unavailableDrafts.Contains(target.Id)) { Notice(DraftFailure, true); return; }
            try
            {
                editor.Text = "";
                db.MoveDraft(from.Id, new(target.Id, combined, sourceMode, combined.Length, combined.Length, []));
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                editor.Text = source;
                Notice(DraftFailure, true);
                return;
            }
            drafts[target.Id] = (combined, [], sourceMode);
            draftSelections[target.Id] = (combined.Length, combined.Length);
            draftSelections.Remove(from.Id);
            Notice(T($"草稿已移至“{target.Title}”。", $"Moved draft to “{target.Title}”."));
        }
        finally { moveDraftDialog = null; }
    }
}
