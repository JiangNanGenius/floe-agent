// SPDX-License-Identifier: MPL-2.0
// Extensions settings validation: every malformed document must fail with an
// actionable ExtensionException that names the offending entry. No network is
// involved in this file.

using Floe.Windows.Extensions;

namespace Floe.Windows.Extensions.Tests;

public static class ConfigTests
{
    private const string Empty = "{\"skills\":[],\"mcp\":[]}";

    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("config.empty.document.configures", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            await fx.Service.ConfigureAsync(Empty, CancellationToken.None);
            Require.True(fx.Service.Describe("agent").Count == 0, "agent catalog empty");
        }));

        checks.Add(Test.Check("config.empty.string.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "validation code");
            Require.Contains(ex.Message, "skills", "error names the expected shape");
        }));

        checks.Add(Test.Check("config.malformed.json.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("{\"skills\":[", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "validation code");
            Require.Contains(ex.Message, "JSON", "error is actionable");
        }));

        checks.Add(Test.Check("config.non.object.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("[1,2]", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "validation code");
        }));

        checks.Add(Test.Check("config.missing.mcp.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("{\"skills\":[]}", CancellationToken.None));
            Require.Contains(ex.Message, "mcp", "error names the missing key");
        }));

        checks.Add(Test.Check("config.extra.top.level.key.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("{\"skills\":[],\"mcp\":[],\"autoexec\":true}", CancellationToken.None));
            Require.Contains(ex.Message, "autoexec", "no autoexec keys are tolerated");
        }));

        checks.Add(Test.Check("config.skills.entry.must.be.path", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("{\"skills\":[42],\"mcp\":[]}", CancellationToken.None));
            Require.Contains(ex.Message, "skills[0]", "error names the entry");
        }));

        checks.Add(Test.Check("config.skills.relative.path.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(
                    System.Text.Json.JsonSerializer.Serialize(new
                    {
                        skills = new[] { Path.Combine("skills", "floe-x", "SKILL.md") },
                        mcp = Array.Empty<object>(),
                    }), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "validation code");
            Require.Contains(ex.Message, "absolute", "error is actionable");
        }));

        checks.Add(Test.Check("config.skills.wrong.filename.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var bad = Path.Combine(fx.SkillsDirectory, "notes.md");
            File.WriteAllText(bad, "# not a skill");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(bad), CancellationToken.None));
            Require.Contains(ex.Message, "SKILL.md", "error names the required filename");
        }));

        checks.Add(Test.Check("config.skills.duplicate.path.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = fx.WriteSkill("floe-dup");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(path, path), CancellationToken.None));
            Require.Contains(ex.Message, "duplicate", "error is actionable");
        }));

        checks.Add(Test.Check("config.mcp.name.rules", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var badChars = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(McpJson(new { name = "bad name", url = "https://mcp.example.com/" }), CancellationToken.None));
            Require.Contains(badChars.Message, "mcp[0].name", "error names the entry");
            var empty = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(McpJson(new { name = "", url = "https://mcp.example.com/" }), CancellationToken.None));
            Require.True(empty.Code == ExtensionErrorCode.ValidationFailed, "empty name rejected");
            var duplicate = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(McpJson(
                    new { name = "Docs", url = "https://a.example.com/mcp" },
                    new { name = "docs", url = "https://b.example.com/mcp" }), CancellationToken.None));
            Require.Contains(duplicate.Message, "duplicate", "case-insensitive duplicate names rejected");
        }));

        checks.Add(Test.Check("config.mcp.url.must.be.https", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var plain = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(McpJson(new { name = "Docs", url = "http://mcp.example.com/mcp" }), CancellationToken.None));
            Require.Contains(plain.Message, "https", "plain http rejected for production configs");
            Require.Contains(plain.Message, "mcp[0].url", "error names the entry");
        }));

        checks.Add(Test.Check("config.mcp.url.embedded.credentials.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(McpJson(new { name = "Docs", url = "https://user:pass@mcp.example.com/mcp" }), CancellationToken.None));
            Require.Contains(ex.Message, "credentials", "no embedded secrets");
        }));

        checks.Add(Test.Check("config.mcp.local.hostnames.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            foreach (var url in new[] { "https://localhost/mcp", "https://printer.local/mcp", "https://vault.internal/mcp" })
            {
                var ex = Require.ThrowsAsync<ExtensionException>(() =>
                    fx.Service.ConfigureAsync(McpJson(new { name = "Docs", url }), CancellationToken.None));
                Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, $"{url} rejected");
            }
        }));

        checks.Add(Test.Check("config.mcp.extra.key.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(
                    "{\"skills\":[],\"mcp\":[{\"name\":\"Docs\",\"url\":\"https://mcp.example.com/mcp\",\"headers\":{}}]}",
                    CancellationToken.None));
            Require.Contains(ex.Message, "headers", "secret-carrying keys are rejected");
        }));

        checks.Add(Test.Check("config.mcp.missing.url.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync("{\"skills\":[],\"mcp\":[{\"name\":\"Docs\"}]}", CancellationToken.None));
            Require.Contains(ex.Message, "mcp[0].url", "error names the entry");
        }));
    }

    private static string McpJson(params object[] servers) =>
        System.Text.Json.JsonSerializer.Serialize(new { skills = Array.Empty<string>(), mcp = servers });
}
