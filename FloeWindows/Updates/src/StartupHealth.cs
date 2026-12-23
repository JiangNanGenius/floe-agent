namespace Floe.Windows.Updates;

/// <summary>
/// Startup health signal integration hook. The apply process launches the new
/// build with --floe-update-health &lt;switchId&gt;; the application records it
/// via <see cref="RegisterPendingFromCommandLine"/> at startup and calls
/// <see cref="NotifyReady"/> once it is fully initialised (main window live,
/// first frame rendered). The apply process treats that signal as proof the
/// new build launched successfully and commits the version switch.
/// </summary>
public static class StartupHealth
{
    internal const string HealthArgument = "--floe-update-health";

    private static volatile string? _pendingSwitchId;

    /// <summary>Event name shared with the apply process for a switch.</summary>
    public static string EventName(string switchId) =>
        $@"Local\Floe.Agent.UpdateHealth.{switchId}";

    /// <summary>
    /// Call once at application startup with the raw command line arguments,
    /// before <see cref="NotifyReady"/> can be called.
    /// </summary>
    public static void RegisterPendingFromCommandLine(string[] args)
    {
        for (var i = 0; i < args.Length - 1; i++)
        {
            if (string.Equals(args[i], HealthArgument, StringComparison.Ordinal))
            {
                _pendingSwitchId = args[i + 1];
                return;
            }
        }
    }

    /// <summary>
    /// Call when the application is ready for interactive use. Signals the
    /// waiting apply process when this launch is the health-checked build.
    /// </summary>
    public static void NotifyReady()
    {
        var switchId = _pendingSwitchId;
        if (string.IsNullOrEmpty(switchId))
        {
            return;
        }

        _pendingSwitchId = null;
        try
        {
            using var handle = new EventWaitHandle(
                initialState: false,
                EventResetMode.ManualReset,
                EventName(switchId));
            handle.Set();
        }
        catch (IOException)
        {
            // Signalling is best effort; the apply process falls back to its
            // timeout and rolls back when the signal never arrives.
        }
        catch (UnauthorizedAccessException)
        {
            // best effort
        }
    }
}
