// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Controls.Presenters;
using Avalonia.Input;
using Avalonia.VisualTree;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private Action? findInReader;
    private sealed record ReadingPosition(Vector Offset, int Start, int End, string? Query, int Match);

    private sealed class ReaderFind
    {
        private readonly ScrollViewer scroll;
        private readonly TextBox query;
        private readonly TextBlock count;
        private readonly Button previous, next, toggle;
        private readonly Grid bar;
        private readonly List<int> matches = [];
        private TextBox? article;
        private int current = -1, revision;
        private bool restoring;

        internal ReaderFind(Workbench host, Grid layout, Grid header, ScrollViewer scroll)
        {
            this.scroll = scroll;
            string label = host.T("在页面中查找", "Find on page");
            toggle = Place(header, host.IconAction("search",label,() => { Find(); return Task.CompletedTask; }),1);
            AutomationProperties.SetAutomationId(toggle,"reader.find");
            bar = Place(layout, GridOf("*,Auto,Auto,Auto,Auto"),0,1);
            bar.Margin = new(0,10,0,0);
            query = Place(bar,new TextBox { Watermark=label, MaxLength=512, VerticalAlignment=VerticalAlignment.Center });
            AutomationProperties.SetName(query,label);
            AutomationProperties.SetAutomationId(query,"reader.query");
            count = Place(bar,host.Text("",13),1);
            count.Margin = new(8,0);
            count.Foreground = host.Muted;
            Button Action(int col,string id,string icon,string title,Action act)
            {
                var b = Place(bar,host.IconAction(icon,title,()=> { act(); return Task.CompletedTask; }),col);
                AutomationProperties.SetAutomationId(b,"reader."+id);
                return b;
            }
            previous = Action(2,"previous","down",host.T("上一处","Previous match"),()=>Step(-1));
            previous.RenderTransform = new RotateTransform(180);
            next = Action(3,"next","down",host.T("下一处","Next match"),()=>Step(1));
            Action(4,"close","remove",host.T("关闭查找","Close find"),()=>Close());
            query.PropertyChanged += (_,e) =>
            {
                if (!restoring && e.Property==TextBox.TextProperty) Index();
            };
            query.KeyDown += (_,e) =>
            {
                if (e.Key!=Key.Enter || TextFlowView.Composing(query)) return;
                e.Handled=true;
                Step(e.KeyModifiers.HasFlag(KeyModifiers.Shift) ? -1 : 1);
            };
        }

        internal void Busy(bool loading)
        {
            toggle.IsEnabled = bar.IsEnabled = !loading && article != null;
        }

        internal void Find()
        {
            if (!toggle.IsVisible || !toggle.IsEnabled) return;
            bar.IsVisible = true;
            query.Focus();
            query.SelectAll();
        }

        internal bool Close()
        {
            if (!bar.IsVisible) return false;
            bar.IsVisible = false;
            query.Text = "";
            article?.Focus();
            return true;
        }

        internal ReadingPosition Save() => new(scroll.Offset,article?.SelectionStart??0,
            article?.SelectionEnd??0,bar.IsVisible ? query.Text??"" : null,current);

        internal void Bind(TextBox? text, ReadingPosition? position)
        {
            revision++;
            article = text;
            toggle.IsVisible = text!=null;
            restoring = true;
            query.Text = position?.Query ?? "";
            bar.IsVisible = text!=null && position?.Query!=null;
            restoring = false;
            Index(position);
            if (position == null) return;
            if (text!=null)
            {
                text.SelectionStart = position.Start;
                text.SelectionEnd = position.End;
            }
            int generation = revision;
            Dispatcher.UIThread.Post(() =>
            {
                if (generation==revision && scroll.IsAttachedToVisualTree())
                    scroll.Offset = position.Offset;
            }, DispatcherPriority.Background);
        }

        private void Index(ReadingPosition? restore = null)
        {
            revision++;
            matches.Clear();
            string word = query.Text ?? "";
            if (article?.Text is { } body && !string.IsNullOrWhiteSpace(word))
                for (int start=0; (start=body.IndexOf(word,start,StringComparison.OrdinalIgnoreCase))>=0; start+=word.Length)
                    matches.Add(start);
            previous.IsEnabled = next.IsEnabled = matches.Count>1;
            current = -1;
            if (matches.Count==0)
            {
                count.Text = string.IsNullOrWhiteSpace(word) ? "" : "0/0";
                if (article!=null && restore==null) article.SelectionEnd = article.SelectionStart;
                return;
            }
            if (restore!=null)
            {
                current = Math.Clamp(restore.Match,0,matches.Count-1);
                count.Text = $"{current+1}/{matches.Count}";
            }
            else Step(1);
        }

        internal void Step(int direction)
        {
            if (!bar.IsVisible) { Find(); return; }
            if (!bar.IsEnabled || article is not { } text || matches.Count==0) return;
            current = (current+direction+matches.Count)%matches.Count;
            count.Text = $"{current+1}/{matches.Count}";
            int start = matches[current];
            text.SelectionStart = start;
            text.SelectionEnd = start + query.Text!.Length;
            int generation = ++revision;
            Dispatcher.UIThread.Post(() =>
            {
                if (generation!=revision || !text.IsAttachedToVisualTree() ||
                    text.GetVisualDescendants().OfType<TextPresenter>().FirstOrDefault() is not { } presenter) return;
                var rect = presenter.TextLayout.HitTestTextPosition(start);
                if (presenter.TranslatePoint(rect.Position,scroll) is { } point)
                    scroll.Offset = new(0,Math.Max(0,scroll.Offset.Y+point.Y-scroll.Viewport.Height*.3));
            },DispatcherPriority.Background);
        }
    }
}
