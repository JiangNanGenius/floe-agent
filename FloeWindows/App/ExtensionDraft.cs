// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Extensions;
using System.Text.Json.Nodes;

namespace Floe.Windows;

// Disabled entries live beside the enabled document. Existing runtimes see only the
// original ExtensionConfig schema; a settings preview never creates an MCP client.
internal sealed class ExtensionDraft
{
    internal const string Empty = """{"skills":[],"mcp":[]}""";
    internal sealed record Entry(bool Enabled, string Kind, int Index, JsonNode? Value);
    private readonly JsonObject active, paused;

    internal ExtensionDraft(string enabled, string disabled)
    {
        active = Read(enabled);
        paused = Read(disabled);
    }

    private static JsonObject Read(string text)
    {
        var root = JsonNode.Parse(text)?.AsObject() ?? throw new InvalidDataException();
        if (root["skills"] is not JsonArray || root["mcp"] is not JsonArray) throw new InvalidDataException();
        return root;
    }

    internal string Active => active.ToJsonString();
    internal string Paused => paused.ToJsonString();
    private JsonArray Rows(bool enabled, string kind) => (enabled ? active : paused)[kind]!.AsArray();

    internal IEnumerable<Entry> Entries()
    {
        foreach (var kind in new[] { "skills", "mcp" })
        foreach (bool enabled in new[] { true, false })
        {
            var rows = Rows(enabled, kind);
            for (int i = 0; i < rows.Count; ++i) yield return new(enabled, kind, i, rows[i]);
        }
    }

    private static ExtensionConfiguration Validate(JsonObject value)
    {
        var parsed = ExtensionConfig.Parse(value.ToJsonString(), allowInsecureLoopback: false);
        if (parsed.McpServers.Any(server => server.Url.Query != "" || server.Url.Fragment != "" ||
            Workbench.SensitiveExtensionValue(server.Name) || Workbench.SensitiveExtensionValue(server.Url.OriginalString)))
            throw new InvalidDataException();
        return parsed;
    }

    internal void ValidateActive() => Validate(active);

    internal static ExtensionConfiguration Inspect(Entry entry)
    {
        var one = Read(Empty);
        one[entry.Kind]!.AsArray().Add(entry.Value?.DeepClone());
        return Validate(one);
    }

    // Do not expose unrecognised fields, embedded credentials or malformed addresses
    // through the legacy JSON editor. Keep the original entry intact when disabling.
    internal bool Editable => active.Count == 2 && Entries().Where(e => e.Enabled).All(e =>
    {
        try { Inspect(e); return true; }
        catch { return false; }
    });

    internal void Add(string kind, JsonNode? value)
    {
        var row = new Entry(false, kind, -1, value);
        Inspect(row);
        var copy = active.DeepClone().AsObject();
        copy[kind]!.AsArray().Add(value?.DeepClone());
        Validate(copy);
        Rows(true, kind).Add(value?.DeepClone());
    }

    internal void Toggle(Entry entry, string original)
    {
        var from = Rows(entry.Enabled, entry.Kind);
        if (entry.Index < 0 || entry.Index >= from.Count || !ReferenceEquals(from[entry.Index], entry.Value))
            throw new InvalidOperationException();
        if (entry.Enabled)
        {
            // Only already-persisted, unsupported records can be quarantined verbatim.
            // Never let disabling a new invalid entry bypass validation at Save.
            try { Inspect(entry); }
            catch
            {
                if (!Read(original)[entry.Kind]!.AsArray().Any(item => JsonNode.DeepEquals(item, entry.Value)))
                    throw;
            }
            Rows(false, entry.Kind).Add(entry.Value?.DeepClone());
        }
        else Add(entry.Kind, entry.Value);
        from.RemoveAt(entry.Index);
    }

    internal void RemoveSkill(Entry entry)
    {
        if (entry.Kind != "skills") throw new InvalidOperationException();
        Remove(entry);
    }

    internal void Remove(Entry entry)
    {
        if (entry.Kind is not ("skills" or "mcp")) throw new InvalidOperationException();
        Inspect(entry);
        var rows = Rows(entry.Enabled,entry.Kind);
        if (entry.Index < 0 || entry.Index >= rows.Count || !ReferenceEquals(rows[entry.Index],entry.Value))
            throw new InvalidOperationException();
        rows.RemoveAt(entry.Index);
    }

    // Explicit local checks only. Never follow a UNC path, mapped share, cloud
    // placeholder, link or device while a user is inspecting a configuration.
    internal static string CheckSkill(string path) => ReadLocalSkill(path).Name;

    internal static SkillDocument ReadLocalSkill(string path)
    {
        if (WindowsSkillHub.Find(path) != null) return SkillDiscovery.Load(path);
        if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\", StringComparison.Ordinal) ||
            path.StartsWith("//", StringComparison.Ordinal)) throw new InvalidDataException();
        var full = Path.GetFullPath(path);
        var root = Path.GetPathRoot(full)!;
        if (OperatingSystem.IsWindows() && (full[root.Length..].Contains(':') ||
            new DriveInfo(root).DriveType is not (DriveType.Fixed or DriveType.Removable)))
            throw new InvalidDataException();
        var current = root;
        foreach (var part in full[root.Length..].Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            current = Path.Combine(current, part);
            if ((File.GetAttributes(current) & (FileAttributes.ReparsePoint | FileAttributes.Offline |
                FileAttributes.Device)) != 0) throw new InvalidDataException();
        }
        if (new FileInfo(full).Length is <= 0 or > ExtensionLimits.MaxSkillBytes) throw new InvalidDataException();
        return SkillDiscovery.Load(full);
    }
}
