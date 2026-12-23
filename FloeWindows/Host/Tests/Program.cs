// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host tests — console runner and shared fixtures.
// Sibling-independent: depends only on Floe.Windows.Host.

using System.Text.Json.Nodes;
using Floe.Windows.Host;

namespace Floe.Windows.Host.Tests;

public sealed class SkipException : Exception
{
    public SkipException(string message) : base(message)
    {
    }
}

/// <summary>Typed wrapper so async lambdas convert cleanly inside tuples.</summary>
public static class Test
{
    public static (string Name, Func<Task> Body) Check(string name, Func<Task> body) => (name, body);
}

public static class Require
{
    public static void True(bool condition, string message)
    {
        if (!condition)
        {
            throw new Exception($"assertion failed: {message}");
        }
    }

    public static void Equal(string expected, string actual, string message)
    {
        if (!expected.Equals(actual, StringComparison.Ordinal))
        {
            throw new Exception($"assertion failed: {message}: expected '{expected}', actual '{actual}'");
        }
    }

    public static void Contains(string haystack, string needle, string message)
    {
        if (!haystack.Contains(needle, StringComparison.Ordinal))
        {
            throw new Exception($"assertion failed: {message}: '{needle}' not found in {Shorten(haystack)}");
        }
    }

    public static T Throws<T>(Func<Task> action, string message = "") where T : Exception
    {
        try
        {
            action().GetAwaiter().GetResult();
        }
        catch (T ex)
        {
            return ex;
        }
        catch (Exception ex)
        {
            throw new Exception($"assertion failed: {message}: expected {typeof(T).Name}, got {ex.GetType().Name}: {ex.Message}");
        }
        throw new Exception($"assertion failed: {message}: expected {typeof(T).Name}, nothing thrown");
    }

    public static T ThrowsAsync<T>(Func<Task> action, string message = "") where T : Exception =>
        Throws<T>(action, message);

    public static T Throws<T>(Action action, string message = "") where T : Exception
    {
        try
        {
            action();
        }
        catch (T ex)
        {
            return ex;
        }
        catch (Exception ex)
        {
            throw new Exception($"assertion failed: {message}: expected {typeof(T).Name}, got {ex.GetType().Name}: {ex.Message}");
        }
        throw new Exception($"assertion failed: {message}: expected {typeof(T).Name}, nothing thrown");
    }

    public static void Windows(string why)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new SkipException($"Windows-only check skipped on this platform: {why}");
        }
    }

    private static string Shorten(string text) =>
        text.Length <= 400 ? text : text.Substring(0, 397) + "...";
}

/// <summary>One ToolHost over a fresh temporary workspace, with captured output/approvals.</summary>
public sealed class HostFixture : IDisposable
{
    private readonly List<string> _output = new();
    private readonly List<(string Risk, string Detail)> _approvals = new();
    private readonly Queue<bool> _approveResponses = new();

    private HostFixture(string root)
    {
        Root = root.Length == 0 ? string.Empty : Path.Combine(Path.GetTempPath(), "floe-host-tests", Guid.NewGuid().ToString("N"));
        StateDirectory = Path.Combine(Path.GetTempPath(), "floe-host-tests-state", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(StateDirectory);
        if (Root.Length > 0)
        {
            Directory.CreateDirectory(Root);
        }
        Host = new ToolHost(Root, StateDirectory, Approve, line => _output.Add(line));
    }

    public string Root { get; }
    public string StateDirectory { get; }
    public ToolHost Host { get; }
    public IReadOnlyList<string> Output => _output;
    public IReadOnlyList<(string Risk, string Detail)> Approvals => _approvals;

    public static HostFixture Workspace() => new(root: "ws");

    public static HostFixture Standalone() => new(root: string.Empty);

    public void ApproveNext(bool response) => _approveResponses.Enqueue(response);

    private Task<bool> Approve(string risk, string detail)
    {
        _approvals.Add((risk, detail));
        return Task.FromResult(_approveResponses.Count > 0 ? _approveResponses.Dequeue() : true);
    }

    public JsonObject Args(params (string Key, object? Value)[] pairs)
    {
        var obj = new JsonObject();
        foreach (var (key, value) in pairs)
        {
            obj[key] = value switch
            {
                null => null,
                string s => s,
                int i => i,
                long l => l,
                double d => d,
                bool b => b,
                JsonNode node => node,
                _ => throw new ArgumentException($"unsupported arg type {value.GetType()}"),
            };
        }
        return obj;
    }

    public string ReadFileText(string relative)
    {
        var path = Path.Combine(Root, relative.Replace('/', Path.DirectorySeparatorChar));
        return File.ReadAllText(path);
    }

    public byte[] ReadFileBytes(string relative)
    {
        var path = Path.Combine(Root, relative.Replace('/', Path.DirectorySeparatorChar));
        return File.ReadAllBytes(path);
    }

    public void WriteFileBytes(string relative, byte[] bytes)
    {
        var path = Path.Combine(Root, relative.Replace('/', Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllBytes(path, bytes);
    }

    public void Dispose()
    {
        Host.Dispose();
        try
        {
            if (Root.Length > 0)
            {
                Directory.Delete(Root, recursive: true);
            }
            Directory.Delete(StateDirectory, recursive: true);
        }
        catch (IOException)
        {
            // best effort cleanup of temp fixtures
        }
    }
}

public static class Program
{
    private static readonly List<(string Name, Func<Task> Body)> Checks = new();

    public static async Task<int> Main()
    {
        Register(ModeAndStandaloneTests.Register);
        Register(GuardTests.Register);
        Register(WorkspaceToolTests.Register);
        Register(ShellAndJobTests.Register);
        Register(WebNetworkTests.Register);

        var passed = 0;
        var failed = 0;
        var skipped = 0;
        foreach (var (name, body) in Checks)
        {
            try
            {
                await body();
                passed++;
                Console.WriteLine($"PASS {name}");
            }
            catch (SkipException ex)
            {
                skipped++;
                Console.WriteLine($"SKIP {name}: {ex.Message}");
            }
            catch (Exception ex)
            {
                failed++;
                Console.WriteLine($"FAIL {name}: {ex.GetType().Name}: {ex.Message}");
            }
        }
        Console.WriteLine("----");
        Console.WriteLine($"passed={passed} failed={failed} skipped={skipped} total={Checks.Count}");
        return failed == 0 ? 0 : 1;

        static void Register(Action<List<(string Name, Func<Task> Body)>> registrar)
        {
            registrar(Checks);
        }
    }
}
