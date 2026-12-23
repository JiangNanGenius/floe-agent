// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — mode policy.
//
// Modes are the lowercase Floe canonical names:
//   chat  — public web tools plus authorized text reads only.
//   plan  — scoped investigation: chat tools plus directory listing/search.
//           No mutation of any kind.
//   agent — full tool surface.
// Mode checks are enforced inside ToolHost.ExecuteAsync (not only in
// Describe), so a forged tool call still hits the same boundary.

namespace Floe.Windows.Host;

public enum HostMode
{
    Chat,
    Plan,
    Agent,
}

public static class HostModePolicy
{
    public static HostMode Parse(string mode)
    {
        if (string.IsNullOrWhiteSpace(mode))
        {
            throw HostToolException.Validation("mode is required: \"chat\", \"plan\" or \"agent\"");
        }
        return mode.Trim() switch
        {
            "chat" => HostMode.Chat,
            "plan" => HostMode.Plan,
            "agent" => HostMode.Agent,
            var other => throw HostToolException.Validation(
                $"unknown mode \"{other}\"; mode must be lowercase \"chat\", \"plan\" or \"agent\""),
        };
    }

    /// <summary>Names offered in each mode. Agent offers the full catalog.</summary>
    public static bool IsOffered(string toolName, HostMode mode) => mode switch
    {
        HostMode.Agent => true,
        HostMode.Chat => ChatNames.Contains(toolName),
        HostMode.Plan => PlanNames.Contains(toolName),
        _ => false,
    };

    private static readonly HashSet<string> ChatNames = new(StringComparer.Ordinal)
    {
        "web.search",
        "web.fetch",
        "workspace.readFile",
    };

    private static readonly HashSet<string> PlanNames = new(ChatNames, StringComparer.Ordinal)
    {
        "workspace.listDirectory",
        "workspace.searchFiles",
    };
}
