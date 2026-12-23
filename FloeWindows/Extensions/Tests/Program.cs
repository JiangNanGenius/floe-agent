// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions tests — console runner, assertions and fixtures.

using System.Text.Json.Nodes;
using Floe.Windows.Extensions;

namespace Floe.Windows.Extensions.Tests;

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

    public static void NotContains(string haystack, string needle, string message)
    {
        if (haystack.Contains(needle, StringComparison.Ordinal))
        {
            throw new Exception($"assertion failed: {message}: '{needle}' unexpectedly found in {Shorten(haystack)}");
        }
    }

    public static T ThrowsAsync<T>(Func<Task> action, string message = "") where T : Exception =>
        Throws<T>(action, message);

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

    private static string Shorten(string text) =>
        text.Length <= 400 ? text : text.Substring(0, 397) + "...";
}

/// <summary>One ExtensionService over fresh temp state with captured approvals.</summary>
public sealed class ExtensionFixture : IAsyncDisposable
{
    private readonly List<(string Title, string Text)> _approvals = new();
    private readonly Queue<bool> _approveResponses = new();
    private readonly Queue<object> _approveOutcomes = new();
    private readonly string _root;

    private ExtensionFixture()
    {
        _root = Path.Combine(Path.GetTempPath(), "floe-extensions-tests", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_root);
        DataDirectory = Path.Combine(_root, "state");
        SkillsDirectory = Path.Combine(_root, "skills");
        Directory.CreateDirectory(SkillsDirectory);
        Service = new ExtensionService(DataDirectory, Approve);
    }

    public string DataDirectory { get; }
    public string SkillsDirectory { get; }
    public ExtensionService Service { get; }
    public IReadOnlyList<(string Title, string Text)> Approvals => _approvals;

    /// <summary>The captured approval callback, reusable with custom service construction.</summary>
    public Func<string, string, Task<bool>> ApproveCallback => Approve;

    public static ExtensionFixture Create() => new();

    public void ApproveNext(bool response) => _approveResponses.Enqueue(response);

    /// <summary>Make the next approval throw instead of returning a verdict.</summary>
    public void ApproveNextThrows(Exception ex) => _approveOutcomes.Enqueue(ex);

    private Task<bool> Approve(string title, string text)
    {
        _approvals.Add((title, text));
        if (_approveOutcomes.Count > 0)
        {
            var outcome = _approveOutcomes.Dequeue();
            if (outcome is Exception ex)
            {
                return Task.FromException<bool>(ex);
            }
        }
        return Task.FromResult(_approveResponses.Count > 0 ? _approveResponses.Dequeue() : true);
    }

    public string WriteSkill(string name, string description = "A test skill.", string body = "## Workflow\n- Do the thing.\n")
    {
        var directory = Path.Combine(SkillsDirectory, name);
        Directory.CreateDirectory(directory);
        var path = Path.Combine(directory, "SKILL.md");
        File.WriteAllText(path, $"---\nname: {name}\ndescription: {description}\n---\n\n{body}");
        return path;
    }

    public string SkillConfigJson(params string[] skillPaths) =>
        System.Text.Json.JsonSerializer.Serialize(new { skills = skillPaths, mcp = Array.Empty<object>() });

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

    public async ValueTask DisposeAsync()
    {
        await Service.DisposeAsync();
        try
        {
            Directory.Delete(_root, recursive: true);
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
        Register(ConfigTests.Register);
        Register(SkillTests.Register);
        Register(ModeAndApprovalTests.Register);
        Register(McpWireTests.Register);

        var passed = 0;
        var failed = 0;
        foreach (var (name, body) in Checks)
        {
            try
            {
                await body();
                passed++;
                Console.WriteLine($"PASS {name}");
            }
            catch (Exception ex)
            {
                failed++;
                Console.WriteLine($"FAIL {name}: {ex.GetType().Name}: {ex.Message}");
            }
        }
        Console.WriteLine("----");
        Console.WriteLine($"passed={passed} failed={failed} total={Checks.Count}");
        return failed == 0 ? 0 : 1;

        static void Register(Action<List<(string Name, Func<Task> Body)>> registrar)
        {
            registrar(Checks);
        }
    }
}
