// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — user-configured skills and MCP servers.
//
//   new ExtensionService(dataDirectory, approve)
//
//   * dataDirectory: durable Extensions state owned by the app (created if
//     missing). Catalog state is kept in memory per run; nothing sensitive is
//     persisted.
//   * approve: (title, text) => Task<bool>. Called before the first contact
//     with each configured MCP server and again before every MCP tool call.
//     Returning false skips the server / refuses the call.
//
//   ConfigureAsync(configJson, token) validates the settings document
//     {"skills":[absolute SKILL.md paths],"mcp":[{name,https-url}]}, loads
//     skills, then — only for approved servers — runs the Streamable HTTP MCP
//     initialize handshake and tools/list discovery. There is no autoexec:
//     skills stay inert text and remote tools are never invoked here.
//   Describe(mode) returns {name,description,parameters} entries; extensions
//     exist only in agent mode (skill.read plus mcp.<server>.<tool>).
//   ExecuteAsync(name, args, mode, token) reads a skill or calls an MCP tool
//     (approval required); any failure throws ExtensionException.
//
// SECURITY: configured URLs must be https without embedded credentials, no
// secrets are read or stored by this library, SKILL.md bodies are untrusted
// data, and MCP responses are bounded.

using System.Text;
using System.Text.Json.Nodes;

namespace Floe.Windows.Extensions;

public sealed class ExtensionService : IAsyncDisposable
{
    public const string SkillReadToolName = "skill.read";
    public const string McpToolPrefix = "mcp.";

    private readonly string _dataDirectory;
    private readonly Func<string, string, Task<bool>> _approve;
    private readonly McpClientOptions? _mcpOptions;

    private List<SkillDocument> _skills = new();
    private List<ConfiguredServer> _servers = new();
    private bool _configured;
    private bool _disposed;

    /// <summary>
    /// Test-only transport seam: when set, ConfigureAsync admits plain-http
    /// MCP endpoints on 127.0.0.1 / ::1 so the isolated wire tests can run a
    /// loopback server. Production callers never set this.
    /// </summary>
    internal bool AllowInsecureLoopbackEndpoints { get; init; }

    public ExtensionService(string dataDirectory, Func<string, string, Task<bool>> approve)
        : this(dataDirectory, approve, null)
    {
    }

    internal ExtensionService(string dataDirectory, Func<string, string, Task<bool>> approve,
        McpClientOptions? mcpOptions)
    {
        if (string.IsNullOrWhiteSpace(dataDirectory))
        {
            throw new ArgumentException("data directory is required", nameof(dataDirectory));
        }
        _dataDirectory = dataDirectory;
        _approve = approve ?? throw new ArgumentNullException(nameof(approve));
        _mcpOptions = mcpOptions;
        Directory.CreateDirectory(dataDirectory);
    }

    /// <summary>
    /// Validates the settings JSON, loads configured skills and, after
    /// explicit approval, discovers tools from every configured MCP server.
    /// </summary>
    public async Task ConfigureAsync(string configJson, CancellationToken token)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        token.ThrowIfCancellationRequested();

        var config = ExtensionConfig.Parse(configJson, AllowInsecureLoopbackEndpoints);

