// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Globalization;
using System.Text.Json;
using Floe.Windows.Link;

namespace Floe.Windows;

internal sealed record FollowUpResult(string Outcome, string? Baseline = null, string? Draft = null);

internal sealed partial class Runtime
{
    // No model, shell, tool call or network request. Material is always data.
    private static void CheckFollowFolder(ProjectGrant grant, string folder)
    {
        if (!grant.Files || !grant.Current() || folder.Contains('\\') || folder.Contains(':') ||
            folder.Any(char.IsControl) || folder != "." && folder.Split('/').Any(p =>
                p.Length == 0 || p.StartsWith('.') || p.EndsWith('.') || p.EndsWith(' ')))
            throw new DeviceFailure("notShared");
        try
        {
            GuardExport(grant.Root, folder, allowDirectory: true);
            if (!Directory.Exists(Path.Combine(grant.Root, folder))) throw new DeviceFailure("notShared");
        }
        catch (Exception e) when (e is not OutOfMemoryException) { throw new DeviceFailure("notShared"); }
    }

    internal static IDisposable BindFollowFolder(ProjectGrant grant, string relative, out string key)
    {
        CheckFollowFolder(grant, relative);
        try
        {
            var folder = new WorkspaceFolder(grant.Root);
            if (folder.Version != grant.Stamp) throw new IOException();
            var pins = WorkspaceTransfer.BindFollowDirectory(folder, relative, out key);
            try { CheckFollowFolder(grant, relative); return pins; }
            catch { pins.Dispose(); throw; }
        }
        catch (Exception e) when (e is not OutOfMemoryException) { throw new DeviceFailure("notShared"); }
    }

    internal static IDisposable? PinFollowFolder(ProjectGrant grant, FollowUp plan)
    {
        if (plan.GrantId != grant.Id || string.IsNullOrEmpty(plan.Binding)) return null;
        try
        {
            var pins = BindFollowFolder(grant, plan.Folder, out var key);
            if (key == plan.Binding) return pins;
            pins.Dispose();
            return null;
        }
        catch (DeviceFailure) { return null; }
    }

    private static string? QuoteLine(string row, bool chinese)
    {
        // No spreadsheet formulas, execution, currency assumptions or inferred prices.
        var fields = row.Split(',');
        if (fields.Length is not (2 or 3)) return null;
        static bool Number(string s, out decimal n) => decimal.TryParse(s.Trim(),
            NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out n) && n >= 0 && n <= 1_000_000_000;
        string label = fields[0].Trim();
        if (label.Length == 0 || label.Length > 160 || !Number(fields[1], out decimal quantity)) return null;
        if (fields.Length < 3 || fields[2].Trim() is "" or "-" or "?" or "待定")
            return label + " × " + fields[1].Trim() + (chinese ? " · 单价待核对" : " · Check unit price");
        if (!Number(fields[2], out decimal price)) return null;
        var total = (quantity * price).ToString("G29", CultureInfo.InvariantCulture);
        return label + " · " + fields[1].Trim() + " × " + fields[2].Trim() +
            (chinese ? " · 小计 " : " · Subtotal ") + total;
    }

