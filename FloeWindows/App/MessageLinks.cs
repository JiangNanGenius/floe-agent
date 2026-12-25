// SPDX-License-Identifier: MPL-2.0
using Avalonia.Controls.Documents;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.VisualTree;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private static readonly Lazy<Cursor> LinkHand = new(() => new Cursor(StandardCursorType.Hand));
    private readonly record struct MessageLink(int Start, int End, Uri Target);

    // Only linkify an explicitly displayed destination. Never search raw model history,
    // attachment summaries, code spans, tool output or Markdown reference definitions.
    private static readonly Regex WebAddress = new(
        """(?:^|[\s(（\[<「“])(?<url>https://[^\s<>"“”「」。，！？、；]+)""",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking);

    private static Uri? MessageDestination(string value)
    {
        if (value.Length > 4096 || !value.StartsWith("https://",StringComparison.OrdinalIgnoreCase) ||
            value.Contains("[Credential]") || value.Contains("[凭据]") || SensitiveTaskText(value)) return null;
        return TaskBrowserReader.PublicUri(value);
    }

    private void Linkify(SelectableTextBlock block, string? plain = null, Dictionary<Run,string>? targets = null)
    {
        if (selected is not { } rendered || (plain != null && !plain.Contains("https://", StringComparison.OrdinalIgnoreCase))) return;
        var spans = plain == null ? block.Inlines!.OfType<Run>().ToArray() : [new Run(plain)];
        List<MessageLink> links = [];
        List<Run> rebuilt = [];
        int offset = 0;
        foreach (var run in spans)
        {
            string value = run.Text ?? "";
            int last = 0;
            // AddSpans marks Markdown targets separately. The label must not open a
            // different URL if it looks like a link itself.
            if (targets?.GetValueOrDefault(run) is string target)
            {
                if (MessageDestination(target) is { } url)
                {
                    links.Add(new(offset,offset+value.Length,url));
                    run.Foreground = Accent;
                    run.TextDecorations = TextDecorations.Underline;
                }
            }
            else if (value.Contains("https://",StringComparison.OrdinalIgnoreCase))
            {
                foreach (Match match in WebAddress.Matches(value))
                {
                    if (links.Count >= 64) break;
                    var group = match.Groups["url"];
                    string address = group.Value.TrimEnd('.',',',';',':','!', '?');
                    if (address.EndsWith(')') && address.Count(c=>c==')') > address.Count(c=>c=='('))
                        address = address[..^1];
                    if (MessageDestination(address) is not { } url) continue;
                    if (last < group.Index) rebuilt.Add(Segment(value[last..group.Index]));
                    rebuilt.Add(new Run(address) { Foreground=Accent, TextDecorations=TextDecorations.Underline });
                    last = group.Index + address.Length;
                    links.Add(new(offset+group.Index,offset+last,url));
                }
            }
            Run Segment(string part) => new(part) { FontStyle=run.FontStyle, FontWeight=run.FontWeight };
            if (last == 0) rebuilt.Add(run);
            else if (last < value.Length) rebuilt.Add(Segment(value[last..]));
            offset += value.Length;
        }
        if (links.Count == 0) return;
        if (plain != null) block.Text = "";
        block.Inlines!.Clear();
        foreach (var run in rebuilt) block.Inlines.Add(run);
        int version = pageVersion;
        Uri? Hit(Point p)
        {
            var hit = block.TextLayout.HitTestPoint(p);
            if (!hit.IsInside) return null;
            int at = hit.CharacterHit.FirstCharacterIndex;
            foreach (var link in links)
                if (link.Start <= at && at < link.End) return link.Target;
            return null;
        }
        // Moving the same conversation keeps its transcript mounted. Bind a new gesture
        // to the current owner, and reject any press or menu that predates a move.
        Task Open(Uri url, Conversation owner)
        {
            if (version != pageVersion || !block.IsAttachedToVisualTree() || !block.IsEffectivelyVisible ||
                !conversation.IsVisible || owner.Id != rendered.Id || owner.Run != rendered.Run ||
                !ReferenceEquals(selected, owner) || project != owner.Root || !compose.IsVisible || !IsEnabled) return Task.CompletedTask;
            try
            {
                if (db.InspectorScope(owner) is { } scope && InspectorCurrent(owner,scope))
                    return taskBrowser == null ? OpenTaskBrowser(url) :
                        followTaskLink?.Invoke(url,scope) ?? Task.CompletedTask;
            }
            catch { /* The original task is no longer available. */ }
            Notice(T("无法打开链接。","Cannot open link."),true);
            return Task.CompletedTask;
        }

        (Uri? Target, Conversation? Owner) pressed = default;
        Point start = default;
        var normal = block.Cursor;
        block.PointerMoved += (_,e) =>
        {
            var point = e.GetPosition(block);
            if (((Vector)(point-start)).Length > 4) pressed = default;
            block.Cursor = Hit(point) == null ? normal : LinkHand.Value;
        };
        block.AddHandler(PointerPressedEvent, (_,e) =>
        {
            start = e.GetPosition(block);
            pressed = e.ClickCount == 1 && e.KeyModifiers == KeyModifiers.None &&
                e.GetCurrentPoint(block).Properties.IsLeftButtonPressed ? (Hit(start), selected) : default;
        }, RoutingStrategies.Tunnel);
        block.AddHandler(PointerReleasedEvent, async (_,e) =>
        {
            var (url, owner) = pressed;
            pressed = default;
            var point = e.GetPosition(block);
            if (url == null || owner == null || e.InitialPressMouseButton != MouseButton.Left || ((Vector)(point-start)).Length > 4 ||
                block.SelectionStart != block.SelectionEnd) return;
            // A selection change invalidates the formatted lines between press and release.
            // Re-hit the released point after layout, never substituting a nearby link.
            await Dispatcher.UIThread.InvokeAsync(() => { }, DispatcherPriority.Background);
            if (version == pageVersion && block.IsAttachedToVisualTree() && block.SelectionStart == block.SelectionEnd &&
                Hit(point) == url) await Open(url,owner);
        }, RoutingStrategies.Bubble,true);
        block.Focusable = true;
        block.KeyDown += async (_,e) =>
        {
            if (e.Key != Key.Enter || e.KeyModifiers != KeyModifiers.None || version != pageVersion ||
                selected is not { } owner ||
                !block.IsAttachedToVisualTree() || !block.IsEffectivelyVisible || !conversation.IsVisible) return;
            e.Handled = true;
            var choices = links.Select(x=>x.Target).Distinct().ToArray();
            if (choices.Length == 1) await Open(choices[0],owner);
            else
            {
                var menu = new MenuFlyout();
                foreach (var url in choices) menu.Items.Add(Item(url.AbsoluteUri,()=>Open(url,owner)));
                menu.ShowAt(block);
            }
        };
    }
}
