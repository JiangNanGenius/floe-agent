// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — shared bounds.
//
// Network and content ceilings for configured skills and MCP servers. Values
// mirror the Floe Windows Host table where a counterpart exists so
// cross-platform behavior stays aligned.

namespace Floe.Windows.Extensions;

public static class ExtensionLimits
{
    /// <summary>One SKILL.md or MCP tool result returned to the model.</summary>
    public const int MaxSkillBytes = 256 * 1024;
    public const int MaxToolResultBytes = 256 * 1024;

    /// <summary>Raw JSON-RPC / SSE payload accepted from an MCP server.</summary>
    public const int MaxResponseBytes = 4 * 1024 * 1024;

    /// <summary>MCP catalog bounds per server.</summary>
    public const int MaxToolsPerServer = 256;
    public const int MaxToolSchemaBytes = 64 * 1024;
    public const int MaxDiscoveryPages = 8;
    public const int MaxFullToolNameChars = 128;

    /// <summary>Default per-request network bound (connect is bounded at 15s).</summary>
    public static readonly TimeSpan RequestTimeout = TimeSpan.FromSeconds(30);

    /// <summary>Approval prompt body bound (arguments summary shown to the user).</summary>
    public const int MaxApprovalTextBytes = 2 * 1024;

    /// <summary>Configured entry name bound (skill names, MCP server names).</summary>
    public const int MaxNameChars = 64;
}
