using Floe.Windows.Updates;

// Offline test host standing in for the real FloeAgent.exe.
//
// Commands:
//   version            print "version build" from the install manifest
//   check              print "UPDATE:<version>" or "CURRENT"
//   install            stage + spawn the apply process, then exit
//   run [--no-health]  normal startup: recovery, optional health signal
//
// UpdateApplyMode must be the first thing Main does, exactly like the real
// application entry point.

if (UpdateApplyMode.TryHandleApply(args, out var applyExitCode, TestOptions.FromEnvironment()))
{
    return applyExitCode;
}

StartupHealth.RegisterPendingFromCommandLine(args);

var options = TestOptions.FromEnvironment();
var updater = new Updater(options);
// A bare launch is a normal startup, matching the real application entry point.
var command = args.Length == 0 || args[0].StartsWith("--") ? "run" : args[0];

try
{
    switch (command)
    {
        case "version":
            {
                var installed = new InstallLayout(options.InstallRoot, options.Portable).ResolveInstalled();
                if (options.Portable)
                {
                    foreach (var root in new[] { options.InstallRoot, AppContext.BaseDirectory,
                                                  options.InstallRoot + Path.DirectorySeparatorChar })
                    {
                        var chosen = InstallLayout.PortableLaunchTarget(root) ?? Path.Combine(root, "FloeAgent.exe");
                        if (!string.Equals(chosen, installed.EntryPointPath, StringComparison.OrdinalIgnoreCase))
                            throw new InvalidDataException("Portable redirect did not resolve the active version");
                    }
                }
                Console.WriteLine($"{installed.Version} {installed.Build}");
                return 0;
            }

        case "check":
            {
                var version = await updater.CheckAsync(CancellationToken.None);
                Console.WriteLine(version is null ? "CURRENT" : $"UPDATE:{version}");
                return 0;
            }

        case "install":
            {
                await updater.InstallAsync(CancellationToken.None);
                Console.WriteLine("INSTALL_STAGED");
                return 0;
            }

        case "run":
            {
                if (args.Length != 0 && args[0] == "run")
                    await updater.RunStartupRecoveryAsync(CancellationToken.None);
                RecordUserDataTouch(options.InstallRoot);
                var noHealth = args.Contains("--no-health")
                    || File.Exists(Path.Combine(AppContext.BaseDirectory, "behavior.nohealth"));
                if (!noHealth)
                {
                    StartupHealth.NotifyReady();
                }

                Console.WriteLine("READY");
                return 0;
            }

        default:
            Console.Error.WriteLine("usage: FloeAgent [version|check|install|run [--no-health]]");
            return 64;
    }
}
catch (UpdateException ex)
{
    Console.Error.WriteLine($"UPDATE_ERROR: {ex.GetType().Name}: {ex.Message}");
    return 1;
}

static void RecordUserDataTouch(string installRoot)
{
    // The real app keeps user data outside the install root; the harness
    // mirrors that contract so preservation is testable.
    var userData = Path.Combine(
        Directory.GetParent(Path.GetFullPath(installRoot))!.FullName,
        "FloeAgent", "Data");
    Directory.CreateDirectory(userData);
    File.AppendAllText(
        Path.Combine(userData, "starts.log"),
        $"{DateTimeOffset.UtcNow:O} {Environment.ProcessId}{Environment.NewLine}");
}

internal static class TestOptions
{
    // Explicit harness configuration: the test driver sets these for the
    // child processes. The shipped library never reads them.
    public static UpdateOptions FromEnvironment()
    {
        var installRoot = Environment.GetEnvironmentVariable("FLOE_TEST_INSTALL_ROOT")
            ?? throw new InvalidOperationException("FLOE_TEST_INSTALL_ROOT is not set");
        // Python's Windows temp root can use an 8.3 alias (RUNNER~1),
        // while the .NET host expands it to the long profile name.
        var actual = Path.TrimEndingDirectorySeparator(Path.GetFullPath(UpdateOptions.Default.InstallRoot));
        var expected = Path.TrimEndingDirectorySeparator(Path.GetFullPath(installRoot));
        if (!string.Equals(actual, expected, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException($"Expected {expected}, resolved {actual} from {AppContext.BaseDirectory}.");
        var feedUrl = Environment.GetEnvironmentVariable("FLOE_TEST_FEED_URL")
            ?? throw new InvalidOperationException("FLOE_TEST_FEED_URL is not set");
        var timeoutMs = Environment.GetEnvironmentVariable("FLOE_TEST_HEALTH_TIMEOUT_MS");
        var healthTimeout = TimeSpan.FromMilliseconds(
            timeoutMs is not null && int.TryParse(timeoutMs, out var ms) && ms > 0 ? ms : 1500);

        return new UpdateOptions
        {
            InstallRoot = actual,
            Portable = UpdateOptions.Default.Portable,
            FeedUrl = feedUrl,
            HealthTimeout = healthTimeout,
            AllowInsecureTransportForTesting = true,
        };
    }
}
