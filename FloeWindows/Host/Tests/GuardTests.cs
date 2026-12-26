// SPDX-License-Identifier: MPL-2.0
// Windows path-guard checks: traversal, reserved names, ADS, wildcards,
// reparse-point escape (junction/symlink), UTF-8 paging boundaries.

using System.Diagnostics;
using Floe.Windows.Host;

namespace Floe.Windows.Host.Tests;

public static class GuardTests
{
    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("guard.rejects.parent.escape", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", "../escape.txt"), ("content", "x")), "agent", CancellationToken.None));
            Require.Contains(ex.Message, "escapes", "parent traversal refused");
        }));

        checks.Add(Test.Check("guard.rejects.absolute.paths", async () =>
        {
            using var fx = HostFixture.Workspace();
            var outside = Path.Combine(Path.GetTempPath(), "floe-outside-" + Guid.NewGuid().ToString("N"), "x.txt");
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", outside), ("content", "x")), "agent", CancellationToken.None));
            Require.Contains(ex.Message, "workspace-relative", "absolute path refused");
        }));

        checks.Add(Test.Check("guard.rejects.windows.hazards", async () =>
        {
            using var fx = HostFixture.Workspace();
            foreach (var bad in new[] { "file.txt.", "file.txt ", "CON.txt", "con", "a.txt:stream", "wild*.txt", "~/x.txt" })
            {
                var ex = Require.ThrowsAsync<HostToolException>(() =>
                    fx.Host.ExecuteAsync("workspace.createFile",
                        fx.Args(("path", bad), ("content", "x")), "agent", CancellationToken.None));
                Require.True(ex.Code == HostErrorCode.ValidationFailed, $"hazard '{bad}' refused with validation");
            }
        }));

        checks.Add(Test.Check("guard.rejects.dotdot.segment", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", "sub/../../escape.txt"), ("content", "x")), "agent", CancellationToken.None));
            Require.Contains(ex.Message, "escapes", "dotdot escape refused");
        }));

        checks.Add(Test.Check("guard.junction.escape.refused", async () =>
        {
            Require.Windows("junctions");
            using var fx = HostFixture.Workspace();
            var outside = Path.Combine(Path.GetTempPath(), "floe-junction-target-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(outside);
            var link = Path.Combine(fx.Root, "outlink");
            using var mklink = Process.Start(new ProcessStartInfo
            {
                FileName = "cmd.exe",
                Arguments = $"/d /c mklink /J \"{link}\" \"{outside}\"",
                UseShellExecute = false,
                RedirectStandardOutput = true,
                CreateNoWindow = true,
            })!;
            await mklink.WaitForExitAsync();
            if (!Directory.Exists(link))
            {
                throw new Exception($"mklink could not create the test junction (exit {mklink.ExitCode}).");
            }
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.createFile",
                    fx.Args(("path", "outlink/evil.txt"), ("content", "x")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.Conflict, "junction escape is a conflict");
            Require.True(!File.Exists(Path.Combine(outside, "evil.txt")), "no out-of-project write");
            Directory.Delete(link);
            Directory.Delete(outside, recursive: true);
        }));

        checks.Add(Test.Check("guard.readfile.paging.multibyte.boundary", async () =>
        {
            using var fx = HostFixture.Workspace();
            var content = new string('a', 10) + "中文字符" + new string('b', 100); // multibyte early
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "multi.txt"), ("content", content)), "agent", CancellationToken.None);
            var page1 = await fx.Host.ExecuteAsync("workspace.readFile",
                fx.Args(("path", "multi.txt"), ("limit", 12)), "agent", CancellationToken.None);
            var nextOffset = Header(page1, "nextOffset");
            Require.True(nextOffset != "none", "page 1 truncated");
            Require.True(int.Parse(nextOffset!) > 0, "positive next offset");
            var page2 = await fx.Host.ExecuteAsync("workspace.readFile",
                fx.Args(("path", "multi.txt"), ("offset", int.Parse(nextOffset!))), "agent", CancellationToken.None);
            Require.Contains(page2 + page1, "中文字符", "multibyte text recovered across pages");
            Require.Contains(page2, "nextOffset=none", "final page not truncated");
        }));

        checks.Add(Test.Check("guard.readfile.whole.scalar.and.source.change", async () =>
        {
            using var fx = HostFixture.Workspace();
            const string name = "slice.txt";
            var bytes = Utf8Text.Encode("甲乙🌊无尾换行");
            fx.WriteFileBytes(name, bytes);
            Task<string> Read(int offset, int limit) => fx.Host.ExecuteAsync("workspace.readFile",
                fx.Args(("path", name), ("offset", offset), ("limit", limit)), "agent", CancellationToken.None);
            Require.ThrowsAsync<HostToolException>(() => Read(-1, 6));
            var first = await Read(0, 6);
            Require.Equal("6", Header(first, "nextOffset")!, "two complete three-byte characters");
            Require.True(first.EndsWith("甲乙", StringComparison.Ordinal), "no partial lead byte");
            Require.ThrowsAsync<HostToolException>(() => Read(6, 1));
            var second = await Read(6, 4);
            Require.Equal("10", Header(second, "nextOffset")!, "one complete non-BMP scalar");
            Require.True(second.EndsWith("🌊", StringComparison.Ordinal), "paired UTF-16");
            fx.WriteFileBytes(name, Utf8Text.Encode("changed"));
            Require.ThrowsAsync<HostToolException>(() => Read(6, 4));
            Require.True((await Read(0, 64)).EndsWith("changed", StringComparison.Ordinal), "explicit new read");
        }));

        checks.Add(Test.Check("guard.readfile.refuses.binary", async () =>
        {
            using var fx = HostFixture.Workspace();
            fx.WriteFileBytes("bin.dat", new byte[] { 0x48, 0x65, 0x00, 0xFF, 0x10 });
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("workspace.readFile", fx.Args(("path", "bin.dat")), "agent", CancellationToken.None));
            Require.Contains(ex.Message, "binary", "NUL bytes refused");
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
