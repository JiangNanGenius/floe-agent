// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Action? refreshDraftReview;

    // Only workspace references are addressable from the file inspector.
    // Picker attachments have no relative path and remain composer-only.
    private FileReference[] ProjectAttachments(WorkspaceFolder folder) =>
        Snapshot().Files.Where(f => f.Project == project && f.Stamp == folder.Version &&
            f.Digest is { Length: 64 } && !string.IsNullOrEmpty(f.Relative) &&
            !Path.IsPathRooted(f.Relative) && WorkspaceFolder.Paths.Equals(f.Path,Path.Combine(folder.Root,f.Relative)) &&
            attachments.Contains(f.Path)).ToArray();

    private MenuFlyout DraftAttachmentMenu(Button button, FileReference[] refs,
        Func<bool> current, Func<FileReference,Task> open)
    {
        var menu = new MenuFlyout();
        int attempt = -1;
        bool consumed = false;
        var editor = input;
        var tag = files.Tag;
        menu.Opening += (_,_) => attempt = submission;
        menu.Closed += (_,_) => Dispatcher.UIThread.Post(() =>
        {
            if (button.Flyout == menu && !menu.IsOpen)
                button.Flyout = DraftAttachmentMenu(button,refs,current,open);
        });
        foreach (var file in refs)
        {
            string name = Path.GetFileName(file.Path);
            if (refs.Count(f => WorkspaceFolder.Paths.Equals(Path.GetFileName(f.Path),name)) > 1)
                name = file.Relative!;
            var entry = Item(TaskTitle(name,T("[凭据]","[Credential]")), async () =>
            {
                if (consumed || button.Flyout != menu || !button.IsEffectivelyVisible ||
                    attempt != submission || input != editor || tag != files.Tag || !current() ||
                    blockDocumentExit?.Invoke() == true) return;
                consumed = true;
                await open(file);
            });
            AutomationProperties.SetAutomationId(entry,"workspace.attachment.item");
            menu.Items.Add(entry);
        }
        return menu;
    }

    // Publish changes to the draft only after SQLite accepts the complete set.
    // References held by other projects sharing the home text slot stay intact.
    private bool RemoveProjectAttachments(WorkspaceFolder folder, FileReference[] remove, TextBlock feedback)
    {
        if (remove.Length == 0 || Store.PlanStamp(project) != folder.Version ||
            remove.Except(ProjectAttachments(folder)).Any()) return false;
        var draft = Snapshot();
        var kept = draft.Files.Where(f => !remove.Contains(f)).ToArray();
        if (kept.Length != draft.Files.Length - remove.Length) return false;
        try { db.WriteDraft(draft with { Files = kept }); }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            feedback.Text = DraftFailure;
            return false;
        }
        foreach (var file in remove)
        {
            attachments.Remove(file.Path);
            workspaceAttachments.Remove((DraftKey,file.Path));
            draftVersions.Remove((DraftKey,file.Path));
        }
        Refresh();
        return true;
    }
}
