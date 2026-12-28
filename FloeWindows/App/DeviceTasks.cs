// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using Floe.Windows.Link;
using Floe.Windows.Link.Wire;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.Json;

namespace Floe.Windows;

internal sealed partial class Runtime
{
    internal bool Installing { get; set; }
    internal Task? OwnedRun { get; private set; }

    private Task<JsonObject> DispatchTask(LinkService service, string peer, JsonObject request)
    {
        async Task<JsonObject> OnUI()
        {
            bool Allowed() => Link == service && Settings.Executor && service.Peers.Any(p => p.Id == peer);
            return await DeviceTask(peer, request, Allowed);
        }
        return Dispatcher.UIThread.CheckAccess() ? OnUI() : Dispatcher.UIThread.InvokeAsync(OnUI);
    }

    static JsonNode? Ordered(JsonNode? value) => value switch
    {
        JsonObject o => new JsonObject(o.OrderBy(k => k.Key, StringComparer.Ordinal)
            .Select(k => KeyValuePair.Create(k.Key, Ordered(k.Value)))),
        JsonArray a => new JsonArray(a.Select(Ordered).ToArray()),
        _ => value?.DeepClone()
    };
    static string Digest(byte[] b) => Convert.ToHexStringLower(SHA256.HashData(b));
    internal static string Fingerprint(JsonObject request) => Digest(JsonSerializer.SerializeToUtf8Bytes(Ordered(request)));
    static JsonObject Reply2(string op) => new() { ["version"] = 2, ["operation"] = op };

