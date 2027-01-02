// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;
using System.Runtime.Versioning;
using System.Security.Principal;

namespace Floe.Windows;

internal static class WindowsAccess
{
    // Check the effective token. Membership in Administrators alone does not
    // mean this instance is running with the administrator role enabled.
    internal static bool? IsAdministrator()
    {
        if (!OperatingSystem.IsWindows()) return null;
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            return new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        }
        catch (SystemException e) when (e is not OutOfMemoryException)
        {
            return null;
        }
    }

    internal const string RevealEvent = @"Local\FloeAgent.Reveal.main";
    private const string Handshake = @"Local\FloeAgent.Start.";
    private const string Child = "--floe-elevated";
    internal static bool ShouldRequest(string[] args, bool? administrator) =>
        administrator==false && args is [] or ["--tray"];

    internal static ProcessStartInfo LaunchInfo(string path, string sid, Guid ticket, bool tray)
    {
        // Never forward caller-supplied paths, arguments or commands to runas.
        var start = new ProcessStartInfo(path) {
            WorkingDirectory=Path.GetDirectoryName(path)!, UseShellExecute=true, Verb="runas"
        };
        start.ArgumentList.Add(Child);
        start.ArgumentList.Add(sid);
        start.ArgumentList.Add(ticket.ToString("N"));
        if (tray) start.ArgumentList.Add("--tray");
        return start;
    }

    [SupportedOSPlatform("windows")]
    internal static int? Prepare(string[] args)
    {
        bool child = args.FirstOrDefault()==Child;
        bool tray = args.Contains("--tray");
        bool? admin = IsAdministrator();
        if (!child && !ShouldRequest(args,admin)) return null;
        bool existing = false;
        try
        {
            using var identity = WindowsIdentity.GetCurrent();
            string? sid = identity.User?.Value;
            if (child)
            {
                // A different Windows account has different data and credentials.
                // Decline that handoff before opening any profile or work folder.
                if (admin!=true || sid==null || args.Length is not (3 or 4) ||
                    args.Length==4 && args[3]!="--tray" || args[1]!=sid ||
                    !Guid.TryParseExact(args[2],"N",out var id)) return 1;
                using var ready = EventWaitHandle.OpenExisting(Handshake+id.ToString("N"));
                ready.Set();
                return null;
            }
            try
            {
                if (EventWaitHandle.TryOpenExisting(RevealEvent,out var signal))
                {
                    using (signal) { if (!tray) signal.Set(); }
                    return 0;
                }
            }
            catch (UnauthorizedAccessException)
            {
                // An existing higher-integrity instance may require UAC to reveal it.
                existing = true;
                if (tray) return 0;
            }

            if (sid==null || Environment.ProcessPath is not string path ||
                !Path.GetFileName(path).Equals("FloeAgent.exe",StringComparison.OrdinalIgnoreCase)) return null;
            var ticket = Guid.NewGuid();
            using var ack = new EventWaitHandle(false,EventResetMode.AutoReset,Handshake+ticket.ToString("N"));
            using var elevated = Process.Start(LaunchInfo(path,sid,ticket,tray));
            if (elevated!=null)
            {
                for (int i=0; i<150; i++)
                {
                    if (ack.WaitOne(100)) return 0;
                    if (elevated.HasExited) break;
                }
            }
        }
        catch (Exception ex) when (ex is SystemException and not OutOfMemoryException)
        {
            if (child) return 1;
        }
        // Cancellation or policy denial never causes a second UAC prompt.
        return existing ? 0 : null;
    }
}
