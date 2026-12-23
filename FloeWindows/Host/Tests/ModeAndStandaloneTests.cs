// SPDX-License-Identifier: MPL-2.0
// Mode policy and standalone (no-workspace) host behavior.

using System.Text.Json.Nodes;
using Floe.Windows.Host;

namespace Floe.Windows.Host.Tests;

public static class ModeAndStandaloneTests
{
    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("describe.chat.offers.web.plus.reads", async () =>
        {
            using var fx = HostFixture.Workspace();
            var names = Names(fx.Host.Describe("chat"));
            Require.Equal(3, names.Count.ToString(), "chat tool count");
            Require.True(names.Contains("web.search") && names.Contains("web.fetch")
                && names.Contains("workspace.readFile"), "chat set is web+readFile");
        }));

        checks.Add(Test.Check("describe.plan.adds.listing.and.search", async () =>
        {
            using var fx = HostFixture.Workspace();
            var names = Names(fx.Host.Describe("plan"));
            Require.Equal(5, names.Count.ToString(), "plan tool count");
            Require.True(names.Contains("workspace.listDirectory") && names.Contains("workspace.searchFiles"),
                "plan adds investigation tools");
        }));

        checks.Add(Test.Check("describe.agent.offers.full.catalog", async () =>
        {
            using var fx = HostFixture.Workspace();
            var names = Names(fx.Host.Describe("agent"));
            Require.True(names.Count >= 15, $"agent catalog size {names.Count}");
            foreach (var expected in new[]
            {
                "workspace.listDirectory", "workspace.readFile", "workspace.searchFiles",
                "workspace.createFile", "workspace.writeFile", "workspace.applyPatch", "workspace.undo",
                "exec.shell", "jobs.submit", "jobs.status", "jobs.result", "jobs.cancel",
                "web.search", "web.fetch", "network.download",
            })
            {
                Require.True(names.Contains(expected), $"agent offers {expected}");
            }
        }));

        checks.Add(Test.Check("describe.rejects.uppercase.and.garbage.modes", async () =>
        {
            using var fx = HostFixture.Workspace();
            Require.Throws<HostToolException>(() => fx.Host.Describe("Agent"), "uppercase mode rejected");
            Require.Throws<HostToolException>(() => fx.Host.Describe("task"), "unknown mode rejected");
        }));

        checks.Add(Test.Check("describe.entries.have.schema.shape", async () =>
        {
            using var fx = HostFixture.Workspace();
            var array = fx.Host.Describe("agent");
            foreach (var node in array)
            {
                var entry = (JsonObject)node!;
                Require.True(entry.ContainsKey("name") && entry.ContainsKey("description")
                    && entry.ContainsKey("parameters"), "descriptor keys");
                var parameters = (JsonObject)entry["parameters"]!;
                Require.True(parameters.TryGetPropertyValue("type", out var t)
                    && t!.GetValue<string>() == "object", "parameters object schema");
            }
        }));

        checks.Add(Test.Check("standalone.host.offers.only.web.search.and.fetch", async () =>
        {
            using var fx = HostFixture.Standalone();
            foreach (var mode in new[] { "chat", "plan", "agent" })
            {
                var names = Names(fx.Host.Describe(mode));
                Require.Equal(2, names.Count.ToString(), $"standalone {mode} tool count");
                Require.True(names.Contains("web.search") && names.Contains("web.fetch"),
                    $"standalone {mode} is web-only");
            }
        }));

        checks.Add(Test.Check("standalone.fails.closed.for.local.tools", async () =>
        {
            using var fx = HostFixture.Standalone();
            var none = CancellationToken.None;
            var execError = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("exec.shell", fx.Args(("command", "echo hi")), "agent", none));
            Require.Contains(execError.Message, "standalone", "exec failure names standalone");
            var writeError = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", "a.txt"), ("content", "x")), "agent", none));
            Require.Contains(writeError.Message, "standalone", "write failure names standalone");
            var downloadError = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("network.download",
                    fx.Args(("url", "https://example.com/f"), ("destination", "f.bin")), "agent", none));
            Require.Contains(downloadError.Message, "standalone", "download failure names standalone");
        }));

        checks.Add(Test.Check("plan.mode.blocks.mutation", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", "a.txt"), ("content", "x")), "plan", CancellationToken.None));
            Require.Contains(ex.Message, "plan", "mutation refused in plan mode");
        }));

        checks.Add(Test.Check("chat.mode.allows.reads.after.write", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "note.txt"), ("content", "hello chat")), "agent", CancellationToken.None);
            var page = await fx.Host.ExecuteAsync("workspace.readFile",
                fx.Args(("path", "note.txt")), "chat", CancellationToken.None);
            Require.Contains(page, "hello chat", "chat-mode readFile");
        }));
    }

    private static HashSet<string> Names(JsonArray array) =>
        array.Select(node => ((JsonObject)node!)["name"]!.GetValue<string>()).ToHashSet(StringComparer.Ordinal);
}