    // Runs on the same dispatcher as the desktop UI and its SQLite writer.
    internal async Task<JsonObject> DeviceTask(string peer, JsonObject request, Func<bool> allowed)
    {
        if (!allowed()) throw new DeviceFailure("notShared");
        string op = (string)request["operation"]!;
        var reply = Reply2(op);
        var grants = Db.Grants(peer);
        if (op == "directory")
        {
            if (grants.Count == 0 && Link?.Peers.Any(p => p.Id == peer && p.Trusted) != true) throw new DeviceFailure("notShared");
            var projects = new JsonArray();
            foreach (var g in grants.Where(g => g.Current()))
            {
                var project = new JsonObject
                {
                    ["projectID"] = g.Project, ["grantID"] = g.Id, ["name"] = g.Name, ["files"] = g.Files
                };
                if (g.Files) project["followVersion"] = 1;
                projects.Add(project);
            }
            reply["projects"] = projects;
            if (!allowed()) throw new DeviceFailure("notShared");
            return reply;
        }
        ProjectGrant Grant() => allowed() ? Db.Grants(peer).SingleOrDefault(g => g.Project == (string?)request["projectID"] &&
            g.Id == (string?)request["grantID"] && g.Current()) ?? throw new DeviceFailure("notShared") : throw new DeviceFailure("notShared");
        var grant = Grant();
        Conversation Visible(JsonObject target)
        {
            var id = (string?)target["conversationID"];
            return Db.Threads().SingleOrDefault(t => Same(t.Id, id) && Db.Owns(t, grant) && string.Equals(Path.TrimEndingDirectorySeparator(t.Root),
                grant.Root, OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal))
                ?? throw new DeviceFailure("notShared");
        }
        if (op is "followStart" or "followControl" or "followStatus")
        {
            HandleFollowUp(grant, request, reply, Grant);
            if (op == "followStatus") return reply; // Rechecked before resolving the delivery snapshot.
        }
        else if (op is "create" or "control" or "receipt")
        {
            var oid = (string)request["operationID"]!;
            string? fingerprint = op == "receipt" ? null : Fingerprint(request);
            var receipt = Db.Receipt(grant, oid, fingerprint);
            if (receipt == null && op != "receipt")
            {
                if (Installing || op == "create" && Active != null) throw new DeviceFailure("busy");
                var command = request["command"] as JsonObject;
                JsonObject? target = command?["operation"]?.GetValue<string>() == "answerQuestion" ? command["target"]!.AsObject() : command;
                Conversation? t = target == null ? null : Visible(target);
                if (t != null && !Same(t.Run, (string?)target!["runID"])) throw new DeviceFailure("notShared");
                Db.Reserve(grant, oid, fingerprint!, t);
                receipt = new JsonObject { ["operationID"] = oid, ["state"] = "rejected" };
                if (op == "create")
                {
                    if (Settings.Current() != null)
                    {
                        var text = (string)request["text"]!;
                        var run = Store.Uuid();
                        var thread = new Conversation(Store.Uuid(), Clip(text.Trim().Split('\n')[0], 56), grant.Root, "agent", Store.Now);
                        OwnedRun = Run(thread, new Message("user", text), run, grant, oid);
                        if (OwnedRun.IsFaulted) _ = OwnedRun.Exception;
                        Grant();
                        var saved = Db.Receipt(grant, oid, fingerprint);
                        if ((string?)saved?["state"] == "accepted")
                        {
                            reply["receipt"] = saved;
                            return reply;
                        }
                    }
                }
                else
                {
                    var response = await HandleRemote(peer, command!, grant);
                    RemoteControlCodec.EncodeValidatedResponse(response, command!);
                    receipt["state"] = "accepted";
                    receipt["conversationID"] = t!.Id.ToUpperInvariant();
                    receipt["runID"] = t.Run!.ToUpperInvariant();
                    receipt["response"] = response;
                }
                Grant();
                Db.Finish(grant, oid, receipt);
            }
            if (receipt?["planID"] is JsonValue plan) Db.SharedFollowUp(grant, plan.GetValue<string>());
            reply["receipt"] = receipt ?? new JsonObject { ["operationID"] = oid, ["state"] = "unknown" };
        }
        else
        {
            var t = Visible(request);
            if (op == "progress")
            {
                var detail = JsonSerializer.SerializeToNode(Detail(t, grant))!.AsObject();
                var cursor = Digest(DeviceProtocol.Encode(detail));
                reply["nextCursor"] = cursor;
                bool changed = cursor != (string?)request["after"];
                reply["changed"] = changed;
                if (changed)
                {
                    revision = Math.Max(revision + 1, Store.Now);
                    detail["version"] = revision;
                    detail["fetchedAt"] = Date(Store.Now);
                    reply["detail"] = detail;
                }
            }
            else if (op == "result")
            {
                if (!Same(t.Run, (string?)request["runID"]) || t.Outcome != "completed") throw new DeviceFailure("notShared");
                long offset = (long)request["offset"]!;
                if (request["path"] is { } p)
                {
                    if (!grant.Files) throw new DeviceFailure("notShared");
                    await Task.Run(() => ReadFileResult(grant.Root, (string)p!, offset, reply));
                    Grant();
                    if (Visible(request).Run != t.Run) throw new DeviceFailure("notShared");
                }
                else
                {
                    using var output = new MemoryStream(Encoding.UTF8.GetBytes(Db.RunAnswer(t) ?? ""));
                    Slice(output, offset, reply);
                }
            }
            else throw new DeviceFailure("unsupportedVersion");
        }
        Grant();
        return reply;
    }

