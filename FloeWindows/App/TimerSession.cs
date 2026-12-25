// SPDX-License-Identifier: MPL-2.0
using System.Text;
using System.Text.Json;
#if WINDOWS
using System.Security.AccessControl;
using System.Security.Principal;
#endif

namespace Floe.Windows;

// One private child per open toolbox. Swift owns the archive and all clock math.
internal sealed class TimerSession(string directory) : IAsyncDisposable
{
    internal sealed record Timer(Guid Id, string Label, string Phase);
    internal sealed record Stopwatch(JsonElement? Started);
    internal sealed record Snapshot(ulong Revision, bool ClockReview, Stopwatch Stopwatch, Timer[] Timers);
    internal sealed record Frame(Snapshot Archive, string ElapsedText, string[] RemainingText, string[] LapText, string? Csv);
    internal sealed class Failure(string reason) : Exception { internal string Reason => reason; }
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly SemaphoreSlim gate = new(1);
    private readonly ToolboxPipe pipe = new(directory);
    private bool disposed;

    private static void Validate(string path)
    {
        var data = new DirectoryInfo(path);
        if (!data.Exists || !Path.IsPathFullyQualified(path) || path.StartsWith(@"\\") || path.StartsWith("//"))
            throw new IOException();
        for (var item = data; item != null; item = item.Parent)
            if ((item.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException();
#if WINDOWS
        if (!string.Equals(data.FullName, Path.GetFullPath(Program.DataPath), StringComparison.OrdinalIgnoreCase) ||
            new DriveInfo(data.Root.FullName).DriveType != DriveType.Fixed) throw new IOException();
        var clock = new DirectoryInfo(Path.Combine(path,"Timekeeping"));
        using var identity = WindowsIdentity.GetCurrent();
        var owner = identity.User ?? throw new IOException();
        if (!clock.Exists)
        {
            var access = new DirectorySecurity();
            access.SetOwner(owner);
            access.SetAccessRuleProtection(true,false);
            access.AddAccessRule(new FileSystemAccessRule(owner,FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None,AccessControlType.Allow));
            clock.Create(access);
            clock.Refresh();
        }
        if ((clock.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException();
        var security = clock.GetAccessControl();
        if (!security.AreAccessRulesProtected || !owner.Equals(security.GetOwner(typeof(SecurityIdentifier))) ||
            security.GetAccessRules(true,true,typeof(SecurityIdentifier)).OfType<FileSystemAccessRule>()
                .Any(rule => rule.AccessControlType == AccessControlType.Allow && !owner.Equals(rule.IdentityReference)))
            throw new IOException();
#endif
    }

    internal async Task<Frame> Request(string op, ulong? revision=null, Guid? id=null,
        string? label=null, int? duration=null)
    {
        if (!gate.Wait(0)) throw new Failure("busy");
        try
        {
            if (disposed) throw new Failure("stale");
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            if (!pipe.Connected)
            {
                if (op!="read") throw new Failure("stale");
                Validate(directory);
            }
            var data = JsonSerializer.Serialize(new { op, revision, id, label, duration });
            if (Encoding.UTF8.GetByteCount(data)>4096) throw new Failure("invalid");
            using var doc = await pipe.Exchange(data,op=="read",timeout.Token);
            if (doc.RootElement.TryGetProperty("error",out var error))
                throw new Failure(error.GetString() ?? "storage");
            var frame = doc.RootElement.Deserialize<Frame>(Json) ?? throw new IOException();
            if (frame.Archive.Timers.Length != frame.RemainingText.Length ||
                frame.Archive.Timers.Length > 12 || frame.LapText.Length > 200 ||
                string.IsNullOrEmpty(frame.ElapsedText) || (op=="csv") != (frame.Csv != null))
                throw new IOException();
            return frame;
        }
        catch (Failure e) when (op!="read" && e.Reason is ("limit" or "invalid")) { throw; }
        catch
        {
            await pipe.Stop();
            throw;
        }
        finally { gate.Release(); }
    }

    public async ValueTask DisposeAsync()
    {
        disposed=true;
        await gate.WaitAsync();
        try { await pipe.Stop(); }
        finally { gate.Release(); }
    }
}
