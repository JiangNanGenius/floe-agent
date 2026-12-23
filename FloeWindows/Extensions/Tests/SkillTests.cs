// SPDX-License-Identifier: MPL-2.0
// Skill discovery and skill.read: frontmatter parsing, untrusted-content
// handling, mode gating and every failure path. No network involved.

using Floe.Windows.Extensions;

namespace Floe.Windows.Extensions.Tests;

public static class SkillTests
{
    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("skill.discovery.and.read", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var first = fx.WriteSkill("floe-alpha", "First skill.", "## Alpha\nRun alpha.\n");
            var second = fx.WriteSkill("floe-beta", "Second skill.", "## Beta\nRun beta.\n");
            await fx.Service.ConfigureAsync(fx.SkillConfigJson(first, second), CancellationToken.None);

            var agent = fx.Service.Describe("agent");
            Require.True(agent.Count == 1, "one skill.read descriptor for all skills");
            var descriptor = agent[0]!.AsObject();
            Require.Equal("skill.read", (string)descriptor["name"]!, "descriptor name");
            Require.Contains((string)descriptor["description"]!, "floe-alpha", "available skills listed");
            var skillParam = descriptor["parameters"]!["properties"]!["skill"]!.AsObject();
            Require.True(skillParam["enum"] is System.Text.Json.Nodes.JsonArray names && names.Count == 2,
                "skill enum lists both skills");

            var text = await fx.Service.ExecuteAsync("skill.read", fx.Args(("skill", "floe-alpha")), "agent", CancellationToken.None);
            Require.Contains(text, "## Alpha", "full body returned");
            Require.Contains(text, "name: floe-alpha", "frontmatter visible as plain text");
            var other = await fx.Service.ExecuteAsync("skill.read", fx.Args(("skill", "floe-beta")), "agent", CancellationToken.None);
            Require.Contains(other, "Run beta", "second skill readable");
        }));

        checks.Add(Test.Check("skill.describe.hidden.outside.agent", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = fx.WriteSkill("floe-hidden");
            await fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None);
            Require.True(fx.Service.Describe("chat").Count == 0, "chat offers no extensions");
            Require.True(fx.Service.Describe("plan").Count == 0, "plan offers no extensions");
        }));

        checks.Add(Test.Check("skill.read.blocked.outside.agent", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = fx.WriteSkill("floe-mode");
            await fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None);
            foreach (var mode in new[] { "chat", "plan" })
            {
                var ex = Require.ThrowsAsync<ExtensionException>(() =>
                    fx.Service.ExecuteAsync("skill.read", fx.Args(("skill", "floe-mode")), mode, CancellationToken.None));
                Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, $"{mode} mode refused");
                Require.Contains(ex.Message, mode, "error names the mode");
            }
        }));

        checks.Add(Test.Check("skill.read.unknown.skill", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = fx.WriteSkill("floe-known");
            await fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ExecuteAsync("skill.read", fx.Args(("skill", "floe-missing")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotFound, "not found code");
            Require.Contains(ex.Message, "floe-known", "error lists available skills");
        }));

        checks.Add(Test.Check("skill.read.name.is.case.sensitive", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = fx.WriteSkill("floe-case");
            await fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ExecuteAsync("skill.read", fx.Args(("skill", "FLOE-CASE")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotFound, "skill names are exact");
        }));

        checks.Add(Test.Check("skill.read.requires.skill.argument", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = fx.WriteSkill("floe-args");
            await fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ExecuteAsync("skill.read", fx.Args(), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "missing argument rejected");
        }));

        checks.Add(Test.Check("skill.file.missing", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var missing = Path.Combine(fx.SkillsDirectory, "gone", "SKILL.md");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(missing), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotFound, "missing file is actionable");
            Require.Contains(ex.Message, "SKILL.md", "error names the file");
        }));

        checks.Add(Test.Check("skill.frontmatter.required", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var noFrontmatter = Path.Combine(fx.SkillsDirectory, "SKILL.md");
            File.WriteAllText(noFrontmatter, "# Just markdown\n");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(noFrontmatter), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "frontmatter enforced");
        }));

        checks.Add(Test.Check("skill.frontmatter.name.required", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = Path.Combine(fx.SkillsDirectory, "SKILL.md");
            File.WriteAllText(path, "---\ndescription: no name here\n---\nbody\n");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None));
            Require.Contains(ex.Message, "name", "error is actionable");
        }));

        checks.Add(Test.Check("skill.frontmatter.unterminated", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = Path.Combine(fx.SkillsDirectory, "SKILL.md");
            File.WriteAllText(path, "---\nname: floe-x\nno closing marker\n");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None));
            Require.Contains(ex.Message, "unterminated", "error is actionable");
        }));

        checks.Add(Test.Check("skill.name.slug.validated", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = Path.Combine(fx.SkillsDirectory, "SKILL.md");
            File.WriteAllText(path, "---\nname: Floe-Upper\n---\nbody\n");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, "uppercase slug rejected");
        }));

        checks.Add(Test.Check("skill.duplicate.names.across.files.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var one = fx.WriteSkill("floe-same");
            var otherDir = Path.Combine(fx.SkillsDirectory, "other");
            Directory.CreateDirectory(otherDir);
            var two = Path.Combine(otherDir, "SKILL.md");
            File.WriteAllText(two, "---\nname: floe-same\n---\nother body\n");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(one, two), CancellationToken.None));
            Require.Contains(ex.Message, "duplicate", "duplicate skill names refused");
        }));

        checks.Add(Test.Check("skill.oversize.file.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var path = Path.Combine(fx.SkillsDirectory, "SKILL.md");
            File.WriteAllText(path, $"---\nname: floe-big\n---\n{new string('x', 300 * 1024)}\n");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ConfigureAsync(fx.SkillConfigJson(path), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.TooLarge, "oversize skill bounded");
        }));

        checks.Add(Test.Check("execute.before.configure.fails.closed", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ExecuteAsync("skill.read", fx.Args(("skill", "x")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotConfigured, "configure first");
        }));

        checks.Add(Test.Check("execute.unknown.extension.tool", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            await fx.Service.ConfigureAsync("{\"skills\":[],\"mcp\":[]}", CancellationToken.None);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ExecuteAsync("workspace.readFile", fx.Args(), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotFound, "foreign tools are not extension tools");
        }));

        checks.Add(Test.Check("execute.malformed.mcp.name.fails.closed", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            await fx.Service.ConfigureAsync("{\"skills\":[],\"mcp\":[]}", CancellationToken.None);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                fx.Service.ExecuteAsync("mcp.", fx.Args(), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotFound, "malformed mcp name refused");
        }));

        checks.Add(Test.Check("mode.parse.enforces.lowercase", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var ex = Require.Throws<ExtensionException>(() => Task.FromResult(fx.Service.Describe("Agent")));
            Require.Contains(ex.Message, "lowercase", "mode error is actionable");
        }));
    }
}
