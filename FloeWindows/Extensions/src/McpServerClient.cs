// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — Streamable HTTP MCP client.
//
// One McpServerClient speaks JSON-RPC 2.0 over the Model Context Protocol
// Streamable HTTP transport for a single configured server:
//
//   initialize                 -> handshake; server picks a protocol version
//                                 from the client's supported list and may
//                                 return an Mcp-Session-Id header.
//   notifications/initialized  -> session announcement (no id, 2xx expected).
//   tools/list                 -> paginated catalog (cursor-bounded).
//   tools/call                 -> one approved tool invocation.
//
// Responses may arrive as application/json or text/event-stream; both are
// parsed. Every request is bounded (RequestTimeout wall clock + MaxResponseBytes
// payload), redirects are never followed (a configured endpoint is an explicit
// trust root), and no ambient credentials (cookies, auth headers) are ever
// attached. Failures throw ExtensionException with stable codes.

using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Floe.Windows.Extensions;

public sealed record McpDiscoveredTool(string Name, string Description, JsonObject Parameters);

internal sealed class McpServerClient : IDisposable
{
    public const string ProtocolVersion = "2025-03-26";
    private static readonly string[] SupportedProtocolVersions = ["2025-03-26", "2025-06-18", "2024-11-05"];

    private static readonly HttpClient SharedClient = CreateClient();

    private readonly string _serverName;
    private readonly Uri _endpoint;
    private readonly McpClientOptions _options;
    private long _nextId;
    private string? _sessionId;
    private string _protocolVersion = ProtocolVersion;
    private bool _disposed;

    public McpServerClient(string serverName, Uri endpoint, McpClientOptions? options = null)
    {
        _serverName = serverName;
        _endpoint = endpoint;
        _options = options ?? new McpClientOptions();
    }

    public string ServerName => _serverName;

