// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions tests — minimal loopback HTTP/1.1 server.
//
// A raw TcpListener speaking just enough HTTP for the MCP Streamable HTTP
// transport: request line, headers, Content-Length bodies, keep-alive, and
// scripted JSON or text/event-stream responses. It exists so the wire tests
// exercise initialize / tools/list / tools/call against a real socket server
// without any external service, privileged port, http.sys reservation or
// Administrator rights.

using System.Net;
using System.Net.Sockets;
using System.Text;

namespace Floe.Windows.Extensions.Tests;

public sealed record RecordedRequest(string Method, string Path, IReadOnlyDictionary<string, string> Headers, string Body);

public sealed class RawResponse
{
    public int Status { get; init; } = 200;
    public string ContentType { get; init; } = "application/json";
    public string Body { get; init; } = "{}";
    public IReadOnlyDictionary<string, string>? Headers { get; init; }
    public TimeSpan Delay { get; init; } = TimeSpan.Zero;

    public static RawResponse Json(string body, int status = 200, IReadOnlyDictionary<string, string>? headers = null) =>
        new() { Status = status, ContentType = "application/json", Body = body, Headers = headers };

    public static RawResponse EventStream(string dataBlock, IReadOnlyDictionary<string, string>? headers = null) =>
        new()
        {
            Status = 200,
            ContentType = "text/event-stream",
            Body = $"event: message\ndata: {dataBlock}\n\n",
            Headers = headers,
        };
}

public sealed class FakeMcpServer : IDisposable
{
    private readonly TcpListener _listener;
    private readonly CancellationTokenSource _stop = new();
    private readonly Task _acceptLoop;
    private readonly List<TcpClient> _clients = new();
    private readonly List<RecordedRequest> _requests = new();
    private readonly object _sync = new();
    private bool _disposed;

    public FakeMcpServer()
    {
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _acceptLoop = Task.Run(AcceptLoopAsync);
    }

    /// <summary>Base URL admitted by the test-only loopback config seam.</summary>
    public string Url => $"http://127.0.0.1:{Port}/mcp";

    public int Port { get; }

    /// <summary>Scripted responder. Receives each request in arrival order.</summary>
    public Func<RecordedRequest, Task<RawResponse>>? Responder { get; set; }

    public IReadOnlyList<RecordedRequest> Requests
    {
        get
        {
            lock (_sync)
            {
                return _requests.ToArray();
            }
        }
    }

    public int CountRequests(Func<RecordedRequest, bool> predicate) =>
        Requests.Count(predicate);

