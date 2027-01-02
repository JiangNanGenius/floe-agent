// SPDX-License-Identifier: MPL-2.0
using Microsoft.Data.Sqlite;
using System.Security.Cryptography;
using System.Text.Json;
#if WINDOWS
using System.Security.AccessControl;
using System.Security.Principal;
#endif

namespace Floe.Windows;

// Only the location record stays in LocalAppData. The single-instance owner
// applies a requested move before opening the Store or starting any services.
internal sealed class WorkDirectory(string home)
{
    private sealed record Location(string Current, string? Pending = null, string? Identity = null);
    private const string Marker = ".floe-data";
    private string Pointer => Path.Combine(home, "location.json");
    internal string Default => Path.Combine(home, "Data");
    private static readonly string[] OwnedFolders =
        ["Tasks", "Delegation", "Creative", "DeviceLink", "Extensions", "Timekeeping", "Cache"];
    private static readonly string[] DatabaseFiles = ["desktop.sqlite", "desktop.sqlite-wal", "desktop.sqlite-shm"];
    internal string? Pending => Read().Pending;
    internal bool MoveFailed { get; private set; }
    internal bool CleanupPending { get; private set; }

    private Location Read()
    {
        try { return JsonSerializer.Deserialize<Location>(File.ReadAllBytes(Pointer)) ?? throw new InvalidDataException(); }
        catch (FileNotFoundException) { return new(Default); }
        catch (DirectoryNotFoundException) { return new(Default); }
    }

