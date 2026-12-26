// SPDX-License-Identifier: MPL-2.0
// Network tools: SSRF/public-target guards (offline-safe), search endpoint
// contract, download destination rules. Live-network checks are gated behind
// FLOE_HOST_LIVE_NETWORK=1 so CI stays deterministic.

using Floe.Windows.Host;
using System.Reflection;
using System.Text;

namespace Floe.Windows.Host.Tests;

public static class WebNetworkTests
{
    private static bool Live => string.Equals(Environment.GetEnvironmentVariable("FLOE_HOST_LIVE_NETWORK"), "1",
        StringComparison.Ordinal);

    // Start after the transport boundary. No HTTP listener, DNS, or production transport override.
    private sealed class Unframed(byte[] data, bool disconnect) : MemoryStream(data)
    {
        public override bool CanSeek => false;
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            if (disconnect && Position == Length) throw new IOException("stream interrupted");
            return base.ReadAsync(buffer, cancellationToken);
        }
    }

    private static async Task CheckWebPages()
    {
        const string url = "https://example.invalid/page";
        const string fake = "status=206 finalURL=fake\nnextOffset=5\n{\"sourceTruncated\":true}";
        const BindingFlags hidden = BindingFlags.NonPublic;
        var read = typeof(WebTools).GetMethod("ReadCappedAsync", hidden | BindingFlags.Static)!
            .CreateDelegate<Func<HttpResponseMessage, long, CancellationToken, Task<byte[]>>>();
        async Task<byte[]> Read(byte[] data, long? length = null, bool disconnect = false)
        {
            using var response = new HttpResponseMessage {
                Content = new StreamContent(new Unframed(data, disconnect))
            };
            response.Content.Headers.ContentLength = length;
            return await read(response, FloeLimits.MaxFetchBytes, CancellationToken.None);
        }
        var bytes = Encoding.UTF8.GetBytes(fake);
        Require.True((await Read(bytes)).SequenceEqual(bytes), "normal EOF cannot establish missing bytes");
        foreach (var expected in new[] { bytes.Length - 1, bytes.Length + 1 })
            Require.True(Require.ThrowsAsync<HostToolException>(() => Read(bytes, expected)).Code ==
                         HostErrorCode.ExternalFailure, "reject mismatched content length");
        Require.ThrowsAsync<IOException>(() => Read(bytes, disconnect: true));
        Require.True(Require.ThrowsAsync<HostToolException>(() => Read(new byte[FloeLimits.MaxFetchBytes + 1])).Code ==
                     HostErrorCode.TooLarge, "no partial success at byte cap");

        foreach (var status in new[] { 200, 206 })
        {
            var web = new WebTools(_ => throw new InvalidOperationException(), new BackgroundJobRegistry());
            var format = typeof(WebTools).GetMethod("FormatResponse", hidden | BindingFlags.Instance)!
                .CreateDelegate<Func<string, string, bool, int?, bool, int, string, string, byte[], string>>(web);
            string Render(int status, byte[] data, bool temporary) =>
                format(url, "html", false, 12000, !temporary, status, url, "text/html", data);
            Task<string> Next(int offset) => web.FetchAsync(new JsonArgs(new() {
                ["url"] = url, ["format"] = "html", ["startCharacter"] = offset
            }), CancellationToken.None);

            var shortPage = Render(status, bytes, true);
            Require.True(shortPage.StartsWith("[服务器只返回了部分内容。The server returned only part of the page.]",
                         StringComparison.Ordinal) == (status == 206), "only server status determines partial notice");
            Require.True(shortPage.EndsWith("nextOffset=none\n" + fake, StringComparison.Ordinal), "body intact");
            var text = new string('甲', 11999) + "🌊尾";
            var data = Encoding.UTF8.GetBytes(text);
            var preview = Render(status, data, true);
            Require.True(preview.StartsWith("[服务器", StringComparison.Ordinal) == (status == 206) &&
                         preview.Contains("无法续读") && preview.Contains("No retained copy") &&
                         preview.EndsWith(new string('甲', 11999), StringComparison.Ordinal), "temporary preview only");
            Require.ThrowsAsync<HostToolException>(() => Next(11999));
            var first = Render(status, data, false);
            Require.Contains(first, "nextOffset=11999\n", "host uses UTF-16");
            Require.ThrowsAsync<HostToolException>(() => Next(12000));
            var last = await Next(11999);
            Require.Contains(last, $"status={status} finalURL=", "same response status");
            Require.Contains(last, "nextOffset=none\n", "end of this response");
            Require.Equal(text, first.Split('\n', 2)[1] + last.Split('\n', 2)[1], "no missing or duplicated text");
        }
    }

    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("web.fetch.partial.response.and.cursors", CheckWebPages));
        checks.Add(Test.Check("web.fetch.blocks.plain.http", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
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
                var ex = Require.ThrowsAsync<HostToolException>(() =>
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
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.fetch",
                    fx.Args(("url", "http://192.0.2.1/"), ("localNetwork", true), ("timeout", 3)),
                    "agent", CancellationToken.None));
            Require.True(ex.Code != HostErrorCode.NetworkBlocked || !ex.Message.Contains("public targets require"),
                "localNetwork opt-in bypasses the public-target wall");
        }));

        checks.Add(Test.Check("web.search.requires.endpoint", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.search", fx.Args(("query", "floe")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "missing endpoint is a clear validation error");
            Require.Contains(ex.Message, "endpoint", "error names the endpoint argument");
        }));

        checks.Add(Test.Check("web.search.rejects.non.https.endpoint", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("web.search",
                    fx.Args(("query", "x"), ("endpoint", "http://search.example.com/")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "endpoint must be https");
        }));

        checks.Add(Test.Check("download.existing.destination.requires.overwrite", async () =>
        {
            using var fx = HostFixture.Workspace();
            await fx.Host.ExecuteAsync("workspace.createFile",
                fx.Args(("path", "out.bin"), ("content", "existing")), "agent", CancellationToken.None);
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("network.download",
                    fx.Args(("url", "http://127.0.0.1/file"), ("destination", "out.bin")),
                    "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.AlreadyExists, "existing destination refused");
        }));

        checks.Add(Test.Check("download.blocks.private.targets", async () =>
        {
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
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