        var skills = new List<SkillDocument>();
        foreach (var entry in config.Skills)
        {
            token.ThrowIfCancellationRequested();
            skills.Add(SkillDiscovery.Load(entry.Path));
        }
        var skillNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var skill in skills)
        {
            if (!skillNames.Add(skill.Name))
            {
                throw ExtensionException.Validation(
                    $"duplicate skill name \"{skill.Name}\" in {ExtensionConfig.Shorten(skill.Path)}; skill names must be unique");
            }
        }

        var servers = new List<ConfiguredServer>();
        try
        {
            foreach (var entry in config.McpServers)
            {
                token.ThrowIfCancellationRequested();
                var approved = await ApproveSafelyAsync(
                    "Extensions",
                    $"Allow Floe to contact the configured MCP server \"{entry.Name}\" at {ExtensionConfig.RedactUrl(entry.Url)}? " +
                    "It can see the tools you call and the arguments you send.",
                    token).ConfigureAwait(false);
                if (!approved)
                {
                    continue; // never contact a server the user did not approve
                }
                var client = new McpServerClient(entry.Name, entry.Url, _mcpOptions);
                try
                {
                    await client.InitializeAsync(token).ConfigureAwait(false);
                    var tools = await client.ListToolsAsync(token).ConfigureAwait(false);
                    servers.Add(new ConfiguredServer(entry.Name, entry.Url, client, tools));
                }
                catch
                {
                    client.Dispose();
                    throw;
                }
            }
        }
        catch
        {
            foreach (var server in servers)
            {
                server.Client.Dispose();
            }
            Reset();
            throw;
        }

        foreach (var previous in _servers)
        {
            previous.Client.Dispose();
        }
        _skills = skills;
        _servers = servers;
        _configured = true;
    }

    /// <summary>Durable Extensions state directory owned by the app.</summary>
    public string DataDirectory => _dataDirectory;

    /// <summary>
    /// Tool descriptors offered in the mode. Extensions exist only in agent
    /// mode: skill.read (when skills are configured) and one entry per
    /// discovered MCP tool named mcp.&lt;server&gt;.&lt;tool&gt;.
    /// </summary>
    public JsonArray Describe(string mode)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        var parsed = ExtensionModePolicy.Parse(mode);
        var array = new JsonArray();
        if (parsed != ExtensionMode.Agent)
        {
            return array;
        }
        if (_skills.Count > 0)
        {
            var available = string.Join(", ", _skills.Select(s => s.Name));
            var names = new JsonArray();
            foreach (var skill in _skills)
            {
                names.Add(skill.Name);
            }
            array.Add(new JsonObject
            {
                ["name"] = SkillReadToolName,
                ["description"] = $"Read a configured skill's SKILL.md instructions (plain reference text, never executed). Available skills: {available}.",
                ["parameters"] = new JsonObject
                {
                    ["type"] = "object",
                    ["properties"] = new JsonObject
                    {
                        ["skill"] = new JsonObject
                        {
                            ["type"] = "string",
                            ["enum"] = names,
                        },
                    },
                    ["required"] = new JsonArray("skill"),
                    ["additionalProperties"] = false,
                },
            });
        }
        foreach (var server in _servers)
        {
            foreach (var tool in server.Tools)
            {
                var fullName = FullToolName(server.Name, tool.Name);
                if (fullName.Length > ExtensionLimits.MaxFullToolNameChars)
                {
                    continue;
                }
                array.Add(new JsonObject
                {
                    ["name"] = fullName,
                    ["description"] = DescribeMcpTool(server, tool),
                    ["parameters"] = tool.Parameters.DeepClone(),
                });
            }
        }
        return array;
    }

    /// <summary>
    /// Executes skill.read or an mcp.* tool. MCP calls require approval.
    /// Throws ExtensionException on any failure.
    /// </summary>
    public async Task<string> ExecuteAsync(string name, JsonObject args, string mode, CancellationToken token)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        var parsed = ExtensionModePolicy.Parse(mode);
        token.ThrowIfCancellationRequested();

        if (parsed != ExtensionMode.Agent)
        {
            throw ExtensionException.Validation($"tool \"{name}\" is not available in {mode} mode");
        }
        if (!IsExtensionToolName(name))
        {
            throw ExtensionException.NotFound($"unknown extension tool '{name}'");
        }
        if (!_configured)
        {
            throw new ExtensionException(ExtensionErrorCode.NotConfigured,
                "extensions are not configured; call ConfigureAsync first");
        }

        if (name == SkillReadToolName)
        {
            return ReadSkill(args);
        }
        return await CallMcpToolAsync(name, args, token).ConfigureAwait(false);
    }

    // MARK: - skill.read

    private string ReadSkill(JsonObject args)
    {
        if (args == null || args["skill"] is not JsonValue value || !value.TryGetValue<string>(out var skillName))
        {
            throw ExtensionException.Validation("skill.read requires a string \"skill\" argument");
        }
        var skill = _skills.FirstOrDefault(s => string.Equals(s.Name, skillName, StringComparison.Ordinal))
            ?? throw ExtensionException.NotFound(
                $"skill \"{ExtensionConfig.Shorten(skillName)}\" is not configured; available: {string.Join(", ", _skills.Select(s => s.Name))}");
        return skill.Content;
    }

    // MARK: - mcp.<server>.<tool>

    private async Task<string> CallMcpToolAsync(string fullName, JsonObject args, CancellationToken token)
    {
        var dot = fullName.LastIndexOf('.');
        if (dot <= McpToolPrefix.Length || dot == fullName.Length - 1)
        {
            throw ExtensionException.NotFound($"unknown extension tool '{fullName}'");
        }
        var serverName = fullName.Substring(McpToolPrefix.Length, dot - McpToolPrefix.Length);
        var toolName = fullName.Substring(dot + 1);
        if (fullName.Length > ExtensionLimits.MaxFullToolNameChars)
        {
            throw ExtensionException.NotFound($"unknown extension tool '{fullName}'");
        }
        var server = _servers.FirstOrDefault(s => string.Equals(s.Name, serverName, StringComparison.OrdinalIgnoreCase))
            ?? throw ExtensionException.NotFound($"MCP server \"{serverName}\" is not configured or was not approved");
        var tool = server.Tools.FirstOrDefault(t => string.Equals(t.Name, toolName, StringComparison.Ordinal))
            ?? throw ExtensionException.NotFound(
                $"MCP tool \"{toolName}\" is not offered by server \"{server.Name}\"; re-run ConfigureAsync to refresh the catalog");

        var approved = await ApproveSafelyAsync(
            "MCP tool",
            $"Allow calling extension tool \"{fullName}\" (MCP server \"{server.Name}\", tool \"{toolName}\") with these arguments?\n{BoundArguments(args)}",
            token).ConfigureAwait(false);
        if (!approved)
        {
            throw ExtensionException.Denied($"MCP tool \"{fullName}\"");
        }
        return await server.Client.CallToolAsync(tool.Name, args ?? new JsonObject(), token).ConfigureAwait(false);
    }

    private static string FullToolName(string serverName, string toolName) =>
        $"{McpToolPrefix}{serverName}.{toolName}";

    private static bool IsExtensionToolName(string name) =>
        name == SkillReadToolName || name.StartsWith(McpToolPrefix, StringComparison.Ordinal);

    private static string DescribeMcpTool(ConfiguredServer server, McpDiscoveredTool tool) =>
        $"[{server.Name} MCP] {tool.Description}";

    private static string BoundArguments(JsonObject args)
    {
        var text = (args ?? new JsonObject()).ToJsonString();
        if (Encoding.UTF8.GetByteCount(text) <= ExtensionLimits.MaxApprovalTextBytes)
        {
            return text;
        }
        var builder = new StringBuilder();
        var budget = ExtensionLimits.MaxApprovalTextBytes;
        foreach (var c in text)
        {
            var width = c <= 0x7F ? 1 : Encoding.UTF8.GetByteCount(c.ToString());
            if (width > budget)
            {
                break;
            }
            budget -= width;
            builder.Append(c);
        }
        return builder + " … (truncated)";
    }

    private async Task<bool> ApproveSafelyAsync(string title, string text, CancellationToken token)
    {
        bool approved;
        try
        {
            approved = await _approve(title, text).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested)
        {
            // The UI approval path cancelled on its own; treat as a refusal.
            return false;
        }
        token.ThrowIfCancellationRequested();
        return approved;
    }

    // MARK: - Dispose

    public ValueTask DisposeAsync()
    {
        if (_disposed)
        {
            return ValueTask.CompletedTask;
        }
        _disposed = true;
        Reset();
        return ValueTask.CompletedTask;
    }

    private void Reset()
    {
        foreach (var server in _servers)
        {
            server.Client.Dispose();
        }
        _servers = new List<ConfiguredServer>();
        _skills = new List<SkillDocument>();
        _configured = false;
    }

    private sealed record ConfiguredServer(
        string Name,
        Uri Url,
        McpServerClient Client,
        IReadOnlyList<McpDiscoveredTool> Tools);
}