    public async Task InitializeAsync(CancellationToken token)
    {
        ThrowIfDisposed();
        var id = NextId();
        var parameters = new JsonObject
        {
            ["protocolVersion"] = ProtocolVersion,
            ["capabilities"] = new JsonObject(),
            ["clientInfo"] = new JsonObject
            {
                ["name"] = "FloeWindowsExtensions",
                ["version"] = "1.0.0-preview.7",
            },
        };
        var (body, _) = await PostAsync(id, "initialize", parameters, token).ConfigureAwait(false);
        var result = body["result"] as JsonObject
            ?? throw Protocol("initialize returned no result object");

        var negotiated = (string?)result["protocolVersion"];
        if (!string.IsNullOrEmpty(negotiated))
        {
            if (Array.IndexOf(SupportedProtocolVersions, negotiated) < 0)
            {
                throw Protocol($"MCP server \"{_serverName}\" selected unsupported protocol version \"{negotiated}\"");
            }
            _protocolVersion = negotiated;
        }
        await NotifyAsync("notifications/initialized", token).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<McpDiscoveredTool>> ListToolsAsync(CancellationToken token)
    {
        ThrowIfDisposed();
        var tools = new List<McpDiscoveredTool>();
        string? cursor = null;
        var requestedCursors = new HashSet<string>(StringComparer.Ordinal);
        for (var page = 0; ; page++)
        {
            if (page >= _options.MaxDiscoveryPages)
            {
                throw Protocol($"tools/list exceeded {_options.MaxDiscoveryPages} pages on server \"{_serverName}\"");
            }
            if (cursor != null && !requestedCursors.Add(cursor))
            {
                throw Protocol($"tools/list repeated a pagination cursor on server \"{_serverName}\"");
            }
            JsonObject? parameters = null;
            if (cursor != null)
            {
                parameters = new JsonObject { ["cursor"] = cursor };
            }
            var (body, _) = await PostAsync(NextId(), "tools/list", parameters, token).ConfigureAwait(false);
            var result = body["result"] as JsonObject
                ?? throw Protocol("tools/list returned no result object");
            if (result["tools"] is not JsonArray array)
            {
                throw Protocol("tools/list did not return a tools array");
            }
            foreach (var node in array)
            {
                if (node is not JsonObject tool)
                {
                    continue;
                }
                var name = (string?)tool["name"];
                if (string.IsNullOrEmpty(name))
                {
                    continue;
                }
                var schema = tool["inputSchema"] as JsonObject ?? new JsonObject
                {
                    ["type"] = "object",
                    ["additionalProperties"] = true,
                };
                if (schema.ToJsonString().Length > _options.MaxToolSchemaChars)
                {
                    continue; // oversize schemas are excluded, never executed
                }
                var description = ((string?)tool["description"] ?? name).Trim();
                if (description.Length > 4096)
                {
                    description = description.Substring(0, 4093) + "...";
                }
                tools.Add(new McpDiscoveredTool(name, description, schema));
            }
            cursor = (string?)result["nextCursor"];
            if (string.IsNullOrEmpty(cursor) || tools.Count >= _options.MaxToolsPerServer)
            {
                break;
            }
        }
        return tools.Count > _options.MaxToolsPerServer
            ? tools.GetRange(0, _options.MaxToolsPerServer)
            : tools;
    }

    public async Task<string> CallToolAsync(string toolName, JsonObject arguments, CancellationToken token)
    {
        ThrowIfDisposed();
        var parameters = new JsonObject
        {
            ["name"] = toolName,
            ["arguments"] = arguments?.DeepClone() ?? new JsonObject(),
        };
        var (body, _) = await PostAsync(NextId(), "tools/call", parameters, token).ConfigureAwait(false);
        var result = body["result"] as JsonObject
            ?? throw Protocol($"tools/call \"{toolName}\" returned no result object");

        var text = ToolResultText(result, out var isError);
        if (Encoding.UTF8.GetByteCount(text) > ExtensionLimits.MaxToolResultBytes)
        {
            throw ExtensionException.TooLarge(
                $"MCP tool \"{toolName}\" on server \"{_serverName}\" returned more than {ExtensionLimits.MaxToolResultBytes / 1024} KiB of text");
        }
        if (isError)
        {
            throw new ExtensionException(ExtensionErrorCode.ExternalFailure,
                $"MCP tool \"{toolName}\" on server \"{_serverName}\" reported an error: {text}");
        }
        return text;
    }

    private static string ToolResultText(JsonObject result, out bool isError)
    {
        isError = result["isError"]?.GetValue<bool>() == true;
        if (result["content"] is not JsonArray content || content.Count == 0)
        {
            return result.ToJsonString();
        }
        var builder = new StringBuilder();
        bool first = true;
        foreach (var node in content)
        {
            if (node is not JsonObject item)
            {
                continue;
            }
            if (!first) builder.Append('\n');
            first = false;
            var type = (string?)item["type"];
            if (type == "text" && item["text"] is JsonValue textValue &&
                textValue.TryGetValue<string>(out var text))
            {
                builder.Append(text);
            }
            else if (item.ToJsonString() is { Length: > 0 } other)
            {
                builder.Append(other);
            }
        }
        return builder.ToString();
    }

    // MARK: - Transport

    private async Task NotifyAsync(string method, CancellationToken token)
    {
        using var request = BuildRequest(null, method, null);
        using var response = await SendAsync(request, token).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw Protocol(
                $"MCP server \"{_serverName}\" rejected {method} with HTTP {(int)response.StatusCode}");
        }
    }

    private async Task<(JsonObject Body, string SessionId)> PostAsync(long id, string method, JsonObject? parameters, CancellationToken token)
    {
        using var request = BuildRequest(id, method, parameters);
        using var response = await SendAsync(request, token).ConfigureAwait(false);

        string? sessionHeader = null;
        if (response.Headers.TryGetValues("Mcp-Session-Id", out var values))
        {
            sessionHeader = values.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
        }
        if (!string.IsNullOrEmpty(sessionHeader))
        {
            _sessionId = sessionHeader.Trim();
        }

        var status = (int)response.StatusCode;
        if (status < 200 || status >= 300)
        {
            var snippet = await BoundedBodySnippetAsync(response, token).ConfigureAwait(false);
            throw new ExtensionException(ExtensionErrorCode.NetworkError,
                $"MCP server \"{_serverName}\" returned HTTP {status} for {method}: {snippet}");
        }

        var payload = await ReadBoundedBodyAsync(response, id, token).ConfigureAwait(false);
        var message = ParseMessage(payload, response.Content.Headers.ContentType?.MediaType, id);
        if (message["error"] is JsonObject error)
        {
            var code = (int?)error["code"] ?? 0;
            var messageText = (string?)error["message"] ?? "unspecified MCP error";
            throw new ExtensionException(ExtensionErrorCode.ProtocolError,
                $"MCP server \"{_serverName}\" error {code} on {method}: {ExtensionConfig.Shorten(messageText)}");
        }
        return (message, _sessionId ?? string.Empty);
    }

