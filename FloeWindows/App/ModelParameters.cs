// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using System.Globalization;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    // Agent and Plan use the same profile-level selection as the composer.
    // Chat keeps its conversation override, including the fast option.
    private sealed class ModelParameters
    {
        internal readonly TextBox Context = new(), Output = new();
        internal readonly ComboBox Effort = new() { MinWidth = 120 };
        internal readonly ToggleSwitch Omit = Switch(false);
        internal readonly Control Body;
        private readonly string?[] levels = [null, .. EffortBinding.Levels.Where(x => x != "fast")];
        private (string?,string?,int,bool?) original;
        private (string?,string?,int,bool?) State => (Context.Text, Output.Text, Effort.SelectedIndex, Omit.IsChecked);
        internal bool Edited => State != original;
        internal string? Choice => levels[Math.Max(0, Effort.SelectedIndex)];

        internal ModelParameters(Workbench host)
        {
            string L(string zh,string en) => host.T(zh,en);
            AutomationProperties.SetAutomationId(Context,"settings.contextTokens");
            AutomationProperties.SetAutomationId(Output,"settings.maxOutputTokens");
            AutomationProperties.SetAutomationId(Effort,"settings.reasoningEffort");
            AutomationProperties.SetAutomationId(Omit,"settings.omitReasoning");
            Effort.ItemsSource = levels.Select(host.EffortTitle).ToArray();
            Omit.IsCheckedChanged += (_,_) => Effort.IsEnabled = Omit.IsChecked != true;
            Output.Watermark = L("供应商默认","Provider default");
            Control Limit(TextBox input,string title,int[] values)
            {
                var presets = new WrapPanel();
                foreach (var value in values)
                {
                    var button = host.Do(value == 0 ? L("默认","Default") : value == 1048576 ? "1M" : $"{value / 1024}K",
                        () => input.Text = value == 0 ? "" : value.ToString(CultureInfo.InvariantCulture));
                    button.Margin = new(0,3,4,0);
                    presets.Children.Add(button);
                }
                input.Width = 154;
                return new StackPanel { Children = { host.Field(title,input), presets } };
            }
            Body = new StackPanel { Spacing=8, Children = {
                host.Group(host.Field(L("省略思考参数","Omit reasoning parameters"),Omit),
                    host.Field(L("思考强度","Reasoning effort"),Effort)),
                host.Text(L("智能体和计划共用此设置。聊天可单独选择。仅支持的模型会收到思考参数。",
                    "Agent and Plan share this preference. Chat has its own choice. Only supported models receive reasoning parameters."),12),
                host.Group(Limit(Context,L("上下文大小","Context window"),[32768,65536,131072,262144,1048576]),
                    Limit(Output,L("最大输出","Max output"),[4096,8192,16384,32768,65536,0])),
                host.Text(L("单位为 token。最大输出留空使用供应商默认值。多选时，手动设置会应用到所选模型。",
                    "Limits are in tokens. Leave output blank for the provider default. Manual settings apply to all selected models."),12)
            }};
        }

        internal void Load(ModelProfile? item, string? level)
        {
            Context.Text = item?.ContextTokens.ToString(CultureInfo.InvariantCulture) ?? "";
            Output.Text = item is { MaxOutputTokens: > 0 } ? item.MaxOutputTokens.ToString(CultureInfo.InvariantCulture) : "";
            Omit.IsChecked = item?.OmitReasoningParameters == true;
            Effort.SelectedIndex = Math.Max(0, Array.IndexOf(levels, level));
            original = State;
        }

        internal static int DefaultContext(string endpoint, string remote) =>
            ProviderChoices.Value.FirstOrDefault(p => p.Address == endpoint)?.ContextWindows.GetValueOrDefault(remote,128000) ?? 128000;

        internal bool TryRead(string endpoint, string id, out int context, out int output, out TextBox? invalid)
        {
            invalid = null;
            context = DefaultContext(endpoint,id);
            output = 0;
            static bool Parse(string text, out int result) =>
                int.TryParse(text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out result);
            if (Context.Text is { Length: > 0 } window && (!Parse(window,out context) || context <= 0))
                invalid = Context;
            else if (Output.Text is { Length: > 0 } limit && (!Parse(limit,out output) || output > context))
                invalid = Output;
            return invalid == null;
        }
    }
}
