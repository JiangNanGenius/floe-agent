// SPDX-License-Identifier: MPL-2.0
// Network tools: SSRF/public-target guards (offline-safe), search endpoint
// contract, download destination rules. Live-network checks are gated behind
// FLOE_HOST_LIVE_NETWORK=1 so CI stays deterministic.

using Floe.Windows.Host;

namespace Floe.Windows.Host.Tests;

public static class WebNetworkTests
{
    private static bool Live => string.Equals(Environment.GetEnvironmentVariable("FLOE_HOST_LIVE_NETWORK"), "1",
        StringComparison.Ordinal);

    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("web.fetch.blocks.plain.http", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.fetch", fx.Args(("url", "http://example.com/")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.NetworkBlocked, "http blocked without localNetwork");
        }));

        checks.Add(Test.Check("web.fetch.blocks.loopback.and.linklocal", async () =>
        {
            using var fx = HostFixture.Workspace();
            foreach (var url in new[]
            {
                "https://127.0.0.1/",
                "https://localhost/",
                "https://169.254.169.254/latest/meta-data",
                "https://user:pass@example.com/",
                "https://192.168.1.10/",
                "https://10.0.0.5/",
            })
            {
                var ex = await Require.ThrowsAsync<HostToolException>(() =>
                    fx.Host.ExecuteAsync("web.fetch", fx.Args(("url", url)), "agent", CancellationToken.None));
                Require.True(ex.Code == HostErrorCode.NetworkBlocked, $"{url} blocked");
            }
        }));

        checks.Add(Test.Check("web.fetch.localnetwork.allows.private.http", async () =>
        {
            using var fx = HostFixture.Workspace();
            // Validation passes the policy; the connection itself fails on this
            // CI host, which proves the opt-in reached the transport instead of
            // the policy wall.
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.fetch",
                    fx.Args(("url", "http://192.0.2.1/"), ("localNetwork", true), ("timeout", 3)),
                    "agent", CancellationToken.None));
            Require.True(ex.Code != HostErrorCode.NetworkBlocked || !ex.Message.Contains("public targets require"),
                "localNetwork opt-in bypasses the public-target wall");
        }));

        checks.Add(Test.Check("web.search.requires.endpoint", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.search", fx.Args(("query", "floe")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "missing endpoint is a clear validation error");
            Require.Contains(ex.Message, "endpoint", "error names the endpoint argument");
        }));

        checks.Add(Test.Check("web.search.rejects.non.https.endpoint", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.search",
                    fx.Args(("query", "x"), ("endpoint", "http://search.example.com/")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "endpoint must be https");
        }));

        checks.Add(Test.Check("download.existing.destination.requires.overwrite", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "out.bin"), ("content", "existing")), "agent", CancellationToken.None);
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("network.download",
                    fx.Args(("url", "http://127.0.0.1/file"), ("destination", "out.bin")),
                    "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.AlreadyExists, "existing destination refused");
        }));

        checks.Add(Test.Check("download.blocks.private.targets", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = await Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("network.download",
                    fx.Args(("url", "https://169.254.169.254/x"), ("destination", "x.bin")),
                    "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.NetworkBlocked, "metadata endpoint blocked");
        }));

        checks.Add(Test.Check("live.fetch.example.com", async () =>
        {
            if (!Live)
            {
                throw new SkipException("set FLOE_HOST_LIVE_NETWORK=1 to run live network checks");
            }
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("web.fetch",
                fx.Args(("url", "https://example.com/")), "agent", CancellationToken.None);
            Require.Contains(result, "status=200", "example.com reachable");
            Require.Contains(result, "Example Domain", "readable extraction");
        }));

        checks.Add(Test.Check("live.download.undoable", async () =>
        {
            if (!Live)
            {
                throw new SkipException("set FLOE_HOST_LIVE_NETWORK=1 to run live network checks");
            }
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("network.download",
                fx.Args(("url", "https://example.com/"), ("destination", "site.html")),
                "agent", CancellationToken.None);
            Require.Contains(result, "downloaded=site.html", "download summary");
            Require.True(fx.ReadFileBytes("site.html").Length > 0, "file written");
            var undone = await fx.Host.ExecuteAsync("workspace.undo", fx.Args(), "agent", CancellationToken.None);
            Require.Contains(undone, "deleted=site.html", "download undo deletes created file");
        }));
    }
}