    private HttpRequestMessage BuildRequest(long? id, string method, JsonObject? parameters)
    {
        var rpc = new JsonObject
        {
            ["jsonrpc"] = "2.0",
            ["method"] = method,
        };
        if (id.HasValue)
        {
            rpc["id"] = id.Value;
        }
        if (parameters != null)
        {
            rpc["params"] = parameters;
        }
        var request = new HttpRequestMessage(HttpMethod.Post, _endpoint)
        {
            Content = new StringContent(rpc.ToJsonString(), new UTF8Encoding(false), "application/json"),
        };
        request.Headers.Accept.ParseAdd("application/json, text/event-stream");
        request.Headers.TryAddWithoutValidation("MCP-Protocol-Version", _protocolVersion);
        if (!string.IsNullOrEmpty(_sessionId))
        {
            request.Headers.TryAddWithoutValidation("Mcp-Session-Id", _sessionId);
        }
        return request;
    }

    private async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(_options.RequestTimeout);
        HttpResponseMessage response;
        try
        {
            response = await SharedClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested)
        {
            throw new ExtensionException(ExtensionErrorCode.Cancelled,
                $"MCP server \"{_serverName}\" did not answer within {_options.RequestTimeout.TotalSeconds:0}s");
        }
        catch (HttpRequestException ex)
        {
            throw new ExtensionException(ExtensionErrorCode.NetworkError,
                $"cannot reach MCP server \"{_serverName}\" at {ExtensionConfig.RedactUrl(_endpoint)}: {ex.Message}", ex);
        }
        return response;
    }

    private async Task<byte[]> ReadBoundedBodyAsync(HttpResponseMessage response, long id, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(_options.RequestTimeout);
        token = deadline.Token;
        var sse = string.Equals(response.Content.Headers.ContentType?.MediaType, "text/event-stream", StringComparison.OrdinalIgnoreCase);
        int block = 0;
        var stream = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        await using (stream.ConfigureAwait(false))
        {
            var buffer = new byte[_options.MaxResponseBytes + 1];
            var read = 0;
            int count;
            while ((count = await stream.ReadAsync(buffer.AsMemory(read, buffer.Length - read), token).ConfigureAwait(false)) > 0)
            {
                var start = read;
                read += count;
                if (sse && read <= _options.MaxResponseBytes)
                {
                    for (int i = start; i < read; i++)
                    {
                        if (buffer[i] != '\n' || i < 1 ||
                            (buffer[i-1] != '\n' && !(i >= 2 && buffer[i-1] == '\r' && buffer[i-2] == '\n'))) continue;
                        var fragment = buffer.AsSpan(block, i + 1 - block).ToArray();
                        block = i + 1;
                        try
                        {
                            if (ParseEventStream(fragment, id) is JsonObject reply && MatchesId(reply, id)) return fragment;
                        }
                        catch (ExtensionException) { /* keepalive or another notification */ }
                    }
                }
                if (read > _options.MaxResponseBytes)
                {
                    throw ExtensionException.TooLarge(
                        $"MCP server \"{_serverName}\" sent more than {_options.MaxResponseBytes / 1024 / 1024} MiB for one response");
                }
            }
            return buffer.AsSpan(0, read).ToArray();
        }
    }

    private static async Task<string> BoundedBodySnippetAsync(HttpResponseMessage response, CancellationToken token)
    {
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(TimeSpan.FromSeconds(5));
            await using var content = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
            var bytes = new byte[256];
            int read = await content.ReadAsync(bytes, deadline.Token).ConfigureAwait(false);
            var text = Encoding.UTF8.GetString(bytes, 0, read);
            return ExtensionConfig.Shorten(text.Trim());
        }
        catch (Exception)
        {
            return "<unreadable body>";
        }
    }

    private JsonObject ParseMessage(byte[] payload, string? mediaType, long expectedId)
    {
        if (payload.Length == 0)
        {
            throw Protocol($"MCP server \"{_serverName}\" returned an empty body for request {expectedId}");
        }
        JsonNode? node;
        if (mediaType != null && mediaType.Contains("text/event-stream", StringComparison.OrdinalIgnoreCase))
        {
            node = ParseEventStream(payload, expectedId);
        }
        else
        {
            try
            {
                node = JsonNode.Parse(payload);
            }
            catch (JsonException ex)
            {
                throw Protocol($"MCP server \"{_serverName}\" returned invalid JSON: {ex.Message}");
            }
        }
        if (node is not JsonObject message)
        {
            throw Protocol($"MCP server \"{_serverName}\" returned a non-object JSON-RPC message");
        }
        if (!MatchesId(message, expectedId)) throw Protocol("MCP response ID mismatch");
        if ((string?)message["jsonrpc"] != "2.0")
        {
            throw Protocol("MCP server returned a message without jsonrpc \"2.0\"");
        }
        return message;
    }

    private JsonNode? ParseEventStream(byte[] payload, long expectedId)
    {
        var text = Encoding.UTF8.GetString(payload);
        var data = new StringBuilder();
        var sawData = false;
        foreach (var rawLine in text.Split('\n'))
        {
            var line = rawLine.TrimEnd('\r');
            if (line.Length == 0)
            {
                if (sawData)
                {
                    var candidate = TryParseDataBlock(data.ToString(), expectedId);
                    if (candidate != null)
                    {
                        return candidate;
                    }
                    data.Clear();
                    sawData = false;
                }
                continue;
            }
            if (line.StartsWith(":", StringComparison.Ordinal) || line.StartsWith("event:", StringComparison.Ordinal))
            {
                continue;
            }
            if (line.StartsWith("data:", StringComparison.Ordinal))
            {
                sawData = true;
                var value = line.Substring(5);
                if (value.StartsWith(' '))
                {
                    value = value.Substring(1);
                }
                if (data.Length > 0)
                {
                    data.Append('\n');
                }
                data.Append(value);
            }
        }
        if (sawData)
        {
            var candidate = TryParseDataBlock(data.ToString(), expectedId);
            if (candidate != null)
            {
                return candidate;
            }
        }
        throw Protocol($"MCP server \"{_serverName}\" event stream ended without a response to request {expectedId}");
    }

    private JsonNode? TryParseDataBlock(string block, long expectedId)
    {
        JsonNode? node;
        try
        {
            node = JsonNode.Parse(block);
        }
        catch (JsonException)
        {
            return null;
        }
        if (node is JsonObject message && MatchesId(message, expectedId))
        {
            return message;
        }
        return null;
    }

    private static bool MatchesId(JsonObject message, long expectedId) =>
        message["id"] is JsonValue value && value.TryGetValue<long>(out var id) && id == expectedId;

    private ExtensionException Protocol(string message) =>
        new(ExtensionErrorCode.ProtocolError, message);

    private long NextId() => ++_nextId;

    private void ThrowIfDisposed() =>
        ObjectDisposedException.ThrowIf(_disposed, this);

    public void Dispose()
    {
        _disposed = true;
    }

    private static HttpClient CreateClient()
    {
        var handler = new SocketsHttpHandler
        {
            AllowAutoRedirect = false, // a configured endpoint is an explicit trust root; never follow redirects
            UseCookies = false,        // no ambient credentials
            ConnectTimeout = TimeSpan.FromSeconds(15),
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
        };
        var client = new HttpClient(handler)
        {
            Timeout = System.Threading.Timeout.InfiniteTimeSpan, // per-call linked CTS bounds it
        };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("FloeWindowsExtensions/1.0 (+https://www.floe-agent.com)");
        return client;
    }
}

public sealed class McpClientOptions
{
    public TimeSpan RequestTimeout { get; init; } = ExtensionLimits.RequestTimeout;
    public int MaxResponseBytes { get; init; } = ExtensionLimits.MaxResponseBytes;
    public int MaxToolsPerServer { get; init; } = ExtensionLimits.MaxToolsPerServer;
    public int MaxToolSchemaChars { get; init; } = ExtensionLimits.MaxToolSchemaBytes;
    public int MaxDiscoveryPages { get; init; } = ExtensionLimits.MaxDiscoveryPages;
}
