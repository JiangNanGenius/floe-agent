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
        private readonly TextBox query = new() { MaxLength = 1024, ClearSelectionOnLostFocus = false, VerticalAlignment = VerticalAlignment.Center };
        private readonly TextBlock counter = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new(8,0) };
        private readonly DispatcherTimer debounce = new() { Interval = TimeSpan.FromMilliseconds(120) };
        private Button previous = null!, next = null!, bottom = null!;
        private double? reading;
        private bool restoring;
        private int revision;
        private readonly List<(long? Seq, int Block, int Start)> hits = [];
        private int scanVersion;
        private bool scanning, indexed;
        internal bool Reading => reading.HasValue;
        internal int ReadingVersion { get; private set; }
        internal bool RefocusFind() => Current && bar.IsEffectivelyVisible && query.Focus();

        // Use the same visible message anchor as paging when a split reader closes.
        internal void KeepReadingAnchor()
        {
            if (!Current || !Reading) return;
            foreach (var (seq, row) in host.mounted)
            {
                if (row.TranslatePoint(default, viewport) is not { } p || p.Y + row.Bounds.Height <= 0) continue;
                if (p.Y < viewport.Viewport.Height) TurnPage(seq, p.Y);
                break;
            }
        }
        internal (long First, long Last)? ReadingWindow { get; set; }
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
            ToolTip.SetTip(previous,T("上一处","Previous match") + "  Shift+F3");
            ToolTip.SetTip(next,T("下一处","Next match") + "  F3");
            bottom = Place(region, Icon("M8 2 V13 M3 8 L8 13 13 8", T("最新消息", "Latest message"), () =>
            {
                if (!Current) return;
                EndFind(false);
                ReadingVersion++;
                reading = null;
                if (host.moreRecent) host.ShowHistory(null);
                Changed(false);
            }), 0, 1);
            bottom.HorizontalAlignment = HorizontalAlignment.Right;
            bottom.VerticalAlignment = VerticalAlignment.Bottom;
            bottom.Margin = new(0, 0, 14, 10);
            bottom.CornerRadius = new(20);
            bottom.Background = host.Tint;
            bottom.IsVisible = false;
            viewport.ScrollChanged += Scrolled;
            debounce.Tick += (_, _) => { debounce.Stop(); if (Current && bar.IsVisible) _ = Scan(); };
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
            {
                ReadingVersion++;
                reading = gap > 2 || host.moreRecent || bar.IsVisible ? viewport.Offset.Y : null;
            }
            bottom.IsVisible = !bar.IsVisible && (gap > 2 || host.moreRecent);
        }

        internal void TurnPage(long edge, double y)
        {
            int ticket = ++revision;
            restoring = true;
            reading = viewport.Offset.Y;
            Dispatcher.UIThread.Post(() =>
            {
                if (!Current || ticket != revision) return;
                if (host.mounted.TryGetValue(edge, out var view) && view.TranslatePoint(default, viewport) is { } point)
                    viewport.Offset = new(0, Math.Max(0, viewport.Offset.Y + point.Y - y));
                reading = viewport.Offset.Y;
                restoring = false;
                bottom.IsVisible = !bar.IsVisible;
            }, DispatcherPriority.Loaded);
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
                if (history || !scanning) Schedule();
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
                bottom.IsVisible = host.moreRecent || viewport.ScrollBarMaximum.Y - viewport.Offset.Y > 2;
            }, DispatcherPriority.Loaded);
        }

        private string? taskTerms;

        internal void Find(string? terms = null, BodyHit? match = null)
        {
            if (!Current || host.selected == null || expanded != null || Composing(editor)) return;
            revision++;
            restoring = false;
            bar.IsVisible = true;
            bottom.IsVisible = false;
            if (terms != null) query.Text = terms;
            query.Focus();
            query.SelectAll();
            if (match != null)
            {
                ClearMatches();
                restoreMatch = null;
                taskTerms = terms;
            }
            _ = Scan(initial: match);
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
            scanVersion++;
            indexed = false;
            scanning = false;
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
            taskTerms = null;
            query.Text = searched = "";
            if (reading.HasValue) reading = viewport.Offset.Y;
            if (focus && Current)
            {
                host.FocusComposer();
                if (!reading.HasValue) Changed(false);
            }
            bottom.IsVisible = host.moreRecent || viewport.ScrollBarMaximum.Y - viewport.Offset.Y > 2;
        }

        private static string Visible(SelectableTextBlock block) => block.Inlines is { Count: > 0 } spans
            ? string.Concat(spans.OfType<Run>().Select(r => r.Text)) : block.Text ?? "";

        private async Task Scan(int direction = 1, BodyHit? initial = null)
        {
            if (!Current || !bar.IsVisible || Composing(query) || host.selected is not { } task) return;
            debounce.Stop();
            var term = query.Text ?? "";
            if (term != taskTerms) taskTerms = null;
            bool fromList = taskTerms != null;
            var old = term == searched && active >= 0 ? hits[active] : default;
            var ordinal = term == searched ? restoreMatch : null;
            restoreMatch = null;
            // Streaming updates only replace the final, uncommitted block. Reuse the completed scan.
            bool refreshLive = indexed && searched == term;
            if (refreshLive)
            {
                while (hits.Count > 0 && hits[^1].Seq == null) hits.RemoveAt(hits.Count - 1);
                if (active >= hits.Count) { Unmark(); active = -1; }
            }
            else ClearMatches();
            searched = term;
            if (string.IsNullOrWhiteSpace(term)) return;
            if (initial != null)
            {
                // Jump straight to the persisted message while the other positions are computed.
                hits.Add((initial.Sequence, initial.Block, initial.Offset));
                active = 0;
                Highlight();
                hits.Clear();
                active = -1;
                counter.Text = "";
            }
            int scan = scanVersion;
            bool Valid() => scan == scanVersion && Current && bar.IsVisible && query.Text == term &&
                host.selected?.Id == task.Id;
            void Include(long? seq, int block, string value)
            {
                int offset = 0;
                while (hits.Count < 10000 && (offset = value.IndexOf(term, offset, StringComparison.OrdinalIgnoreCase)) >= 0)
                {
                    hits.Add((seq, block, offset));
                    offset += term.Length;
                }
            }

            scanning = true;
            // Keep the connection on its owning dispatcher, yielding between bounded reads.
            // Only positions survive a batch. A new query, navigation or history revision cancels it.
            try
            {
                var range = refreshLive ? default : host.db.TranscriptBounds(task.Id);
                var cursor = range.First;
                while (!refreshLive && Valid())
                {
                    var rows = host.db.TranscriptPage(task.Id, range, cursor, false, PageSize);
                    if (rows.Count == 0) break;
                    var placeholder = T("[凭据]", "[Credential]");
                    var visible = fromList ? await Task.Run(() =>
                        rows.Select(r => VisibleTaskText(r.Message, placeholder)).ToArray()) : null;
                    if (!Valid()) return;
                    for (int index = 0; index < rows.Count; index++)
                    {
                        var row = rows[index];
                        int block = 0;
                        foreach (var value in visible?[index] ?? host.SearchableText(row.Message))
                            if (value.Length > 0) Include(row.Seq, block++, value);
                        if (hits.Count >= 10000) break;
                    }
                    if (hits.Count >= 10000 || rows[^1].Seq >= range.Last) break;
                    cursor = rows[^1].Seq + 1;
                    await Task.Delay(1);
                }
                if (!Valid()) return;
                indexed = true;
                if (!fromList) Include(null, 0, Visible(host.live));
                previous.IsEnabled = next.IsEnabled = hits.Count > 0;
                if (hits.Count == 0) { counter.Text = "0 / 0"; return; }
                active = ordinal.HasValue ? Math.Min(ordinal.Value, hits.Count - 1) :
                    direction < 0 ? hits.Count - 1 : Math.Max(0, hits.IndexOf(old));
                if (refreshLive && hits[active] == old && old.Seq.HasValue) UpdateCounter();
                else Highlight();
            }
            catch (Exception ex) when (ex is Microsoft.Data.Sqlite.SqliteException or InvalidDataException or ObjectDisposedException)
            {
                if (Valid()) { ClearMatches(); counter.Text = T("查找失败", "Find failed"); }
            }
            finally { if (scan == scanVersion) scanning = false; }
        }

        private void Navigate(int direction)
        {
            if (!Current || !bar.IsVisible || Composing(query)) return;
            if (query.Text != searched) { _ = Scan(direction); return; }
            if (scanning || hits.Count == 0) return;
            active = (active + direction + hits.Count) % hits.Count;
            Highlight();
        }

        private void UpdateCounter() => counter.Text = $"{active + 1} / {hits.Count}" + (hits.Count == 10000 ? "+" : "");

        private void Highlight()
        {
            Unmark();
            var (seq, block, start) = hits[active];
            SelectableTextBlock? target;
            if (seq is long key)
            {
                if (!host.mounted.ContainsKey(key)) host.ShowHistory(key);
                if (!host.mounted.TryGetValue(key, out var root)) { ClearMatches(); return; }
                target = root.GetLogicalDescendants().Prepend(root).OfType<SelectableTextBlock>()
                    .Where(t => Visible(t).Length != 0).ElementAtOrDefault(block);
            }
            else
            {
                if (host.moreRecent) host.ShowHistory(null);
                target = host.live;
            }
            if (target == null) { ClearMatches(); return; }
            string value = Visible(target);
            if (start > value.Length || !value.AsSpan(start).StartsWith(searched, StringComparison.OrdinalIgnoreCase))
            {
                ClearMatches();
                return;
            }
            UpdateCounter();
            if (target.MaxLines != 0 && target.Parent is StackPanel group &&
                group.Children.Count == 2 && group.Children[1] is Button toggle)
                toggle.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            // Opening Find alone must not pin the transcript to an older turn.
            reading ??= viewport.Offset.Y;
            ReadingVersion++;
            savedMark = (target.SelectionStart, target.SelectionEnd, target.SelectionBrush);
            target.SelectionBrush = Brush.Parse(host.Dark ? "#AA966C14" : "#B3FFCD43");
            marked = target;
            target.SelectionStart = start;
            target.SelectionEnd = start + searched.Length;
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
