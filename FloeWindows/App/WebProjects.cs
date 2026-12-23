// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows;

using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Floe.Windows.Host;

// Project IDs belong to one activation. Changing either switch replaces the
// grant, so even a replayed request for the same folder can't acquire files.
internal sealed class WebProject(string root, long stamp, bool files)
{
    internal string Id { get; } = Store.Uuid();
    internal string Root { get; } = root;
    internal long Stamp { get; } = stamp;
    internal bool Files { get; } = files;
    internal bool Revoked { get; private set; }
    internal void Revoke() => Revoked = true;
    internal bool Current(Store db)
    {
        if (!Revoked && db.WebStamp(Root) == Stamp) return true;
        Revoked = true;
        return false;
    }
}

internal sealed partial class Runtime
{
    // The review authorizes one version of one file. Pin its contents for the
    // duration of the prompt, including creates that permit an overwrite.
    private static async Task<string?> WebTarget(string root, string name, JsonObject args, CancellationToken token)
    {
        string relative = (string?)args["path"] ?? "";
        bool create = name == "workspace.createFile";
        GuardExport(root, relative, false, create);
        if (name == "workspace.readFile") return null;
        var path = new WorkspaceGuard(root).Resolve(relative, create);
        if (create && !File.Exists(path)) return "new";
        using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, true);
        if (input.Length > WorkspaceFolder.MaxBytes || !SameFile(input, path)) throw new UnauthorizedAccessException();
        return Convert.ToHexStringLower(await SHA256.HashDataAsync(input, token));
    }
}

internal sealed partial class Store
{
    // Never infer a grant from conversation history, global device control or a paired project.
    internal long? WebStamp(string root)
    {
        if (!WorkspaceFolder.LocalName(root, out var clean) || clean != root) return null;
        static bool ContainsPath(string parent, string child) =>
            WorkspaceFolder.Paths.Equals(parent, child) ||
            child.StartsWith(parent + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
        if (ContainsPath(root, DirectoryPath) || ContainsPath(DirectoryPath, root)) return null;
        EnsureWorkspaceRegistry();
        using var cmd = Cmd("SELECT 1 FROM local_workspace_roots WHERE location=@p0", root);
        return cmd.ExecuteScalar() == null ? null : PlanStamp(root);
    }

    internal Dictionary<string, string> RegisteredLabels()
    {
        EnsureWorkspaceRegistry();
        var names = new Dictionary<string, string>(WorkspaceFolder.Paths);
        using (var cmd = Cmd("SELECT location FROM local_workspace_roots ORDER BY seq DESC"))
        using (var reader = cmd.ExecuteReader())
            while (reader.Read())
                if (WorkspaceFolder.LocalName(reader.GetString(0), out var path)) names.TryAdd(path, "");
        return LocalLabels(names.Keys);
    }

    // Display labels do not register or grant access to the supplied folders.
    internal Dictionary<string, string> LocalLabels(IEnumerable<string> roots)
    {
        var names = roots.ToDictionary(path => path, _ => "", WorkspaceFolder.Paths);
        foreach (var path in names.Keys)
        {
            var name = WorkspaceName(path);
            names[path] = name.IndexOfAny(['/', '\\', ':']) >= 0 || name.Any(char.IsControl) ||
                string.IsNullOrWhiteSpace(name) ? Path.GetFileName(path) : name;
        }
        // The parent suffix is local to the desktop. PublicNames never uses it.
        foreach (var group in names.GroupBy(x => x.Value, StringComparer.OrdinalIgnoreCase).Where(g => g.Count() > 1).ToArray())
        {
            var items = group.Select(x => (x.Key, Parts: (Path.GetDirectoryName(x.Key) ?? Path.GetPathRoot(x.Key)!)[Path.GetPathRoot(x.Key)!.Length..]
                .Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))).ToArray();
            for (int i = 0; i < items.Length; i++)
            {
                var (root, parts) = items[i];
                for (int n = 1; n <= parts.Length; n++)
                {
                    var suffix = string.Join("/", parts.TakeLast(n));
                    if (items.Any(other => other.Key != root && string.Equals(suffix,
                        string.Join("/", other.Parts.TakeLast(n)), StringComparison.OrdinalIgnoreCase))) continue;
                    names[root] = suffix + "/" + group.Key;
                    break;
                }
                if (names[root].Equals(group.Key, StringComparison.OrdinalIgnoreCase))
                    names[root] += " · " + (i + 1);
            }
        }
        return names;
    }

    internal bool WebRunMatches(string owner, string run, string operation, WebProject? grant)
    {
        using var cmd = Cmd("""
            SELECT 1 FROM web_runs w JOIN threads t ON t.id=w.owner AND t.run=w.run
            JOIN device_runs d ON d.owner=w.owner AND d.run=w.run
            JOIN web_bindings b ON b.owner=w.owner AND b.run=w.run
            JOIN operations o ON o.peer='local-web' AND o.op=b.operation
            WHERE w.owner=@p0 AND w.run=@p1 AND b.operation=@p2 AND b.project=@p3
              AND b.root=@p4 AND t.root=b.root AND b.stamp=@p5 AND b.files=@p6 AND t.mode=@p7
            """, owner, run, operation, grant?.Id ?? "", grant?.Root ?? "", grant?.Stamp ?? 0,
                grant?.Files == true ? 1 : 0, grant?.Files == true ? "agent" : "chat");
        return cmd.ExecuteScalar() != null;
    }
}
