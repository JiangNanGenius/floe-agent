// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Controls.Documents;
using Avalonia.Input;
using Avalonia.Interactivity;
using Avalonia.LogicalTree;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed partial class TextFlowView
    {
        private readonly Grid bar = GridOf("*,Auto,Auto,Auto,Auto", "Auto");
        private readonly TextBox query = new() { MaxLength = 1024, VerticalAlignment = VerticalAlignment.Center };
        private readonly TextBlock counter = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new(8,0) };
        private readonly DispatcherTimer debounce = new() { Interval = TimeSpan.FromMilliseconds(120) };
        private Button previous = null!, next = null!, bottom = null!;
        private double? reading;
        private bool restoring;
        private int revision;
        private readonly List<(SelectableTextBlock Block, int Start)> hits = [];
        private int active = -1;
        private int? restoreMatch;
        private string searched = "";
        private SelectableTextBlock? marked;
        private (int Start, int End, IBrush? Brush) savedMark;

        private Button Icon(string data, string label, Action action)
        {
            var button = host.Do("", action);
            button.Padding = new(9);
            button.Content = new Avalonia.Controls.Shapes.Path {
                Data = Geometry.Parse(data), Width = 16, Height = 16, Stroke = host.Ink,
                StrokeThickness = 1.8, StrokeLineCap = PenLineCap.Round, StrokeJoin = PenLineJoin.Round
            };
            Hint(button, label);
            return button;
        }

        private void InstallFind(Grid body)
        {
            // Give the find bar its own row so it never obscures a match.
            body.Children.Remove(viewport);
            var region = Place(body, GridOf("*", "Auto,*"), 0, 1);
            region.IsVisible = viewport.IsVisible;
            Place(region, bar);
            Place(region, viewport, 0, 1);
            bar.IsVisible = false;
            bar.Margin = new(0, 4, 0, 6);
            query.Watermark = T("会话内查找", "Find in conversation");
            AutomationProperties.SetName(query, query.Watermark);
            Place(bar, query);
            Place(bar, counter, 1);
            previous = Place(bar, Icon("M2 11 L8 5 14 11", T("上一处", "Previous match"), () => Navigate(-1)), 2);
            next = Place(bar, Icon("M2 5 L8 11 14 5", T("下一处", "Next match"), () => Navigate(1)), 3);
            Place(bar, Icon("M3 3 L13 13 M3 13 L13 3", T("关闭查找", "Close find"), () => EndFind(true)), 4);
            bottom = Place(region, Icon("M8 2 V13 M3 8 L8 13 13 8", T("回到底部", "Jump to bottom"), () =>
            {
                if (!Current) return;
                EndFind(false);
                reading = null;
                Changed(false);
            }), 0, 1);
            bottom.HorizontalAlignment = HorizontalAlignment.Right;
            bottom.VerticalAlignment = VerticalAlignment.Bottom;
            bottom.Margin = new(0, 0, 14, 10);
            bottom.CornerRadius = new(20);
            bottom.Background = host.Tint;
            bottom.IsVisible = false;
            viewport.ScrollChanged += Scrolled;
            debounce.Tick += (_, _) => { debounce.Stop(); if (Current && bar.IsVisible) Scan(); };
            query.TextChanged += (_, _) =>
            {
                if (!bar.IsVisible || !Current || query.Text == searched) return;
                ClearMatches();
                Schedule();
            };
            query.AddHandler(InputElement.KeyDownEvent, (_, e) =>
            {
                if (!Current || !bar.IsVisible || Composing(query)) return;
                if (e.Key == Key.Escape) { e.Handled = true; EndFind(true); }
                if (e.Key == Key.Enter)
                {
                    e.Handled = true;
                    Navigate(e.KeyModifiers.HasFlag(KeyModifiers.Shift) ? -1 : 1);
                }
            }, RoutingStrategies.Tunnel);
        }

        private void Scrolled(object? sender, ScrollChangedEventArgs e)
        {
            if (!Current) return;
            var gap = viewport.ScrollBarMaximum.Y - viewport.Offset.Y;
            if (!restoring && e.OffsetDelta.Y != 0 && e.ExtentDelta.Y == 0 && e.ViewportDelta.Y == 0)
                reading = gap > 2 || bar.IsVisible ? viewport.Offset.Y : null;
            bottom.IsVisible = !bar.IsVisible && gap > 2;
        }

        internal void Changed(bool history)
        {
            if (!Current) return;
            if (bar.IsVisible)
            {
                if (history)
                {
                    if (active >= 0) restoreMatch = active;
                    ClearMatches();
                }
                Schedule();
                return;
            }
            if (!history && reading.HasValue) return;
            int ticket = ++revision;
            restoring = true;
            Dispatcher.UIThread.Post(() =>
            {
                if (!Current || revision != ticket) return;
                viewport.Offset = new(0, Math.Min(reading ?? double.MaxValue, viewport.ScrollBarMaximum.Y));
                restoring = false;
                bottom.IsVisible = viewport.ScrollBarMaximum.Y - viewport.Offset.Y > 2;
            }, DispatcherPriority.Loaded);
        }

        internal void Find(string? terms = null)
        {
            if (!Current || host.selected == null || expanded != null || Composing(editor)) return;
            revision++;
            restoring = false;
            reading ??= viewport.Offset.Y;
            bar.IsVisible = true;
            bottom.IsVisible = false;
            if (terms != null) query.Text = terms;
            query.Focus();
            query.SelectAll();
            Scan();
        }

        private void Schedule()
        {
            if (!debounce.IsEnabled) debounce.Start();
        }

        private void Unmark()
        {
            if (marked is not { } old) return;
            marked = null;
            old.SelectionBrush = savedMark.Brush;
            old.SelectionStart = savedMark.Start;
            old.SelectionEnd = savedMark.End;
        }

        private void ClearMatches()
        {
            revision++;
            Unmark();
            hits.Clear();
            active = -1;
            counter.Text = "";
            previous.IsEnabled = next.IsEnabled = false;
        }

        private void EndFind(bool focus)
        {
            if (!bar.IsVisible) return;
            debounce.Stop();
            ClearMatches();
            bar.IsVisible = false;
            restoreMatch = null;
            query.Text = searched = "";
            reading = viewport.Offset.Y;
            if (focus && Current) host.FocusComposer();
            bottom.IsVisible = viewport.ScrollBarMaximum.Y - viewport.Offset.Y > 2;
        }

        private void Scan()
        {
            if (!Current || !bar.IsVisible || Composing(query)) return;
            debounce.Stop();
            var term = query.Text ?? "";
            var old = term == searched && active >= 0 ? hits[active] : default;
            var ordinal = term == searched ? restoreMatch : null;
            restoreMatch = null;
            ClearMatches();
            searched = term;
            if (string.IsNullOrWhiteSpace(term)) return;
            // Search rendered text only. Never recover hidden attachment bodies from History().
            foreach (var block in transcript.GetLogicalDescendants().OfType<SelectableTextBlock>())
            {
                string value = block.Inlines is { Count: > 0 } spans
                    ? string.Concat(spans.OfType<Run>().Select(r => r.Text)) : block.Text ?? "";
                int offset = 0;
                while ((offset = value.IndexOf(term, offset, StringComparison.OrdinalIgnoreCase)) >= 0)
                {
                    hits.Add((block, offset));
                    offset += term.Length;
                    if (hits.Count >= 10000) break;
                }
                if (hits.Count >= 10000) break;
            }
            previous.IsEnabled = next.IsEnabled = hits.Count > 0;
            if (hits.Count == 0) { counter.Text = "0 / 0"; return; }
            active = ordinal.HasValue ? Math.Min(ordinal.Value, hits.Count - 1) : Math.Max(0, hits.IndexOf(old));
            Highlight(old.Block == null || hits[active] != old);
        }

        private void Navigate(int direction)
        {
            if (!Current || !bar.IsVisible || Composing(query)) return;
            if (query.Text != searched) { Scan(); if (direction > 0) return; }
            if (hits.Count == 0) return;
            active = (active + direction + hits.Count) % hits.Count;
            Highlight(true);
        }

        private void Highlight(bool locate)
        {
            Unmark();
            var (target, start) = hits[active];
            counter.Text = $"{active + 1} / {hits.Count}" + (hits.Count == 10000 ? "+" : "");
            if (target.MaxLines != 0 && target.Parent is StackPanel group &&
                group.Children.Count == 2 && group.Children[1] is Button toggle)
                toggle.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            savedMark = (target.SelectionStart, target.SelectionEnd, target.SelectionBrush);
            target.SelectionBrush = Brush.Parse(host.Dark ? "#AA966C14" : "#B3FFCD43");
            marked = target;
            target.SelectionStart = start;
            target.SelectionEnd = start + searched.Length;
            if (!locate) return;
            int ticket = ++revision;
            Dispatcher.UIThread.Post(() =>
            {
                if (!Current || revision != ticket || !target.IsAttachedToVisualTree()) return;
                var rect = target.TextLayout.HitTestTextPosition(start);
                target.BringIntoView(rect);
                var p = target.TranslatePoint(rect.Position, transcript);
                if (p.HasValue)
                {
                    viewport.Offset = new(0, Math.Max(0, p.Value.Y - viewport.Viewport.Height * .3));
                    reading = viewport.Offset.Y;
                }
            }, DispatcherPriority.Loaded);
        }
    }
}
