// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — public web tools.
//
//   web.search        — query a caller-supplied public search endpoint
//                       (args.endpoint); the host stores no credentials and
//                       advertises the tool honestly (execution fails with a
//                       clear error until an endpoint is supplied).
//   web.fetch         — read a public HTTPS page (bounded, redirect- and
//                       SSRF-guarded, readable-text extraction).
//   network.download  — stream a bounded public response into the workspace
//                       atomically (never partial, undoable, overwrite-safe).
//
// No ambient credentials are ever attached: the shared handler sends no
// cookies and no authorization headers, and responses never echo secrets.

using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Floe.Windows.Host;

public sealed partial class WebTools
{
    private static readonly HttpClient Client = CreateClient();
    private static readonly UTF8Encoding RelaxedUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: false);

    private readonly Action<string> _output;
    private readonly BackgroundJobRegistry _jobs;
    private sealed record ResponsePage(string Url, string Format, bool Local, string Header, string Body);
    private ResponsePage? previousPage;

    public WebTools(Action<string> output, BackgroundJobRegistry jobs)
    {
        _output = output;
        _jobs = jobs;
    }

    private static HttpClient CreateClient()
    {
        var handler = new SocketsHttpHandler
        {
            AllowAutoRedirect = false,          // every hop is revalidated by policy
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli,
            UseCookies = false,                 // no ambient credentials
            ConnectTimeout = TimeSpan.FromSeconds(15),
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
        };
        var client = new HttpClient(handler)
        {
            Timeout = System.Threading.Timeout.InfiniteTimeSpan, // per-call CTS bounds it
        };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("FloeWindowsHost/1.0 (+https://www.floe-agent.com)");
        return client;
    }

    // MARK: - web.fetch

    public Task<string> FetchAsync(JsonArgs args, CancellationToken token) =>
        FetchAsync(args, token, allowContinuation: true);

    public async Task<string> FetchAsync(JsonArgs args, CancellationToken token, bool allowContinuation)
    {
        var urlText = args.RequiredString("url");
        if (!Uri.TryCreate(urlText, UriKind.Absolute, out var url))
        {
            throw HostToolException.Validation("url must be a valid absolute URL");
        }
        var localNetwork = args.OptionalBool("localNetwork");
        var format = (args.OptionalString("format") ?? "text").Trim().ToLowerInvariant();
        if (format is not ("text" or "markdown" or "html" or "json"))
        {
            throw HostToolException.Validation("format must be text, markdown, html or json");
        }
        var explicitLimit = args.OptionalInt("maxCharacters");
        var maxCharacters = explicitLimit ?? FloeLimits.DefaultFetchCharacters;
        if (maxCharacters < FloeLimits.MinFetchCharacters || maxCharacters > FloeLimits.MaxFetchCharacters)
        {
            throw HostToolException.Validation(
                $"maxCharacters must be between {FloeLimits.MinFetchCharacters} and {FloeLimits.MaxFetchCharacters}");
        }
        token.ThrowIfCancellationRequested();
        var startCharacter = args.OptionalInt("startCharacter") ?? 0;
        if (startCharacter != 0)
        {
            var previous = previousPage;
            if (!allowContinuation || previous == null || previous.Url != urlText || previous.Format != format || previous.Local != localNetwork)
                throw HostToolException.Validation("Previous response unavailable. No network request was repeated.");
            return Page(previous, startCharacter, maxCharacters);
        }
        previousPage = null;
        var timeoutSeconds = Math.Clamp(args.OptionalDouble("timeout") ?? 30, 1, 120);

        using var cts = CancellationTokenSource.CreateLinkedTokenSource(token);
        cts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));

        var (status, finalUrl, contentType, bytes) = await GetBoundedAsync(url, localNetwork, cts.Token).ConfigureAwait(false);

        return FormatResponse(urlText, format, localNetwork, explicitLimit, allowContinuation,
            status, finalUrl, contentType, bytes);
    }

    private string FormatResponse(string urlText, string format, bool localNetwork, int? explicitLimit,
        bool allowContinuation, int status, string finalUrl, string contentType, byte[] bytes)
    {
        string source;
        try { source = new UTF8Encoding(false, true).GetString(bytes); }
        catch (DecoderFallbackException)
        {
            throw HostToolException.Validation("Invalid UTF-8 response. No readable copy retained. Do not repeat automatically.");
        }
        string body;
        switch (format)
        {
            case "html":
            case "json":
                body = source;
                break;
            case "markdown":
                body = HtmlToMarkdown(source);
                break;
            default:
                body = HtmlToText(source);
                break;
        }

        var header = string.Create(System.Globalization.CultureInfo.InvariantCulture,
            $"status={status} finalURL={finalUrl} contentType={contentType} bytes={bytes.Length} format={format}");
        if (Encoding.UTF8.GetByteCount(body) > FloeLimits.MaxFetchBytes)
            throw new HostToolException(HostErrorCode.TooLarge, "Converted response exceeds the capture limit. No copy retained.");
        var responsePage = new ResponsePage(urlText, format, localNetwork, header, body);
        int limit = explicitLimit ?? body.Length;
        if (!allowContinuation)
        {
            // Temporary chat has no paging store. Keep notices ahead of the untrusted page.
            var notice = status == (int)HttpStatusCode.PartialContent
                ? "[服务器只返回了部分内容。The server returned only part of the page.]\n" : "";
            if (body.Length > limit)
            {
                int end = char.IsLowSurrogate(body[limit]) ? limit - 1 : limit;
                return notice + "[仅保留开头，无法续读。Preview only. No retained copy for paging.]\n"
                    + header + "\n" + body[..end];
            }
            return notice + Page(responsePage, 0, limit);
        }
        if (body.Length > limit) previousPage = responsePage;
        return Page(responsePage, 0, limit);
    }

    private static string Page(ResponsePage source, int start, int limit)
    {
        var body = source.Body;
        if (start < 0 || start > body.Length || (start < body.Length && char.IsLowSurrogate(body[start])))
            throw HostToolException.Validation("Invalid response offset. Use the returned nextOffset.");
        var end = Math.Min(start + limit, body.Length);
        if (end < body.Length && char.IsLowSurrogate(body[end])) end--;
        var next = end < body.Length ? end.ToString(System.Globalization.CultureInfo.InvariantCulture) : "none";
        return $"{source.Header} startCharacter={start} nextOffset={next}\n" + body[start..end];
    }

    /// <summary>GET with manual, policy-revalidated redirect handling and a hard byte cap.</summary>
    private async Task<(int Status, string FinalUrl, string ContentType, byte[] Bytes)> GetBoundedAsync(
        Uri url, bool localNetwork, CancellationToken token)
    {
        var current = url;
        for (var hop = 0; ; hop++)
        {
            token.ThrowIfCancellationRequested();
            if (hop >= FloeLimits.MaxRedirectHops)
            {
                throw new HostToolException(HostErrorCode.NetworkBlocked,
                    $"more than {FloeLimits.MaxRedirectHops} redirects; refusing");
            }
            await NetworkPolicy.ValidatePublicTargetAsync(current, localNetwork, token).ConfigureAwait(false);

            using var request = new HttpRequestMessage(HttpMethod.Get, current);
            using var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
            if (response.StatusCode is HttpStatusCode.MovedPermanently or HttpStatusCode.Redirect
                or HttpStatusCode.RedirectMethod or HttpStatusCode.TemporaryRedirect
                or HttpStatusCode.PermanentRedirect)
            {
                var location = response.Headers.Location
                    ?? throw new HostToolException(HostErrorCode.NetworkBlocked,
                        $"redirect from {current.GetLeftPart(UriPartial.Authority)} has no Location header");
                if (!Uri.TryCreate(current, location, out var next))
                {
                    throw new HostToolException(HostErrorCode.NetworkBlocked, "redirect Location is not a valid URL");
                }
                current = next;
                continue;
            }

            var bytes = await ReadCappedAsync(response, FloeLimits.MaxFetchBytes, token).ConfigureAwait(false);
            var contentType = response.Content.Headers.ContentType?.MediaType ?? "application/octet-stream";
            return ((int)response.StatusCode, current.ToString(), contentType, bytes);
        }
    }

    internal static async Task<byte[]> ReadCappedAsync(HttpResponseMessage response, long cap, CancellationToken token)
    {
        var stream = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        var buffer = new byte[81920];
        var total = 0L;
        using var memory = new MemoryStream();
        while (true)
        {
            var read = await stream.ReadAsync(buffer.AsMemory(0, buffer.Length), token).ConfigureAwait(false);
            if (read == 0)
            {
                break;
            }
            total += read;
            if (total > cap)
            {
                throw new HostToolException(HostErrorCode.TooLarge,
                    $"response exceeds the {cap}-byte limit");
            }
            memory.Write(buffer, 0, read);
        }
        if (response.Content.Headers.ContentEncoding.Count == 0 &&
            response.Content.Headers.ContentLength is long expected && total != expected)
            throw new HostToolException(HostErrorCode.ExternalFailure,
                "Incomplete response. No verified copy retained. Do not repeat automatically.");
        return memory.ToArray();
    }

    // MARK: - web.search

    public async Task<string> SearchAsync(JsonArgs args, CancellationToken token)
    {
        var query = args.RequiredString("query");
        if (string.IsNullOrWhiteSpace(query))
        {
            throw HostToolException.Validation("query must not be empty");
        }
        var maxResults = Math.Clamp(args.OptionalInt("maxResults") ?? FloeLimits.DefaultSearchResults, 1, FloeLimits.MaxSearchResults);
        var endpoint = args.OptionalString("endpoint");
        var timeoutSeconds = Math.Clamp(args.OptionalDouble("timeout") ?? 30, 1, 120);
        if (endpoint == null)
        {
            throw HostToolException.Validation(
                "web.search requires args.endpoint (a public HTTPS search API URL returning JSON results); this host stores no provider credentials");
        }
        if (!Uri.TryCreate(endpoint, UriKind.Absolute, out var endpointUri) || endpointUri.Scheme != Uri.UriSchemeHttps)
        {
            throw HostToolException.Validation("endpoint must be an absolute HTTPS URL");
        }

        var builder = new UriBuilder(endpointUri);
        var queryParts = new List<string>();
        if (!string.IsNullOrEmpty(endpointUri.Query))
        {
            queryParts.Add(endpointUri.Query.TrimStart('?'));
        }
        queryParts.Add("q=" + Uri.EscapeDataString(query));
        queryParts.Add("count=" + maxResults.ToString(System.Globalization.CultureInfo.InvariantCulture));
        if (args.OptionalDouble("recencyDays") is { } recency)
        {
            queryParts.Add("recencyDays=" + ((int)recency).ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        if (!string.IsNullOrEmpty(args.OptionalString("domains")))
        {
            queryParts.Add("domains=" + Uri.EscapeDataString(args.OptionalString("domains")!));
        }
        if (!string.IsNullOrEmpty(args.OptionalString("excludeDomains")))
        {
            queryParts.Add("excludeDomains=" + Uri.EscapeDataString(args.OptionalString("excludeDomains")!));
        }
        builder.Query = string.Join("&", queryParts);

        using var cts = CancellationTokenSource.CreateLinkedTokenSource(token);
        cts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));

        var searchUrl = builder.Uri;
        await NetworkPolicy.ValidatePublicTargetAsync(searchUrl, allowLocal: false, cts.Token).ConfigureAwait(false);
        var (status, _, _, bytes) = await GetBoundedAsync(searchUrl, localNetwork: false, cts.Token).ConfigureAwait(false);
        if (status < 200 || status >= 300)
        {
            throw new HostToolException(HostErrorCode.ExternalFailure,
                $"search endpoint returned HTTP {status}");
        }

        JsonNode? root;
        try
        {
            root = JsonNode.Parse(RelaxedUtf8.GetString(bytes));
        }
        catch (System.Text.Json.JsonException ex)
        {
            throw new HostToolException(HostErrorCode.ExternalFailure,
                $"search endpoint did not return valid JSON: {ex.Message}");
        }
        var items = FindResultArray(root);
        var results = new List<(string Title, string Url, string Snippet)>();
        if (items != null)
        {
            foreach (var item in items)
            {
                if (results.Count >= maxResults)
                {
                    break;
                }
                if (item is not JsonObject entry)
                {
                    continue;
                }
                var title = entry.TryGetPropertyValue("title", out var t) ? t?.GetValue<string>() ?? string.Empty : string.Empty;
                var link = entry.TryGetPropertyValue("url", out var u) ? u?.GetValue<string>() ?? string.Empty
                    : entry.TryGetPropertyValue("link", out var l) ? l?.GetValue<string>() ?? string.Empty : string.Empty;
                var snippet = entry.TryGetPropertyValue("snippet", out var s) ? s?.GetValue<string>() ?? string.Empty
                    : entry.TryGetPropertyValue("description", out var d) ? d?.GetValue<string>() ?? string.Empty : string.Empty;
                if (string.IsNullOrEmpty(link))
                {
                    continue;
                }
                if (!Uri.TryCreate(link, UriKind.Absolute, out var resultUri)
                    || resultUri.Scheme != Uri.UriSchemeHttps)
                {
                    continue;
                }
                results.Add((title, link, snippet ?? string.Empty));
            }
        }

        var output = new StringBuilder();
        output.Append("query=").Append(query)
            .Append(" hits=").Append(results.Count)
            .Append(" endpoint=").Append(searchUrl.Host);
        foreach (var (title, link, snippet) in results)
        {
            output.Append("\n\n").Append(title).Append('\n').Append(link);
            if (!string.IsNullOrEmpty(snippet))
            {
                output.Append('\n').Append(snippet);
            }
        }
        return output.ToString();
    }

    private static JsonArray? FindResultArray(JsonNode? root)
    {
        switch (root)
        {
            case JsonArray array:
                return array;
            case JsonObject obj:
                foreach (var key in new[] { "results", "items", "web" })
                {
                    if (obj.TryGetPropertyValue(key, out var value))
                    {
                        if (value is JsonArray found)
                        {
                            return found;
                        }
                        if (value is JsonObject nested && nested.TryGetPropertyValue("results", out var inner)
                            && inner is JsonArray innerArray)
                        {
                            return innerArray;
                        }
                    }
                }
                return null;
            default:
                return null;
        }
    }

    // MARK: - network.download

    public async Task<string> DownloadAsync(WorkspaceGuard guard, UndoLog undo, JsonArgs args, CancellationToken token)
    {
        if (args.OptionalBool("background"))
        {
            return StartBackgroundDownload(guard, undo, args, token);
        }
        return await DownloadCoreAsync(guard, undo, args, token).ConfigureAwait(false);
    }

    private string StartBackgroundDownload(WorkspaceGuard guard, UndoLog undo, JsonArgs args, CancellationToken token)
    {
        var job = BackgroundJob.ForWorkload(_jobs.NextId(), new CancellationTokenSource(),
            FloeLimits.MaxBackgroundOutputBytes, "download");
        _jobs.Add(job);
        using var registration = token.Register(static state => ((CancellationTokenSource)state!).Cancel(), job.WorkCts);
        _ = Task.Run(async () =>
        {
            try
            {
                var result = await DownloadCoreAsync(guard, undo, args, job.WorkCts!.Token).ConfigureAwait(false);
                job.Capture.Append("stdout", result);
                job.MarkCompleted();
            }
            catch (OperationCanceledException) when (job.Cancelled || job.WorkCts!.IsCancellationRequested)
            {
                job.MarkFailed("cancelled");
            }
            catch (Exception ex)
            {
                job.MarkFailed(ex.Message);
            }
        });
        return $"jobID={job.Id} status=started kind=download startedUtc={job.StartedUtc:o}";
    }

    private async Task<string> DownloadCoreAsync(WorkspaceGuard guard, UndoLog undo, JsonArgs args, CancellationToken token)
    {
        var urlText = args.RequiredString("url");
        var destination = args.RequiredString("destination");
        if (!Uri.TryCreate(urlText, UriKind.Absolute, out var url))
        {
            throw HostToolException.Validation("url must be a valid absolute URL");
        }
        var localNetwork = args.OptionalBool("localNetwork");
        var overwrite = args.OptionalBool("overwrite");
        var maxBytes = Math.Clamp(
            (long)(args.OptionalDouble("maxBytes") ?? FloeLimits.DefaultDownloadBytes),
            1, FloeLimits.MaxDownloadBytes);
        var timeoutSeconds = Math.Clamp(args.OptionalDouble("timeout") ?? 60, 1, 120);

        var full = guard.Resolve(destination, allowMissingLeaf: true);
        var relativeDisplay = guard.DisplayRelative(full);
        byte[]? before = null;
        if (File.Exists(full))
        {
            if (!overwrite)
            {
                throw new HostToolException(HostErrorCode.AlreadyExists,
                    $"destination already exists: {destination}. Pass overwrite=true only after the user confirms replacing it");
            }
            before = File.ReadAllBytes(full);
        }

        using var cts = CancellationTokenSource.CreateLinkedTokenSource(token);
        cts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));

        var payload = await GetBoundedAsync(url, localNetwork, cts.Token).ConfigureAwait(false);
        var bytes = payload.Bytes;
        if (bytes.Length > maxBytes)
        {
            throw new HostToolException(HostErrorCode.TooLarge,
                $"download exceeds the {maxBytes}-byte cap (Content-Length or stream)");
        }

        guard.EnsureChainCheckForCommit(full);
        var directory = Path.GetDirectoryName(full)!;
        Directory.CreateDirectory(directory);
        var temp = Path.Combine(directory, ".floe-download-" + Guid.NewGuid().ToString("N") + ".tmp");
        try
        {
            await File.WriteAllBytesAsync(temp, bytes, cts.Token).ConfigureAwait(false);
            File.Move(temp, full, overwrite: true);
        }
        catch (IOException ex)
        {
            throw new HostToolException(HostErrorCode.Conflict,
                $"cannot write destination (it may be in use): {full}: {ex.Message}");
        }
        finally
        {
            TryDelete(temp);
        }

        undo.Push(relativeDisplay, "download", before, bytes);
        _output($"downloaded={relativeDisplay} bytes={bytes.Length} sha256={Utf8Text.Sha256Hex(bytes)}");
        return $"downloaded={relativeDisplay} bytes={bytes.Length} sha256={Utf8Text.Sha256Hex(bytes)} status={payload.Status} finalURL={payload.FinalUrl} contentType={payload.ContentType}";
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch (IOException)
        {
            // best effort
        }
    }

    // MARK: - Readable extraction

    internal static string HtmlToText(string html)
    {
        var withoutBlocks = ScriptStyleRegex().Replace(html, " ");
        var withoutTags = TagRegex().Replace(withoutBlocks, "\n");
        var decoded = DecodeEntities(withoutTags);
        return CollapseBlankLines(decoded).Trim();
    }

    internal static string HtmlToMarkdown(string html)
    {
        var text = html;
        text = PreRegex().Replace(text, "\n```\n$1\n```\n");
        text = HeadingRegex().Replace(text, static m =>
        {
            var level = m.Groups[1].Value.Length;
            return "\n" + new string('#', level) + " " + m.Groups[2].Value.Trim() + "\n";
        });
        text = ListItemRegex().Replace(text, "\n- $1");
        text = AnchorRegex().Replace(text, static m => $"[{m.Groups[2].Value.Trim()}]({m.Groups[1].Value.Trim()})");
        text = BreakRegex().Replace(text, "\n");
        text = ParagraphRegex().Replace(text, "\n\n");
        return CollapseBlankLines(DecodeEntities(TagRegex().Replace(text, " "))).Trim();
    }

    private static string DecodeEntities(string text)
    {
        return text
            .Replace("&amp;", "&", StringComparison.Ordinal)
            .Replace("&lt;", "<", StringComparison.Ordinal)
            .Replace("&gt;", ">", StringComparison.Ordinal)
            .Replace("&quot;", "\"", StringComparison.Ordinal)
            .Replace("&#39;", "'", StringComparison.Ordinal)
            .Replace("&#x27;", "'", StringComparison.Ordinal)
            .Replace("&nbsp;", " ", StringComparison.Ordinal)
            .Replace("&#xA0;", " ", StringComparison.OrdinalIgnoreCase);
    }

    private static string CollapseBlankLines(string text)
    {
        return BlankLineRegex().Replace(text, "\n\n");
    }

    [GeneratedRegex("<(script|style|noscript)[^>]*>.*?</\\1>", RegexOptions.IgnoreCase | RegexOptions.Singleline, matchTimeoutMilliseconds: 2000)]
    private static partial Regex ScriptStyleRegex();

    [GeneratedRegex("<[^>]+>", RegexOptions.None, matchTimeoutMilliseconds: 2000)]
    private static partial Regex TagRegex();

    [GeneratedRegex("<h([1-6])[^>]*>(.*?)</h\\1>", RegexOptions.IgnoreCase | RegexOptions.Singleline, matchTimeoutMilliseconds: 2000)]
    private static partial Regex HeadingRegex();

    [GeneratedRegex("<li[^>]*>(.*?)</li>", RegexOptions.IgnoreCase | RegexOptions.Singleline, matchTimeoutMilliseconds: 2000)]
    private static partial Regex ListItemRegex();

    [GeneratedRegex("<a\\s+[^>]*href=[\"']([^\"']+)[\"'][^>]*>(.*?)</a>", RegexOptions.IgnoreCase | RegexOptions.Singleline, matchTimeoutMilliseconds: 2000)]
    private static partial Regex AnchorRegex();

    [GeneratedRegex("<br\\s*/?>", RegexOptions.IgnoreCase, matchTimeoutMilliseconds: 2000)]
    private static partial Regex BreakRegex();

    [GeneratedRegex("</p>|</div>|</section>|</article>|</tr>|</table>|</ul>|</ol>", RegexOptions.IgnoreCase, matchTimeoutMilliseconds: 2000)]
    private static partial Regex ParagraphRegex();

    [GeneratedRegex("<pre[^>]*>(.*?)</pre>", RegexOptions.IgnoreCase | RegexOptions.Singleline, matchTimeoutMilliseconds: 2000)]
    private static partial Regex PreRegex();

    [GeneratedRegex("\\n[ \\t]*\\n[ \\t\\n]*", RegexOptions.None, matchTimeoutMilliseconds: 2000)]
    private static partial Regex BlankLineRegex();
}
