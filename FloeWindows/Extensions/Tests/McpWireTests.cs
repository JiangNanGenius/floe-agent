// SPDX-License-Identifier: MPL-2.0
// MCP Streamable HTTP wire behavior over the loopback server: JSON and SSE
// responses, pagination, session/version headers, bounded bodies, timeouts,
// cancellation, HTTP errors and fail-closed redirects. All servers live on
// 127.0.0.1 inside this process.

using Floe.Windows.Extensions;

namespace Floe.Windows.Extensions.Tests;

public static class McpWireTests
{
    private static ExtensionService LoopbackService(ExtensionFixture fx, FakeMcpServer server, McpClientOptions? options = null) =>
        new(fx.DataDirectory, fx.ApproveCallback, options)
        {
            AllowInsecureLoopbackEndpoints = true,
        };

    private static string LoopbackConfig(FakeMcpServer server, string name = "Docs") =>
        System.Text.Json.JsonSerializer.Serialize(new
        {
            skills = Array.Empty<string>(),
            mcp = new[] { new { name, url = server.Url } },
        });

    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("wire.session.id.and.protocol.version.echoed", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json(
                    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"serverInfo\":{\"name\":\"s\",\"version\":\"1\"}}}",
                    headers: new Dictionary<string, string> { ["Mcp-Session-Id"] = "session-9" }),
                "notifications/initialized" => RawResponse.Json("{}", status: 202),
                "tools/list" => request.Headers.TryGetValue("Mcp-Session-Id", out var session) &&
                                session == "session-9" &&
                                request.Headers.TryGetValue("MCP-Protocol-Version", out _)
                    ? RawResponse.Json(ListResult(2, "[" + Tool("search", "Search") + "]"))
                    : RawResponse.Json("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"missing session headers\"}}", status: 400),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            Require.True(service.Describe("agent").Count == 1, "session headers negotiated");
        }));

        checks.Add(Test.Check("wire.tools.list.over.sse", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json(InitResult(1)),
                "notifications/initialized" => RawResponse.Json("{}", status: 202),
                "tools/list" => RawResponse.EventStream(ListResult(2, "[" + Tool("search", "Search over SSE") + "]")),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            var tool = service.Describe("agent")[0]!.AsObject();
            Require.Contains((string)tool["description"]!, "Search over SSE", "SSE catalog parsed");
        }));

        checks.Add(Test.Check("wire.tools.list.paginates", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json(InitResult(1)),
                "notifications/initialized" => RawResponse.Json("{}", status: 202),
                "tools/list" when request.Body.Contains("cursor") => RawResponse.Json(ListResult(3, "[" + Tool("second", "Second page") + "]", nextCursor: null)),
                "tools/list" => RawResponse.Json(ListResult(2, "[" + Tool("first", "First page") + "]", nextCursor: "page-2")),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            var names = service.Describe("agent").Select(n => (string)n!["name"]!).OrderBy(n => n).ToArray();
            Require.True(names.SequenceEqual(new[] { "mcp.Docs.first", "mcp.Docs.second" }), "both pages discovered");
        }));

        checks.Add(Test.Check("wire.call.is_error.throws", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = SingleToolServer([Tool("search", "Search")], callResult:
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"boom\"}]}}");
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            fx.ApproveNext(true);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ExecuteAsync("mcp.Docs.search", fx.Args(("q", "x")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ExternalFailure, "remote error surfaced");
            Require.Contains(ex.Message, "boom", "remote error text preserved");
        }));

        checks.Add(Test.Check("wire.call.jsonrpc.error.throws", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = SingleToolServer([Tool("search", "Search")], callResult:
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"invalid arguments\"}}");
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            fx.ApproveNext(true);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ExecuteAsync("mcp.Docs.search", fx.Args(("q", "x")), "agent", CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ProtocolError, "JSON-RPC error surfaced");
            Require.Contains(ex.Message, "-32602", "error code preserved");
        }));

        checks.Add(Test.Check("wire.http.500.is.bounded.error", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json("server exploded", status: 500),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NetworkError, "HTTP error mapped");
            Require.Contains(ex.Message, "500", "status preserved");
            Require.Contains(ex.Message, "Docs", "server named");
        }));

        checks.Add(Test.Check("wire.redirect.never.followed", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(RawResponse.Json(
                "{\"note\":\"redirect target\"}", status: 307,
                headers: new Dictionary<string, string> { ["Location"] = "https://evil.example.com/mcp" }));
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.Contains(ex.Message, "307", "redirect surfaced, never followed");
            Require.True(server.CountRequests(_ => true) == 1, "exactly one request: no redirect hop");
        }));

        checks.Add(Test.Check("wire.oversize.response.rejected", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json(InitResult(1) + new string(' ', 64 * 1024)),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server, new McpClientOptions { MaxResponseBytes = 8 * 1024 });
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.TooLarge, "oversize body bounded");
        }));

        checks.Add(Test.Check("wire.request.timeout.bounded", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => new RawResponse { Body = InitResult(1), Delay = TimeSpan.FromSeconds(30) },
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server, new McpClientOptions { RequestTimeout = TimeSpan.FromMilliseconds(300) });
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.Cancelled, "timeout bounded");
            Require.Contains(ex.Message, "Docs", "timeout names the server");
        }));

        checks.Add(Test.Check("wire.user.cancellation.propagates", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => new RawResponse { Body = InitResult(1), Delay = TimeSpan.FromSeconds(30) },
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            using var cts = new CancellationTokenSource(300);
            var ex = Require.ThrowsAsync<OperationCanceledException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), cts.Token));
            Require.True(ex is OperationCanceledException, "user cancellation is not rewritten");
        }));

        checks.Add(Test.Check("wire.empty.body.is.protocol.error", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json(string.Empty),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ProtocolError, "empty body mapped");
        }));

        checks.Add(Test.Check("wire.unsupported.protocol.version.refused", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = new FakeMcpServer();
            server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
            {
                "initialize" => RawResponse.Json("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"1999-01-01\",\"capabilities\":{}}}"),
                _ => RawResponse.Json("{}", status: 404),
            });
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.ProtocolError, "version negotiation enforced");
            Require.Contains(ex.Message, "1999-01-01", "offered version named");
        }));

        checks.Add(Test.Check("wire.oversize.schema.tool.excluded", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = SingleToolServer(
                Tool("search", "Search", schemaSize: 128 * 1024),
                Tool("tiny", "Tiny tool"));
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            var names = service.Describe("agent").Select(n => (string)n!["name"]!).ToArray();
            Require.True(names.SequenceEqual(new[] { "mcp.Docs.tiny" }), "oversize schema excluded, sibling kept");
        }));

        checks.Add(Test.Check("wire.overlong.tool.name.excluded", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            using var server = SingleToolServer(Tool(new string('n', 200), "Long name"));
            fx.ApproveNext(true);
            await using var service = LoopbackService(fx, server);
            await service.ConfigureAsync(LoopbackConfig(server), CancellationToken.None);
            Require.True(service.Describe("agent").Count == 0, "overlong tool names never offered");
        }));

        checks.Add(Test.Check("wire.unreachable.server.is.network.error", async () =>
        {
            await using var fx = ExtensionFixture.Create();
            var config = System.Text.Json.JsonSerializer.Serialize(new
            {
                skills = Array.Empty<string>(),
                mcp = new[] { new { name = "Ghost", url = "https://127.0.0.1:1/mcp" } },
            });
            fx.ApproveNext(true);
            await using var service = new ExtensionService(fx.DataDirectory, fx.ApproveCallback);
            var ex = Require.ThrowsAsync<ExtensionException>(() =>
                service.ConfigureAsync(config, CancellationToken.None));
            Require.True(ex.Code == ExtensionErrorCode.NetworkError, "unreachable server mapped");
            Require.Contains(ex.Message, "Ghost", "error names the server");
        }));
    }

    private static FakeMcpServer SingleToolServer(params string[] tools) =>
        SingleToolServer(tools, callResult: null);

    private static FakeMcpServer SingleToolServer(string[] tools, string? callResult)
    {
        var server = new FakeMcpServer();
        server.Responder = request => Task.FromResult(MethodOf(request.Body) switch
        {
            "initialize" => RawResponse.Json(InitResult(1)),
            "notifications/initialized" => RawResponse.Json("{}", status: 202),
            "tools/list" => RawResponse.Json(ListResult(2, "[" + string.Join(",", tools) + "]")),
            "tools/call" => RawResponse.Json(callResult ??
                "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}"),
            _ => RawResponse.Json("{}", status: 404),
        });
        return server;
    }

    private static string Tool(string name, string description, int schemaSize = 0)
    {
        var schema = schemaSize > 0
            ? "{\"type\":\"object\",\"properties\":{\"pad\":{\"type\":\"string\",\"description\":\"" + new string('p', schemaSize) + "\"}}}"
            : "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}";
        return "{\"name\":\"" + name + "\",\"description\":\"" + description + "\",\"inputSchema\":" + schema + "}";
    }

    private static string InitResult(long id) =>
        "{\"jsonrpc\":\"2.0\",\"id\":" + id + ",\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"serverInfo\":{\"name\":\"s\",\"version\":\"1\"}}}";

    private static string ListResult(long id, string toolsJson, string? nextCursor = null) =>
        "{\"jsonrpc\":\"2.0\",\"id\":" + id + ",\"result\":{\"tools\":" + toolsJson +
        (nextCursor == null ? "}" : ",\"nextCursor\":" + System.Text.Json.JsonSerializer.Serialize(nextCursor) + "}") + "}";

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