    private async Task AcceptLoopAsync()
    {
        while (!_stop.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync(_stop.Token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (SocketException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            lock (_sync)
            {
                _clients.Add(client);
            }
            _ = Task.Run(() => HandleClientAsync(client));
        }
    }

    private async Task HandleClientAsync(TcpClient client)
    {
        using (client)
        {
            var stream = client.GetStream();
            var buffer = new byte[64 * 1024];
            try
            {
                while (!_stop.IsCancellationRequested)
                {
                    var request = await ReadRequestAsync(stream, buffer).ConfigureAwait(false);
                    if (request == null)
                    {
                        break; // client closed the connection
                    }
                    lock (_sync)
                    {
                        _requests.Add(request);
                    }
                    var response = Responder != null
                        ? await Responder(request).ConfigureAwait(false)
                        : RawResponse.Json("{}", status: 404);
                    if (response.Delay > TimeSpan.Zero)
                    {
                        try
                        {
                            await Task.Delay(response.Delay, _stop.Token).ConfigureAwait(false);
                        }
                        catch (OperationCanceledException) when (_stop.IsCancellationRequested)
                        {
                            return; // shutdown during a scripted delay
                        }
                    }
                    await WriteResponseAsync(stream, response).ConfigureAwait(false);
                }
            }
            catch (IOException)
            {
                // client went away mid-test; fine
            }
            catch (SocketException)
            {
                // client went away mid-test; fine
            }
            catch (ObjectDisposedException)
            {
                // server disposed mid-test; fine
            }
            catch (OperationCanceledException) when (_stop.IsCancellationRequested)
            {
                // shutdown; fine
            }
        }
    }

    private static async Task<RecordedRequest?> ReadRequestAsync(NetworkStream stream, byte[] buffer)
    {
        var headerBytes = new List<byte>();
        var tail = -1; // matched prefix length of CRLFCRLF
        byte[] pattern = [(byte)'\r', (byte)'\n', (byte)'\r', (byte)'\n'];
        while (true)
        {
            var read = await stream.ReadAsync(buffer.AsMemory(0, 1)).ConfigureAwait(false);
            if (read == 0)
            {
                return null;
            }
            var b = buffer[0];
            headerBytes.Add(b);
            if (headerBytes.Count > 64 * 1024)
            {
                throw new IOException("request headers too large");
            }
            tail = b == pattern[tail + 1] ? tail + 1 : b == pattern[0] ? 0 : -1;
            if (tail == pattern.Length - 1)
            {
                break;
            }
        }

        var headerText = Encoding.ASCII.GetString(headerBytes.ToArray());
        var lines = headerText.Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length == 0)
        {
            return null;
        }
        var parts = lines[0].Split(' ');
        var method = parts.Length > 0 ? parts[0] : "";
        var path = parts.Length > 1 ? parts[1] : "";
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (var i = 1; i < lines.Length; i++)
        {
            var colon = lines[i].IndexOf(':');
            if (colon <= 0)
            {
                continue;
            }
            headers[lines[i].Substring(0, colon).Trim()] = lines[i].Substring(colon + 1).Trim();
        }

        var body = string.Empty;
        if (headers.TryGetValue("Content-Length", out var lengthText) &&
            int.TryParse(lengthText, out var length) && length > 0)
        {
            var bodyBytes = new byte[length];
            var offset = 0;
            while (offset < length)
            {
                var read = await stream.ReadAsync(bodyBytes.AsMemory(offset, length - offset)).ConfigureAwait(false);
                if (read == 0)
                {
                    throw new IOException("connection closed while reading the body");
                }
                offset += read;
            }
            body = Encoding.UTF8.GetString(bodyBytes);
        }
        return new RecordedRequest(method, path, headers, body);
    }

    private static async Task WriteResponseAsync(NetworkStream stream, RawResponse response)
    {
        var builder = new StringBuilder();
        builder.Append("HTTP/1.1 ").Append(response.Status).Append(' ').Append(Reason(response.Status)).Append("\r\n");
        builder.Append("Content-Type: ").Append(response.ContentType).Append("\r\n");
        var bytes = Encoding.UTF8.GetBytes(response.Body);
        builder.Append("Content-Length: ").Append(bytes.Length).Append("\r\n");
        if (response.Headers != null)
        {
            foreach (var (key, value) in response.Headers)
            {
                builder.Append(key).Append(": ").Append(value).Append("\r\n");
            }
        }
        builder.Append("\r\n");
        var head = Encoding.ASCII.GetBytes(builder.ToString());
        await stream.WriteAsync(head).ConfigureAwait(false);
        await stream.WriteAsync(bytes).ConfigureAwait(false);
        await stream.FlushAsync().ConfigureAwait(false);
    }

    private static string Reason(int status) => status switch
    {
        200 => "OK",
        202 => "Accepted",
        307 => "Temporary Redirect",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        _ => "Status",
    };

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        _stop.Cancel();
        try
        {
            _listener.Stop();
        }
        catch (SocketException)
        {
            // already stopped
        }
        lock (_sync)
        {
            foreach (var client in _clients)
            {
                try
                {
                    client.Dispose();
                }
                catch (SocketException)
                {
                    // already closed
                }
            }
            _clients.Clear();
        }
        try
        {
            _acceptLoop.Wait(TimeSpan.FromSeconds(5));
        }
        catch (AggregateException)
        {
            // shutdown races are fine
        }
        _stop.Dispose();
    }
}
