// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — mode policy.
//
// Modes are the lowercase Floe canonical names (mirrors Floe.Windows.Host):
//   chat  — extensions offer nothing.
//   plan  — extensions offer nothing.
//   agent — full extension surface: skill.read plus every approved MCP tool.
// The boundary is enforced in ExtensionService.ExecuteAsync (not only in
// Describe), so a forged tool call still hits the same check.

namespace Floe.Windows.Extensions;

public enum ExtensionMode
{
    Chat,
    Plan,
    Agent,
}

public static class ExtensionModePolicy
{
    public static ExtensionMode Parse(string mode)
    {
        if (string.IsNullOrWhiteSpace(mode))
        {
            throw ExtensionException.Validation("mode is required: \"chat\", \"plan\" or \"agent\"");
        }
        return mode.Trim() switch
        {
            "chat" => ExtensionMode.Chat,
            "plan" => ExtensionMode.Plan,
            "agent" => ExtensionMode.Agent,
            var other => throw ExtensionException.Validation(
                $"unknown mode \"{other}\"; mode must be lowercase \"chat\", \"plan\" or \"agent\""),
        };
    }
}
