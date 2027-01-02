// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — user settings parsing and validation.
//
// The coordinator UI edits the same JSON and validates it before saving;
// ConfigureAsync re-validates defensively so a hand-edited file still fails
// with actionable errors. Errors always name the offending entry, e.g.
// "mcp[1].url: MCP endpoints must use https".
//
// Shape (exactly two keys, no extras, no embedded secrets):
//   {"skills":["C:\\Skills\\floe-network\\SKILL.md"],
//    "mcp":[{"name":"Docs","url":"https://mcp.example.com/mcp"}]}

using System.Text.Json;
using System.Text.Json.Nodes;

namespace Floe.Windows.Extensions;

public sealed record SkillConfigEntry(string Path);

public sealed record McpServerConfigEntry(string Name, Uri Url);

public sealed record ExtensionConfiguration(
    IReadOnlyList<SkillConfigEntry> Skills,
    IReadOnlyList<McpServerConfigEntry> McpServers);

public static class ExtensionConfig
{
    public static ExtensionConfiguration Parse(string configJson, bool allowInsecureLoopback)
    {
        if (string.IsNullOrWhiteSpace(configJson))
        {
            throw ExtensionException.Validation("extensions settings are empty; expected {\"skills\":[],\"mcp\":[]}");
        }

        JsonNode? root;
        try
        {
            root = JsonNode.Parse(configJson);
        }
        catch (JsonException ex)
        {
            throw ExtensionException.Validation($"extensions settings are not valid JSON: {ex.Message}");
        }
        if (root is not JsonObject obj)
        {
            throw ExtensionException.Validation("extensions settings must be a JSON object with \"skills\" and \"mcp\" arrays");
        }
        foreach (var key in obj)
        {
            if (key.Key is not ("skills" or "mcp"))
            {
                throw ExtensionException.Validation($"unsupported key \"{key.Key}\"; only \"skills\" and \"mcp\" are supported");
            }
        }
        if (obj["skills"] is not JsonArray skills)
        {
            throw ExtensionException.Validation("missing \"skills\" array; expected {\"skills\":[],\"mcp\":[]}");
        }
        if (obj["mcp"] is not JsonArray mcp)
        {
            throw ExtensionException.Validation("missing \"mcp\" array; expected {\"skills\":[],\"mcp\":[]}");
        }

        var parsedSkills = new List<SkillConfigEntry>();
        var seenSkillPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        for (var i = 0; i < skills.Count; i++)
        {
            var node = skills[i];
            if (node is not JsonValue value || !value.TryGetValue<string>(out var path) || string.IsNullOrWhiteSpace(path))
            {
                throw ExtensionException.Validation($"skills[{i}]: expected an absolute path to a SKILL.md file");
            }
            path = path.Trim();
            if (path.Length > 4096 || !Path.IsPathFullyQualified(path) && WindowsSkillHub.Find(path) == null)
            {
                throw ExtensionException.Validation($"skills[{i}]: \"{Shorten(path)}\" is not an absolute path; enter the full path to SKILL.md");
            }
            if (!string.Equals(Path.GetFileName(path), "SKILL.md", StringComparison.OrdinalIgnoreCase))
            {
                throw ExtensionException.Validation($"skills[{i}]: \"{Shorten(path)}\" must point to a file named SKILL.md");
            }
            if (!seenSkillPaths.Add(path))
            {
                throw ExtensionException.Validation($"skills[{i}]: duplicate path \"{Shorten(path)}\"");
            }
            parsedSkills.Add(new SkillConfigEntry(path));
        }

        var parsedServers = new List<McpServerConfigEntry>();
        var seenServerNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        for (var i = 0; i < mcp.Count; i++)
        {
            var node = mcp[i];
            if (node is not JsonObject server)
            {
                throw ExtensionException.Validation($"mcp[{i}]: expected an object with \"name\" and \"url\"");
            }
            foreach (var key in server)
            {
                if (key.Key is not ("name" or "url"))
                {
                    throw ExtensionException.Validation($"mcp[{i}]: unsupported key \"{key.Key}\"; only \"name\" and \"url\" are supported");
                }
            }
            if (server["name"] is not JsonValue nameValue || !nameValue.TryGetValue<string>(out var name) || string.IsNullOrWhiteSpace(name))
            {
                throw ExtensionException.Validation($"mcp[{i}].name: expected a non-empty server name (letters, digits, \"-\" and \"_\")");
            }
            name = name.Trim();
            if (name.Length > ExtensionLimits.MaxNameChars || !IsSafeName(name))
            {
                throw ExtensionException.Validation(
                    $"mcp[{i}].name: \"{Shorten(name)}\" must be 1-{ExtensionLimits.MaxNameChars} characters of letters, digits, \"-\" or \"_\"");
            }
            if (!seenServerNames.Add(name))
            {
                throw ExtensionException.Validation($"mcp[{i}].name: duplicate server name \"{name}\"");
            }
            if (server["url"] is not JsonValue urlValue || !urlValue.TryGetValue<string>(out var urlText) || string.IsNullOrWhiteSpace(urlText))
            {
                throw ExtensionException.Validation($"mcp[{i}].url: expected an https endpoint URL for server \"{name}\"");
            }
            if (!Uri.TryCreate(urlText.Trim(), UriKind.Absolute, out var url))
            {
                throw ExtensionException.Validation($"mcp[{i}].url: \"{Shorten(urlText.Trim())}\" is not a valid URL");
            }
            ValidateServerUrl(i, name, url, allowInsecureLoopback);
            parsedServers.Add(new McpServerConfigEntry(name, url));
        }

        return new ExtensionConfiguration(parsedSkills, parsedServers);
    }

    private static void ValidateServerUrl(int index, string name, Uri url, bool allowInsecureLoopback)
    {
        var where = $"mcp[{index}].url";
        if (url.Scheme != Uri.UriSchemeHttps)
        {
            if (!(allowInsecureLoopback && url.Scheme == Uri.UriSchemeHttp && IsLoopbackHost(url.Host)))
            {
                throw ExtensionException.Validation($"{where}: \"{RedactUrl(url)}\" for server \"{name}\" must use https");
            }
        }
        if (!string.IsNullOrEmpty(url.UserInfo))
        {
            throw ExtensionException.Validation($"{where}: URLs with embedded credentials are blocked; store secrets outside the URL");
        }
        if (string.IsNullOrEmpty(url.Host))
        {
            throw ExtensionException.Validation($"{where}: URL has no host");
        }
        if (url.Host.EndsWith(".local", StringComparison.OrdinalIgnoreCase) ||
            url.Host.EndsWith(".internal", StringComparison.OrdinalIgnoreCase) ||
            url.Host.Equals("localhost", StringComparison.OrdinalIgnoreCase))
        {
            throw ExtensionException.Validation($"{where}: \"{RedactUrl(url)}\" is not a public host");
        }
    }

    internal static bool IsLoopbackHost(string host) =>
        string.Equals(host, "127.0.0.1", StringComparison.Ordinal) ||
        string.Equals(host, "::1", StringComparison.Ordinal) ||
        string.Equals(host, "[::1]", StringComparison.Ordinal);

    private static bool IsSafeName(string name)
    {
        foreach (var c in name)
        {
            if (char.IsAsciiLetterOrDigit(c) || c is '-' or '_')
            {
                continue;
            }
            return false;
        }
        return true;
    }

    internal static string RedactUrl(Uri url) => Shorten(url.GetLeftPart(UriPartial.Path));

    internal static string Shorten(string text) =>
        text.Length <= 160 ? text : text.Substring(0, 157) + "...";
}
