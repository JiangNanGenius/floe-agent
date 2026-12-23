// SPDX-License-Identifier: MPL-2.0
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.Extensions.Logging;
using System.Net;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Floe.Windows;

internal sealed class WebError(int status, string message) : Exception(message)
{
    internal int Status => status;
}

// An activation owns exactly one loopback listener and a short-lived browser
// session. Only the UI dispatcher can exchange tickets or touch the runtime.
internal sealed class LocalWeb(Runtime runtime) : IAsyncDisposable
{
    private WebApplication? server;
    private string? ticket, token;
    private DateTimeOffset ticketExpiry, tokenExpiry;
    internal WebTasks Tasks { get; } = new(runtime);
    internal string Origin { get; private set; } = "";
    internal bool Enabled => server != null && Origin.Length != 0;

    private static string Secret() => Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));

    internal string NewTicket()
    {
        if (!Enabled) throw new InvalidOperationException();
        ticketExpiry = DateTimeOffset.UtcNow.AddMinutes(2);
        return ticket = Secret();
    }

    private static readonly Dictionary<string, (string File, string Mime)> Assets = new(StringComparer.Ordinal)
    {
        ["/"] = ("index.html", "text/html; charset=utf-8"),
        ["/index.html"] = ("index.html", "text/html; charset=utf-8"),
        ["/app.js"] = ("app.js", "text/javascript; charset=utf-8"),
        ["/app.css"] = ("app.css", "text/css; charset=utf-8"),
        ["/brand.png"] = ("brand.png", "image/png")
    };

    internal async Task Start()
    {
        if (server != null) throw new InvalidOperationException();
        var builder = WebApplication.CreateEmptyBuilder(new WebApplicationOptions
        {
            ApplicationName = typeof(LocalWeb).Assembly.GetName().Name, ContentRootPath = AppContext.BaseDirectory
        });
        builder.Logging.ClearProviders();
        builder.WebHost.UseKestrelCore().ConfigureKestrel(k =>
        {
            k.AddServerHeader = false;
            k.Limits.MaxRequestHeadersTotalSize = 12 * 1024;
            k.Limits.MaxRequestLineSize = 1024;
            k.Limits.MaxRequestBodySize = 32768;
            k.Limits.MaxConcurrentConnections = 24;
            k.Limits.RequestHeadersTimeout = TimeSpan.FromSeconds(8);
            k.Limits.KeepAliveTimeout = TimeSpan.FromSeconds(15);
            k.Listen(IPAddress.Loopback, 0, o => o.Protocols = HttpProtocols.Http1);
        });
        var app = builder.Build();
        server = app;
        app.Run(Handle);
        try
        {
            await app.StartAsync();
            var address = new Uri(app.Urls.Single());
            if (address.Host != "127.0.0.1" || address.Port <= 0) throw new InvalidOperationException();
            Origin = address.GetLeftPart(UriPartial.Authority);
        }
        catch { await DisposeAsync(); throw; }
    }

    private static async Task<JsonObject> Body(HttpRequest req)
    {
        if (req.ContentLength is null or <= 0 or > 32768) throw new WebError(413, "Invalid request size");
        if (!System.Net.Http.Headers.MediaTypeHeaderValue.TryParse(req.ContentType, out var type) ||
            !string.Equals(type.MediaType, "application/json", StringComparison.OrdinalIgnoreCase) ||
            type.CharSet is { } charset && !charset.Equals("utf-8", StringComparison.OrdinalIgnoreCase))
            throw new WebError(415, "Expected JSON");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(req.HttpContext.RequestAborted);
        deadline.CancelAfter(TimeSpan.FromSeconds(8));
        var json = await JsonNode.ParseAsync(req.Body, documentOptions: new() { MaxDepth = 4, AllowDuplicateProperties = false },
            cancellationToken: deadline.Token);
        return json as JsonObject ?? throw new WebError(400, "Invalid request");
    }

    private async Task Handle(HttpContext ctx)
    {
        var req = ctx.Request;
        var headers = ctx.Response.Headers;
        headers.CacheControl = "no-store";
        headers["Content-Security-Policy"] = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'";
        headers["Referrer-Policy"] = "no-referrer";
        headers["X-Content-Type-Options"] = "nosniff";
        headers["Cross-Origin-Resource-Policy"] = "same-origin";
        headers["X-Frame-Options"] = "DENY";
        try
        {
            var origin = Origin;
            if (origin.Length == 0 || !IPAddress.Loopback.Equals(ctx.Connection.RemoteIpAddress) ||
                "http://" + req.Headers.Host.ToString() != origin ||
                req.Headers.ContainsKey("Origin") && req.Headers.Origin.ToString() != origin)
                throw new WebError(403, "Access denied");
            var path = ctx.Features.Get<IHttpRequestFeature>()!.RawTarget;
            if (req.Method == "GET" && Assets.TryGetValue(path, out var asset))
            {
                using var stream = typeof(LocalWeb).Assembly.GetManifestResourceStream("FloeWebUI." + asset.File)
                    ?? throw new WebError(404, "Unavailable");
                ctx.Response.ContentType = asset.Mime;
                ctx.Response.ContentLength = stream.Length;
                await stream.CopyToAsync(ctx.Response.Body, ctx.RequestAborted);
                return;
            }
            if (!path.StartsWith("/api/", StringComparison.Ordinal)) throw new WebError(404, "Not found");
            if (req.Method is not ("GET" or "POST")) throw new WebError(405, "Unsupported method");
            var body = req.Method == "POST" ? await Body(req) : null;
            var auth = req.Headers.Authorization.ToString();
            object Dispatch()
            {
                if (!Enabled || runtime.Web != this || ctx.RequestAborted.IsCancellationRequested)
                    throw new WebError(401, "Pair again");
                if (path == "/api/pair" && body != null)
                {
                    if (ticket == null || DateTimeOffset.UtcNow >= ticketExpiry ||
                        body.Count != 1 || body["ticket"] is not JsonValue v || !v.TryGetValue<string>(out var value) || value != ticket)
                        throw new WebError(401, "Pair again");
                    ticket = null;
                    tokenExpiry = DateTimeOffset.UtcNow.AddMinutes(30);
                    token = Secret();
                    return new { token };
                }
                if (token == null || DateTimeOffset.UtcNow >= tokenExpiry || auth != "Bearer " + token)
                    throw new WebError(401, "Pair again");
                return Tasks.Request(path, body);
            }
            var result = await Dispatcher.UIThread.InvokeAsync(Dispatch);
            await ctx.Response.WriteAsJsonAsync(result, ctx.RequestAborted);
        }
        catch (Exception ex) when (!ctx.Response.HasStarted && !ctx.RequestAborted.IsCancellationRequested)
        {
            var failure = ex as WebError ?? (ex is JsonException or Microsoft.AspNetCore.Http.BadHttpRequestException or OperationCanceledException ?
                new WebError(400, "Invalid request") : new WebError(500, "Request failed"));
            ctx.Response.StatusCode = failure.Status;
            if (failure.Status == 413) headers.Connection = "close";
            await ctx.Response.WriteAsJsonAsync(new { error = failure.Message }, ctx.RequestAborted);
        }
    }

    public async ValueTask DisposeAsync()
    {
        Origin = "";
        token = ticket = null;
        if (server is not { } app) return;
        server = null;
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(1));
        try { await app.StopAsync(deadline.Token); }
        finally { await app.DisposeAsync(); }
    }
}