    private void Save(Location next)
    {
        Directory.CreateDirectory(home);
        var draft = Pointer + "." + Guid.NewGuid().ToString("N");
        try
        {
            using (var f = new FileStream(draft, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(f, next);
                f.Flush(true);
            }
            File.Move(draft, Pointer, true);
        }
        finally { if (File.Exists(draft)) File.Delete(draft); }
    }

    private static bool Contains(string root, string child) =>
        WorkspaceFolder.Paths.Equals(root, child) || child.StartsWith(
            Path.TrimEndingDirectorySeparator(root) + Path.DirectorySeparatorChar,
            OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);
    private static bool Overlaps(string a, string b) => Contains(a,b) || Contains(b,a);

    private static void CheckTarget(string current, string target, IEnumerable<string> projects)
    {
        var parent = Directory.GetParent(target) ?? throw new IOException();
        if (parent.Parent != null) StorageUsage.ValidateDirectory(parent.FullName);
        else if (!parent.Exists) throw new IOException();
        if (OperatingSystem.IsWindows() && new DriveInfo(parent.Root.FullName).DriveType != DriveType.Fixed)
            throw new IOException();
        if (Overlaps(current,target) || Path.Exists(target) ||
            Overlaps(Updates.UpdateOptions.Default.InstallRoot,target) ||
            projects.Any(p => Overlaps(p,target) || Contains(current,p))) throw new IOException();
    }

    internal void Request(string? destination, IEnumerable<string> projects)
    {
        var location = Read();
        if (destination != null) CheckTarget(location.Current, destination, projects);
        Save(location with { Pending = destination });
    }

    internal string Open(bool allowMove)
    {
        var location = Read();
        var source = location.Current;
        if (location.Identity != null)
        {
            StorageUsage.ValidateDirectory(source);
            if (File.ReadAllText(Path.Combine(source,Marker)) != location.Identity ||
                !File.Exists(Path.Combine(source,"desktop.sqlite"))) throw new IOException();
        }
        else if (!WorkspaceFolder.Paths.Equals(source,Default)) throw new IOException();
        if (!allowMove || location.Pending is not { } target) return source;
        try
        {
            StorageUsage.ValidateDirectory(source);
            CheckTarget(source,target,CheckDatabase(source));
            Move(source,target);
            return target;
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            MoveFailed = true;
            Save(location with { Pending = null });
            return source;
        }
    }

    private static List<string> CheckDatabase(string root)
    {
        using var db = new SqliteConnection(new SqliteConnectionStringBuilder {
            DataSource = Path.Combine(root,"desktop.sqlite"), Mode = SqliteOpenMode.ReadOnly, Pooling = false
        }.ToString());
        db.Open();
        using var cmd = db.CreateCommand();
        cmd.CommandText = "PRAGMA integrity_check";
        if (cmd.ExecuteScalar() as string != "ok") throw new InvalidDataException();
        cmd.CommandText = "SELECT 1 FROM sqlite_master WHERE type='table' AND name='local_workspace_roots'";
        bool hasRoots = cmd.ExecuteScalar() != null;
        cmd.CommandText = "SELECT root FROM threads UNION SELECT root FROM device_grants" +
            (hasRoots ? " UNION SELECT location FROM local_workspace_roots" : "");
        using var rows = cmd.ExecuteReader();
        List<string> roots = [];
        while (rows.Read())
            if (!rows.IsDBNull(0) && WorkspaceFolder.LocalName(rows.GetString(0),out var path)) roots.Add(path);
        return roots;
    }

    private static void PrivateDirectory(string path)
    {
#if WINDOWS
        using var user = WindowsIdentity.GetCurrent();
        var owner = user.User ?? throw new IOException();
        var acl = new DirectorySecurity();
        acl.SetOwner(owner);
        acl.SetAccessRuleProtection(true,false);
        acl.AddAccessRule(new FileSystemAccessRule(owner,FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,PropagationFlags.None,AccessControlType.Allow));
        new DirectoryInfo(path).Create(acl);
#else
        Directory.CreateDirectory(path);
#endif
    }

    private void Move(string source, string target)
    {
        var id = Guid.NewGuid().ToString("N");
        var stage = target + ".moving-" + id;
        var files = new Dictionary<string, byte[]>();
        var folders = new List<string>();
        static byte[] Digest(string path)
        {
            using var stream = File.OpenRead(path);
            return SHA256.HashData(stream);
        }
        void Copy(string path)
        {
            var attrs = File.GetAttributes(path);
            if ((attrs & (FileAttributes.ReparsePoint | FileAttributes.Offline | FileAttributes.Device)) != 0)
                throw new IOException();
            var relative = Path.GetRelativePath(source,path);
            var output = Path.Combine(stage,relative);
            if (attrs.HasFlag(FileAttributes.Directory))
            {
                if (relative == "Timekeeping") PrivateDirectory(output);
                else Directory.CreateDirectory(output);
                foreach (var entry in Directory.EnumerateFileSystemEntries(path)) Copy(entry);
                folders.Add(path);
                return;
            }
            File.Copy(path,output);
            var hash = Digest(path);
            if (!hash.SequenceEqual(Digest(output))) throw new IOException();
            files.Add(path,hash);
        }
        PrivateDirectory(stage);
        try
        {
            // The source database is closed. Include a WAL left by an unclean exit.
            foreach (var name in DatabaseFiles.Concat(OwnedFolders))
            {
                var path = Path.Combine(source,name);
                if (Path.Exists(path)) Copy(path);
            }
            CheckDatabase(stage);
            File.WriteAllText(Path.Combine(stage,Marker),id);
            Directory.Move(stage,target);
            try { Save(new(target,null,id)); }
            catch { Directory.Move(target,stage); throw; }
        }
        finally { if (Directory.Exists(stage)) Directory.Delete(stage,true); }

        // Only delete exact source bytes that were copied. A failure after
        // commit can leave an extra copy, but cannot switch the app back.
        try
        {
            foreach (var pair in files)
            {
                if (!pair.Value.SequenceEqual(Digest(pair.Key))) { CleanupPending = true; continue; }
                File.Delete(pair.Key);
            }
            foreach (var folder in folders) Directory.Delete(folder);
            File.Delete(Path.Combine(source,Marker));
            if (!Directory.EnumerateFileSystemEntries(source).Any()) Directory.Delete(source);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { CleanupPending = true; }
    }
}
