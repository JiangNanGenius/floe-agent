// SPDX-License-Identifier: MPL-2.0
// Workspace tool behavior: create/write/patch, conflicts, prewrite diff,
// atomicity, search, directory paging, undo semantics.

using Floe.Windows.Host;

namespace Floe.Windows.Host.Tests;

public static class WorkspaceToolTests
{
    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("workspace.chinese.path.and.cache", async () =>
        {
            using var fx = HostFixture.Workspace();
            const string path = "项目 资料/记录 (一).txt";
            await fx.Host.ExecuteAsync("workspace.createFile", fx.Args(("path",path),("content","中文结果")), "agent", default);
            Require.Equal("中文结果",fx.ReadFileText(path),"Unicode file");
            var result = await fx.Host.ExecuteAsync("workspace.readFile",fx.Args(("path",path)),"agent",default);
            Require.Contains(result,"中文结果","Unicode read");
            var info = new System.Diagnostics.ProcessStartInfo();
            var parent = Path.Combine(fx.Root,"依赖 数据");
            TaskEnvironment.Apply(info,parent);
            foreach (string key in new[] { "TEMP", "PIP_CACHE_DIR", "npm_config_cache", "NUGET_PACKAGES", "GOMODCACHE" })
                Require.True(info.Environment[key]!.StartsWith(Path.Combine(parent,"Cache") + Path.DirectorySeparatorChar),"cache " + key);
        }));

        checks.Add(Test.Check("write.create.then.read.roundtrip", async () =>
        {
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "docs/a.txt"), ("content", "line one\nline two")), "agent", CancellationToken.None);
            Require.Contains(result, "created=docs/a.txt", "create summary");
            Require.Equal("line one\nline two", fx.ReadFileText("docs/a.txt"), "roundtrip bytes");
        }));

        checks.Add(Test.Check("write.create.existing.fails.unless.overwrite", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "v1")), "agent", CancellationToken.None);
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", "a.txt"), ("content", "v2")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.AlreadyExists, "second create conflicts");
            var replaced = await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "v2"), ("overwrite", true)), "agent", CancellationToken.None);
            Require.Contains(replaced, "written=a.txt", "overwrite replaces");
            Require.Equal("v2", fx.ReadFileText("a.txt"), "overwrite bytes");
        }));

        checks.Add(Test.Check("write.writefile.sha.conflict", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "original")), "agent", CancellationToken.None);
            var stale = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.writeFile",
                    fx.Args(("path", "a.txt"), ("content", "new"), ("expectedSHA256", new string('0', 64))),
                    "agent", CancellationToken.None));
            Require.True(stale.Code == HostErrorCode.Conflict, "stale sha conflicts");
            Require.Equal("original", fx.ReadFileText("a.txt"), "conflict left file untouched");

            var page = await fx.Host.ExecuteAsync("workspace.readFile", fx.Args(("path", "a.txt")), "agent", CancellationToken.None);
            var sha = Header(page, "pageSHA256")!;
            await fx.Host.ExecuteAsync("workspace.writeFile",
                fx.Args(("path", "a.txt"), ("content", "new"), ("expectedSHA256", sha)), "agent", CancellationToken.None);
            Require.Equal("new", fx.ReadFileText("a.txt"), "matching sha commits");
        }));

        checks.Add(Test.Check("write.prewrite.diff.emitted", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "alpha\nbeta\ngamma\n")), "agent", CancellationToken.None);
            await fx.Host.ExecuteAsync("workspace.writeFile",
                fx.Args(("path", "a.txt"), ("content", "alpha\nBETA\ngamma\n")), "agent", CancellationToken.None);
            Require.True(fx.Output.Any(line => line.Contains("--- a/a.txt", StringComparison.Ordinal)
                && line.Contains("-beta", StringComparison.Ordinal) && line.Contains("+BETA", StringComparison.Ordinal)),
                "unified diff shown before write");
        }));

        checks.Add(Test.Check("patch.applies.and.reports", async () =>
        {
            using var fx = HostFixture.Workspace();
            var original = string.Join('\n', Enumerable.Range(1, 10).Select(i => $"line{i}")) + "\n";
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "code.txt"), ("content", original)), "agent", CancellationToken.None);
            var patch = "--- a/code.txt\n+++ b/code.txt\n@@ -4,3 +4,3 @@\n line4\n-line5\n+LINE5\n line6\n";
            var result = await fx.Host.ExecuteAsync("workspace.applyPatch",
                fx.Args(("path", "code.txt"), ("patch", patch)), "agent", CancellationToken.None);
            Require.Contains(result, "patched=code.txt hunks=1 added=1 removed=1", "patch summary");
            Require.Contains(fx.ReadFileText("code.txt"), "LINE5", "patched content");
            Require.Contains(fx.ReadFileText("code.txt"), "line9", "siblings intact");
        }));

        checks.Add(Test.Check("patch.failure.leaves.file.untouched", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "one\ntwo\nthree\n")), "agent", CancellationToken.None);
            var before = fx.ReadFileText("a.txt");
            var bad = "--- a/a.txt\n+++ b/a.txt\n@@ -1,2 +1,2 @@\n one\n-MISMATCH\n+new\n";
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.applyPatch",
                    fx.Args(("path", "a.txt"), ("patch", bad)), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "hunk mismatch refused");
            Require.Equal(before, fx.ReadFileText("a.txt"), "all-or-nothing");
        }));

        checks.Add(Test.Check("patch.falls.back.to.unique.context", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "aaa\nbbb\nccc\nddd\n")), "agent", CancellationToken.None);
            // Stated position 1 is wrong; the unique context "ccc" saves it.
            var patch = "--- a/a.txt\n+++ b/a.txt\n@@ -1,1 +1,1 @@\n-ccc\n+CCC\n";
            await fx.Host.ExecuteAsync("workspace.applyPatch",
                fx.Args(("path", "a.txt"), ("patch", patch)), "agent", CancellationToken.None);
            Require.Contains(fx.ReadFileText("a.txt"), "CCC", "unique context applied");
        }));

        checks.Add(Test.Check("search.content.and.filename", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "src/one.cs"), ("content", "class Alpha {\n  int needleField;\n}\n")), "agent", CancellationToken.None);
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "src/two.cs"), ("content", "nothing here\n")), "agent", CancellationToken.None);
            var content = await fx.Host.ExecuteAsync("workspace.searchFiles",
                fx.Args(("query", "needlefield"), ("path", "src")), "agent", CancellationToken.None);
            Require.Contains(content, "src/one.cs:2", "content hit with line number");
            Require.Contains(content, "hits=1", "content hit count");
            var names = await fx.Host.ExecuteAsync("workspace.searchFiles",
                fx.Args(("query", "two"), ("mode", "filename")), "agent", CancellationToken.None);
            Require.Contains(names, "src/two.cs", "filename hit");
        }));

        checks.Add(Test.Check("list.directory.paging", async () =>
        {
            using var fx = HostFixture.Workspace();
            for (var i = 0; i < 250; i++)
            {
                await fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", $"dir/f{i:000}.txt"), ("content", "x")), "agent", CancellationToken.None);
            }
            var page1 = await fx.Host.ExecuteAsync("workspace.listDirectory",
                fx.Args(("path", "dir")), "agent", CancellationToken.None);
            Require.Contains(page1, "entries=200", "first page size");
            var token = Header(page1, "nextPageToken");
            Require.True(token == "200", "page token is the next offset");
            var page2 = await fx.Host.ExecuteAsync("workspace.listDirectory",
                fx.Args(("path", "dir"), ("pageToken", "200")), "agent", CancellationToken.None);
            Require.Contains(page2, "entries=50", "second page size");
            Require.True(Header(page2, "nextPageToken") == null, "no third page");
        }));

        checks.Add(Test.Check("undo.restores.write", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "v1")), "agent", CancellationToken.None);
            await fx.Host.ExecuteAsync("workspace.writeFile",
                fx.Args(("path", "a.txt"), ("content", "v2")), "agent", CancellationToken.None);
            var result = await fx.Host.ExecuteAsync("workspace.undo", fx.Args(), "agent", CancellationToken.None);
            Require.Contains(result, "undone=1", "one record undone");
            Require.Equal("v1", fx.ReadFileText("a.txt"), "original bytes restored");
        }));

        checks.Add(Test.Check("undo.deletes.created.file", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "new.txt"), ("content", "x")), "agent", CancellationToken.None);
            var result = await fx.Host.ExecuteAsync("workspace.undo", fx.Args(), "agent", CancellationToken.None);
            Require.Contains(result, "deleted=new.txt", "created file deleted by undo");
            Require.True(!File.Exists(Path.Combine(fx.Root, "new.txt")), "file absent");
        }));

        checks.Add(Test.Check("undo.multiple.steps.and.path.filter", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a/one.txt"), ("content", "1")), "agent", CancellationToken.None);
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "b/two.txt"), ("content", "2")), "agent", CancellationToken.None);
            var filtered = await fx.Host.ExecuteAsync("workspace.undo",
                fx.Args(("steps", 10), ("path", "b")), "agent", CancellationToken.None);
            Require.Contains(filtered, "deleted=b/two.txt", "path filter scoped undo");
            Require.True(File.Exists(Path.Combine(fx.Root, "a", "one.txt")), "other file untouched");
            var rest = await fx.Host.ExecuteAsync("workspace.undo", fx.Args(("steps", 10)), "agent", CancellationToken.None);
            Require.Contains(rest, "undone=1", "remaining record undone");
        }));

        checks.Add(Test.Check("undo.refuses.when.file.changed", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "by-tool")), "agent", CancellationToken.None);
            File.WriteAllText(Path.Combine(fx.Root, "a.txt"), "by-user");
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.undo", fx.Args(), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.Conflict, "changed file refused");
            Require.Equal("by-user", fx.ReadFileText("a.txt"), "user data preserved");
        }));

        checks.Add(Test.Check("undo.survives.host.restart", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "v1")), "agent", CancellationToken.None);
            await fx.Host.ExecuteAsync("workspace.writeFile",
                fx.Args(("path", "a.txt"), ("content", "v2")), "agent", CancellationToken.None);
            fx.Host.Dispose();
            using var reloaded = new ToolHost(fx.Root, fx.StateDirectory, (_, _) => Task.FromResult(true), _ => { });
            var result = await reloaded.ExecuteAsync("workspace.undo", fx.Args(), "agent", CancellationToken.None);
            Require.Contains(result, "undone=1", "journal durable across hosts");
            Require.Equal("v1", fx.ReadFileText("a.txt"), "restored after restart");
        }));

        checks.Add(Test.Check("writefile.mtime.conflict", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "a.txt"), ("content", "x")), "agent", CancellationToken.None);
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.writeFile",
                    fx.Args(("path", "a.txt"), ("content", "y"), ("expectedMtime", 1.0)), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.Conflict, "stale mtime conflicts");
        }));
    }

    private static string? Header(string page, string key)
    {
        var line = page.Split('\n', 2)[0];
        foreach (var field in line.Split(' '))
        {
            var parts = field.Split('=', 2);
            if (parts.Length == 2 && parts[0] == key)
            {
                return parts[1];
            }
        }
        return null;
    }
}