    internal static FollowUpResult ReadFollowUp(ProjectGrant grant, FollowUp plan, bool chinese, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        using var pins = PinFollowFolder(grant, plan) ?? throw new DeviceFailure("notShared");
        var folder = new WorkspaceFolder(grant.Root);
        if (folder.Version != grant.Stamp) throw new DeviceFailure("notShared");
        var (items, limited) = folder.List(plan.Folder, token);
        if (limited) throw new InvalidDataException();
        var utf8 = new UTF8Encoding(false, true);
        // Compare by file, not by the aggregate directory. Publish this map only
        // in the transaction that accepts the check, never on cancellation/failure.
        var previous = plan.Baseline == null ? new Dictionary<string, string>() :
            JsonSerializer.Deserialize<Dictionary<string, string>>(plan.Baseline) ?? throw new InvalidDataException();
        var sources = new SortedDictionary<string, string>(StringComparer.Ordinal);
        var lines = new List<string>();
        bool changed = false;
        long budget = WorkspaceFolder.MaxBytes;
        foreach (var item in items)
        {
            token.ThrowIfCancellationRequested();
            if (item.Directory || Path.GetExtension(item.Relative).ToLowerInvariant() is not
                (".txt" or ".md" or ".csv")) continue;
            FileStream source;
            try { source = OpenExportFile(grant.Root, item.Relative); }
            catch (DeviceFailure) { continue; } // Protected names, links, or private files.
            byte[] data;
            using (source)
            {
                data = folder.Read(item.Relative, budget, token, source);
                CheckExportPath(grant.Root, item.Relative, false, false);
            }
            budget -= data.Length;
            string content;
            try { content = utf8.GetString(data).TrimStart('\uFEFF'); }
            catch (DecoderFallbackException) { continue; }
            if (string.IsNullOrWhiteSpace(content) || content.Contains('\0')) continue;
            string name = Path.GetFileName(item.Relative);
            var key = Digest(utf8.GetBytes(OperatingSystem.IsWindows() ? name.ToUpperInvariant() : name));
            var hash = Digest(data);
            sources.Add(key, hash);
            if (previous.GetValueOrDefault(key) == hash) continue;
            changed = true;
            using var reader = new StringReader(content);
            int used = 0;
            bool quote = false;
            while (reader.ReadLine() is { } row && used < 100)
            {
                if (string.IsNullOrWhiteSpace(row)) continue;
                if (plan.Kind == "quote" && !quote && used == 0)
                {
                    var header = row.Replace(" ", "").Trim().ToLowerInvariant();
                    quote = header is "项目,数量,单价" or "品名,数量,单价" or "item,quantity,unitprice";
                    if (quote) continue;
                }
                string display = quote && row.Length < 512 ? QuoteLine(row, chinese) ?? row : row;
                string excerpt = string.Concat(display.Trim().EnumerateRunes().Take(260)
                    .Where(r => !Rune.IsControl(r) || r.Value == 9).Select(r => r.Value == 9 ? " " : r.ToString()));
                lines.Add((used++ == 0 ? name + " · " : "  ") + excerpt);
            }
        }
        token.ThrowIfCancellationRequested();
        using var checkedAgain = PinFollowFolder(grant, plan) ?? throw new DeviceFailure("notShared");
        var baseline = JsonSerializer.Serialize(sources);
        if (sources.Count == 0) return new("empty", baseline);
        if (!changed) return new("unchanged", baseline);
        string title = plan.Kind == "quote" ? (chinese ? "报价草稿" : "Quote draft") :
            (chinese ? "项目简报" : "Project brief");
        var result = new StringBuilder(title);
        int remaining = 8192 - utf8.GetByteCount(title);
        foreach (string line in lines)
        {
            int length = utf8.GetByteCount(line) + 1;
            if (length > remaining - 5) { result.Append("\n…"); break; }
            result.Append('\n').Append(line);
            remaining -= length;
        }
        return new("draft", baseline, result.ToString());
    }
}

// Keep Windows directory handles open across the operation. Never use a creation
// timestamp alone as the identity of a Windows follow-up.
internal static partial class WorkspaceTransfer
{
    internal static IDisposable BindFollowDirectory(WorkspaceFolder folder, string relative, out string key)
    {
        string path = relative == "." ? folder.Root : Path.GetFullPath(relative, folder.Root);
        var pins = new DirectoryPins();
        try
        {
            pins.Hold(path);
            long stamp = ProjectGrant.RootStamp(path);
            if (ProjectGrant.RootStamp(folder.Root) != folder.Version) throw new IOException();
            if (OperatingSystem.IsWindows())
            {
                static string Id(string name)
                {
                    using var handle = CreateFileW(name, 0x80, 3, 0, 3, 0x02200000, 0);
                    var (volume, index) = Runtime.TerminalDirectoryId(handle, name);
                    if (volume == 0) throw new IOException();
                    return FormattableString.Invariant($"{volume:X8}:{index:X16}");
                }
                string root = Id(folder.Root);
                string child = relative == "." ? root : Id(path);
                key = FormattableString.Invariant($"win:{root}:{child}:{folder.Version:X16}:{stamp:X16}");
            }
            else
            {
                // Existing macOS compatibility host has no Windows file IDs.
                if (!OperatingSystem.IsMacOS()) throw new IOException();
                key = FormattableString.Invariant($"compat:{folder.Version:X16}:{stamp:X16}");
            }
            return pins;
        }
        catch { pins.Dispose(); throw; }
    }
}
