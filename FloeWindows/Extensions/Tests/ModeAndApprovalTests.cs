// SPDX-License-Identifier: MPL-2.0
// Approval and mode gating around configured MCP servers. These tests run the
// full ExtensionService against the loopback server through the test-only
// insecure-loopback seam, so they prove exactly which requests leave the
// process and when.

using Floe.Windows.Extensions;

namespace Floe.Windows.Extensions.Tests;

public static class ModeAndApprovalTests
{
    private static ExtensionService LoopbackService(ExtensionFixture fx, FakeMcpServer server, McpClientOptions? options = null) =>
        new(fx.DataDirectory, fx.ApproveCallback, options)
        {
            AllowInsecureLoopbackEndpoints = true,
        };

    private static string LoopbackConfig(FakeMcpServer server) =>
        System.Text.Json.JsonSerializer.Serialize(new
        {
            skills = Array.Empty<string>(),
            mcp = new[] { new { name = "Docs", url = server.Url } },
        });

    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("approval.refused.server.never.contacted", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            fx.ApproveNext(false);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            Require.True(server.CountRequests(_ => true) == 0, "no request left the process");
            Require.True(service.Describe("agent").Count == 0, "refused server offers no tools");
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ExecuteAsync("mcp.Docs.search", fx.Args(("q", "x")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NotFound, "refused server is not callable");
        }));

        checks.Add(Test.Check("approval.granted.server.contacted.once.configured", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = StandardServer();
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);

            var agent = service.Describe("agent");
            Require.True(agent.Count == 1, "one MCP tool described");
            var tool = agent[0]!.AsObject();
            Require.Equal("mcp.Docs.search", (string)tool["name"]!, "full tool name");
            Require.Contains((string)tool["description"]!, "Docs", "server attribution");
            Require.Contains((string)tool["description"]!, "Search documents", "remote description");
            var schema = tool["parameters"]!.AsObject();
            Require.Equal("object", (string)schema["type"]!, "remote schema preserved");

            var methods = server.Requests.Select(r => MethodOf(r.Body)).ToArray();
            Require.Equal("initialize", methods[0], "handshake first");
            Require.True(methods.Contains("notifications/initialized"), "session announced");
            Require.True(methods.Contains("tools/list"), "catalog discovered");
        }));

        checks.Add(Test.Check("approval.refused.call.never.executed", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = StandardServer();
            fx.ApproveNext(true); // configure approval
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);

            var callsBefore = server.CountRequests(r => MethodOf(r.Body) == "tools/call");
            fx.ApproveNext(false); // call approval refused
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ExecuteAsync("mcp.Docs.search", fx.Args(("q", "secret-query")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.Denied, "refusal is a denial");
            Require.Contains(ex.Message, "mcp.Docs.search", "denial names the tool");
            Require.True(server.CountRequests(r => MethodOf(r.Body) == "tools/call") == callsBefore,
                "no tools/call left the process");
        }));

        checks.Add(Test.Check("approval.granted.call.executes", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = StandardServer();
            fx.ApproveNext(true); // configure
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);

            fx.ApproveNext(true); // call
            var result = await service.ExecuteAsync("mcp.Docs.search", fx.Args(("q", "floe")), "agent", CancellationToken.None);
            Require.Contains(result, "result-for:floe", "tool text returned");

            var call = server.Requests.Last(r => MethodOf(r.Body) == "tools/call");
            Require.Contains(call.Body, "\"name\":\"search\"", "remote tool name sent");
            Require.Contains(call.Body, "floe", "arguments forwarded");
            Require.Equal("2", fx.Approvals.Count.ToString(), "exactly two approvals: configure + call");
            Require.Contains(fx.Approvals[1].Text, "mcp.Docs.search", "call approval shows the full tool name");
            Require.Contains(fx.Approvals[1].Text, "floe", "call approval shows the arguments");
        }));

        checks.Add(Test.Check("approval.callback.exception.propagates", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = StandardServer();
            fx.ApproveNextThrows(new InvalidOperationException("ui busy"));
            await using var service = LoopbackService(fx, server);
            var ex = Require.ThrowsAsync<InvalidOperationException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.Equal("ui busy", ex.Message, "callback exception is not swallowed");
            Require.True(server.CountRequests(_ => true) == 0, "no contact before approval resolves");
        }));

        checks.Add(Test.Check("approval.callback.cancellation.is.refusal", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = StandardServer();
            fx.ApproveNextThrows(new OperationCanceledException("user dismissed the prompt"));
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            Require.True(server.CountRequests(_ => true) == 0, "dismissed approval means no contact");
            Require.True(service.Describe("agent").Count == 0, "dismissed server offers nothing");
        }));

        checks.Add(Test.Check("mcp.execute.hidden.outside.agent", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = StandardServer();
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            foreach (var mode in new[] { "chat", "plan" })
            {
                var ex = Require.ThrowsAsync<ExtensionException>(() =>
                    service.ExecuteAsync("mcp.Docs.search", fx.Args(("q", "x")), mode, CancellationToken.None));
                Require.True(ex.Code == ExtensionErrorCode.ValidationFailed, $"{mode} refused");
            }
        }));
    }

    private static FakeMcpServer StandardServer()
    {
        var server = new FakeMcpServer();
        server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
        {
            "initialize" => RawResponse.Json(
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"serverInfo\":{\"name\":\"docs\",\"version\":\"1\"}}}",
                headers: new Dictionary<string, string> { ["Mcp-Session-Id"] = "session-1" }),
            "notifications/initialized" => RawResponse.Json("{}", status: 202),
            "tools/list" => RawResponse.Json(
                "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"search\",\"description\":\"Search documents\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}},\"required\":[\"q\"]}}]}}"),
            "tools/call" => RawResponse.Json(
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"result-for:floe\"}]}}"),
            _ => RawResponse.Json("{}", status: 404),
        });
        return server;
    }

    private static string MethodOf(string body)
    {
        try
        {
            return System.Text.Json.Nodes.JsonNode.Parse(body)?["method"]?.GetValue<string>() ?? string.Empty;
        }
        catch (Exception)
        {
            return string.Empty;
        }
    }
}
