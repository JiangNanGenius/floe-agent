// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private sealed class ModelSelection
    {
        internal readonly StackPanel Body = new() { Spacing = 5 };
        private readonly TextBox search = new() { MaxLength = 256 };
        private readonly ListBox list = new() { MaxHeight = 165, SelectionMode = SelectionMode.Multiple | SelectionMode.Toggle };
        private readonly List<string> chosen = [];
        private readonly TextBox primary;
        private readonly TextBlock summary;
        private readonly Workbench host;
        private string[] online = [], presets = [];
        private bool updating;
        internal string[] Additional => chosen.Where(id => id != primary.Text?.Trim()).ToArray();

        internal ModelSelection(Workbench host, TextBox primary)
        {
            this.host = host;
            this.primary = primary;
            summary = host.Text("",13);
            search.Watermark = host.T("搜索模型，可多选", "Search and select multiple models");
            AutomationProperties.SetAutomationId(search,"settings.modelSearch");
            AutomationProperties.SetAutomationId(list,"settings.suggestions");
            Body.Children.Add(search);
            Body.Children.Add(summary);
            Body.Children.Add(list);
            search.PropertyChanged += (_,e) => { if (!updating && e.Property == TextBox.TextProperty) Render(); };
            primary.PropertyChanged += (_,e) =>
            {
                if (updating || e.Property != TextBox.TextProperty) return;
                chosen.Clear();
                Render();
            };
            list.SelectionChanged += (_,e) =>
            {
                if (updating) return;
                static string Id(string label) => label[(label.IndexOf(" · ",StringComparison.Ordinal)+3)..];
                foreach (string row in e.RemovedItems) chosen.Remove(Id(row));
                foreach (string row in e.AddedItems)
                    if (!chosen.Contains(Id(row))) chosen.Add(Id(row));
                updating = true;
                primary.Text = chosen.FirstOrDefault() ?? "";
                updating = false;
                Count();
            };
        }

        internal void Update(string[] fetched, string[] catalog, bool reset)
        {
            online = fetched;
            presets = catalog.Except(fetched,StringComparer.Ordinal).ToArray();
            if (reset)
            {
                chosen.Clear();
                updating = true;
                search.Text = "";
                updating = false;
            }
            else chosen.RemoveAll(id => !online.Contains(id) && !presets.Contains(id));
            Render();
        }

        private void Count()
        {
            int count = Additional.Length + (string.IsNullOrWhiteSpace(primary.Text) ? 0 : 1);
            summary.Text = host.T($"在线 {online.Length} · 预设 {presets.Length} · 已选 {count}，首个为主模型",
                $"Online {online.Length} · Presets {presets.Length} · Selected {count}, first is primary");
            if (list.ItemCount == 0) summary.Text += host.T(" · 无匹配", " · No matches");
        }

        private void Render()
        {
            updating = true;
            string term = search.Text?.Trim() ?? "";
            var rows = online.Select(id => host.T("在线","Online")+" · "+id)
                .Concat(presets.Select(id => host.T("预设","Preset")+" · "+id))
                .Where(label => label.Contains(term,StringComparison.OrdinalIgnoreCase)).ToArray();
            list.Selection.Clear();
            list.ItemsSource = rows;
            for (int i=0; i<rows.Length; i++)
                if (chosen.Contains(rows[i][(rows[i].IndexOf(" · ",StringComparison.Ordinal)+3)..])) list.Selection.Select(i);
            Body.IsVisible = online.Length + presets.Length != 0;
            list.IsVisible = rows.Length > 0;
            Count();
            updating = false;
        }
    }
}