    static void Slice(Stream stream, long offset, JsonObject reply)
    {
        var size = stream.Length;
        if (offset < 0 || offset > size) throw new DeviceFailure("invalidResponse");
        if (size > 512L * 1024 * 1024) throw new DeviceFailure("tooLarge");
        var bytes = new byte[(int)Math.Min(393216, size - offset)];
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        byte[] block = new byte[65536];
        for (long pos = 0; pos < size;)
        {
            int n = (int)Math.Min(block.Length, size - pos);
            stream.ReadExactly(block, 0, n);
            hash.AppendData(block, 0, n);
            long first = Math.Max(pos, offset), last = Math.Min(pos + n, offset + bytes.Length);
            if (last > first) Buffer.BlockCopy(block, (int)(first - pos), bytes, (int)(first - offset), (int)(last - first));
            pos += n;
        }
        if (stream.Length != size) throw new DeviceFailure("conflict");
        reply["offset"] = offset; reply["size"] = size;
        reply["digest"] = Convert.ToHexStringLower(hash.GetHashAndReset());
        reply["bytes"] = Convert.ToBase64String(bytes);
        reply["hasMore"] = offset + bytes.Length < size;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Explicit, Size = 52)]
    struct HandleInfo
    {
        [System.Runtime.InteropServices.FieldOffset(28)] public uint Volume;
        [System.Runtime.InteropServices.FieldOffset(40)] public uint Links;
        [System.Runtime.InteropServices.FieldOffset(44)] public uint IndexHigh;
        [System.Runtime.InteropServices.FieldOffset(48)] public uint IndexLow;
    }
    [System.Runtime.InteropServices.DllImport("kernel32.dll", ExactSpelling = true)]
    static extern bool GetFileInformationByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle handle, out HandleInfo info);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern uint GetFinalPathNameByHandle(Microsoft.Win32.SafeHandles.SafeFileHandle handle, StringBuilder path, uint capacity, uint flags);

    static bool SameFile(FileStream stream, string path)
    {
        if (!OperatingSystem.IsWindows()) return true;
        var resolved = new StringBuilder(32768);
        uint n = GetFinalPathNameByHandle(stream.SafeFileHandle, resolved, (uint)resolved.Capacity, 0);
        return n > 0 && n < resolved.Capacity && string.Equals(resolved.ToString(), @"\\?\" + path, StringComparison.OrdinalIgnoreCase)
            && GetFileInformationByHandle(stream.SafeFileHandle, out var info) && info.Links == 1;
    }

    internal static (uint Volume, ulong Index) WorkspaceFileId(FileStream file)
    {
        if (!OperatingSystem.IsWindows() || !GetFileInformationByHandle(file.SafeFileHandle, out var info) ||
            info.Links != 1 || (info.IndexHigh | info.IndexLow) == 0) throw new IOException();
        return (info.Volume, ((ulong)info.IndexHigh << 32) | info.IndexLow);
    }

    static void GuardExport(string root, string relative, bool allowDirectory = false, bool create = false)
    {
        if (CheckExportPath(root, relative, allowDirectory, create) is not { } path) return;
        using var file = OpenCheckedExport(path);
    }

    static FileStream OpenExportFile(string root, string relative) =>
        OpenCheckedExport(CheckExportPath(root, relative, false, false) ?? throw new DeviceFailure("notShared"));

    static FileStream OpenCheckedExport(string path)
    {
        var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        try
        {
            if (!file.CanSeek || !SameFile(file, path)) throw new DeviceFailure("notShared");
            return file;
        }
        catch { file.Dispose(); throw; }
    }

    static string? CheckExportPath(string root, string relative, bool allowDirectory, bool create)
    {
        if (allowDirectory && relative == ".") return null;
        var guard = new WorkspaceGuard(root);
        var path = guard.Resolve(relative, create);
        string current = root;
        foreach (var part in relative.Split('/', '\\'))
        {
            var lower = part.ToLowerInvariant();
            if (part.Length == 0 || part.StartsWith('.') || part.Contains('~') ||
                lower is "desktop.ini" or "thumbs.db" or "id_rsa" or "id_ed25519" or "config.sys" or "appdata" ||
                new[] { "password", "credential", "secret", "token", "private_key", "apikey", "api_key" }.Any(lower.Contains) ||
                Path.GetExtension(lower) is ".pem" or ".key" or ".pfx" or ".p12" or ".kdbx" or ".db" or ".sqlite" or ".env" or ".jks")
                throw new DeviceFailure("notShared");
            current = Path.Combine(current, part);
            if (create && current == path && !File.Exists(path) && !Directory.Exists(path) && new FileInfo(path).LinkTarget == null) return null;
            if ((File.GetAttributes(current) & (FileAttributes.ReparsePoint | FileAttributes.Hidden | FileAttributes.System | FileAttributes.Device)) != 0)
                throw new DeviceFailure("notShared");
        }
        if (allowDirectory && Directory.Exists(path)) return null;
        return path;
    }

    static void ReadFileResult(string root, string relative, long offset, JsonObject reply)
    {
        try
        {
            GuardExport(root, relative);
            var guard = new WorkspaceGuard(root);
            var path = guard.Resolve(relative, false);
            using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (!file.CanSeek || !SameFile(file, path)) throw new DeviceFailure("notShared");
            guard.EnsureChainCheckForCommit(path);
            Slice(file, offset, reply);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or HostToolException or ArgumentException)
        { throw new DeviceFailure("notShared"); }
    }
}
