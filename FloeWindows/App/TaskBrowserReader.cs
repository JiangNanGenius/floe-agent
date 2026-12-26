// SPDX-License-Identifier: MPL-2.0
using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Floe.Windows.Host;

namespace Floe.Windows;

// No HTML surface, ambient cookies, execution context, conversation or workspace.
internal sealed class TaskBrowserReader
{
    internal sealed record Link(string Title, Uri Target);
    internal sealed record Page(string Address, bool Search, string Title, string Text, IReadOnlyList<Link> Links, bool Partial);
    internal enum Failure { Address, Search, Unsupported, Empty, Status }
    internal sealed class ReadFailure(Failure kind, int status = 0) : Exception
    {
        public readonly Failure Kind = kind;
        public readonly int Status = status;
    }

    private readonly WebTools web = new(_ => { }, new BackgroundJobRegistry());

    // Shape checks also apply to displayed links. WebTools enforces public DNS and redirects per hop.
    internal static Uri? PublicUri(string address, Uri? relativeTo = null)
    {
        try { return Normalize(address,relativeTo); }
        catch (Exception ex) when (ex is UriFormatException or ArgumentException) { return null; }
    }

    private static Uri? Normalize(string address, Uri? relativeTo)
    {
        if (address.Length is 0 or > 4096 || address.StartsWith('#') || address.Contains('\\') ||
            address.Any(c => char.IsControl(c) || c is >= '\u202a' and <= '\u202e' or >= '\u2066' and <= '\u2069'))
            return null;
        if (!Uri.TryCreate(relativeTo, address, out var u) || !u.IsAbsoluteUri ||
            u.Scheme != Uri.UriSchemeHttps || u.UserInfo.Length > 0 || u.AbsoluteUri.Length > 4096) return null;
        var host = u.IdnHost.TrimEnd('.').ToLowerInvariant();
        if (IPAddress.TryParse(host, out var ip))
        {
            if (ip.IsIPv4MappedToIPv6 || !NetworkPolicy.IsPublicAddress(ip)) return null;
        }
        else if (!host.Contains('.') || host.EndsWith(".localhost") || host.EndsWith(".local") ||
            host.EndsWith(".internal") || host.EndsWith(".home.arpa")) return null;
        return new UriBuilder(u) { Fragment = "", Host = u.IdnHost }.Uri;
    }

    internal async Task<Page> Read(string input, bool search, string endpoint, string mode, CancellationToken token)
    {
        if (!HostModePolicy.IsOffered(search ? "web.search" : "web.fetch", HostModePolicy.Parse(mode)))
            throw new UnauthorizedAccessException();
        input = input.Trim();
        token.ThrowIfCancellationRequested();
        if (search)
        {
            if (input.Length is 0 or > 512 || input.Any(char.IsControl) || input.Contains("://") ||
                PublicUri(endpoint) is not { } service)
                throw new ReadFailure(Failure.Search);
            var results = await web.SearchAsync(new JsonArgs(new JsonObject {
                ["endpoint"] = service.AbsoluteUri, ["query"] = input, ["maxResults"] = 10
            }), token).ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            return SearchPage(input, results);
        }
        if (!input.Contains(':') && !input.Any(char.IsWhiteSpace)) input = "https://" + input;
        if (PublicUri(input) is not { } target) throw new ReadFailure(Failure.Address);
        var response = await web.FetchAsync(new JsonArgs(new JsonObject {
            ["url"] = target.AbsoluteUri, ["format"] = "html", ["localNetwork"] = false,
            ["maxCharacters"] = FloeLimits.MaxFetchCharacters
        }), token).ConfigureAwait(false);
        return Parse(response, token);
    }

    internal static Page SearchPage(string query, string output)
    {
        // SearchAsync returns a summary line followed by title, URL and optional snippet.
        var links = new List<Link>();
        var parts = output.Split("\n\n", 12, StringSplitOptions.None);
        foreach (var part in parts.Skip(1))
        {
            var row = part.Split('\n', 3);
            if (row.Length < 2 || PublicUri(row[1].Trim()) is not { } url) continue;
            links.Add(new(Caption(row[0]), url));
            if (links.Count == 10) break;
        }
        return new(query, true, query, "", links, false);
    }

    private static string Caption(string value)
    {
        var decoded = WebUtility.HtmlDecode(value[..Math.Min(value.Length, 300)]);
        return string.Join(' ', decoded.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    private static readonly Regex Header = new(
        @"^status=(\d{3}) finalURL=(.+) contentType=(\S+) bytes=\d+ format=html startCharacter=0 nextOffset=(none|\d+)$",
        RegexOptions.NonBacktracking | RegexOptions.CultureInvariant, TimeSpan.FromMilliseconds(250));

    internal static Page Parse(string response, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        int start = response.IndexOf('\n');
        if (start is < 1 or > 8192) throw new InvalidDataException();
        var header = Header.Match(response[..start]);
        if (!header.Success || PublicUri(header.Groups[2].Value) is not { } source) throw new InvalidDataException();
        var status = int.Parse(header.Groups[1].Value);
        if (status is < 200 or >= 300) throw new ReadFailure(Failure.Status, status);
        var type = header.Groups[3].Value.ToLowerInvariant();
        var raw = response[(start + 1)..];
        // nextOffset describes this response, not the completeness of the resource.
        bool partial = status == (int)HttpStatusCode.PartialContent || header.Groups[4].Value != "none";
        if (type is "text/html" or "application/xhtml+xml") return ReadHtml(source, raw, partial, token);
        if (type is not ("text/plain" or "text/markdown" or "application/json" or "text/csv"))
            throw new ReadFailure(Failure.Unsupported);
        if (string.IsNullOrWhiteSpace(raw)) throw new ReadFailure(Failure.Empty);
        return new(source.AbsoluteUri, false, source.IdnHost, raw, [], partial);
    }

    // Extract inert text and explicit destinations. Markup is never interpreted by a browser.
    private static readonly Regex Tokens = new(
        """<!--.*?-->|<(?<end>/?)(?<name>[a-zA-Z0-9]+)\b(?:[^>"']|"[^"]*"|'[^']*')*>|<[^>]*>|[^<]+""",
        RegexOptions.Singleline | RegexOptions.NonBacktracking, TimeSpan.FromSeconds(1));
    private static readonly Regex Href = new(
        """\s+href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'<>]+))""",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.NonBacktracking, TimeSpan.FromMilliseconds(250));
    private static readonly Regex Spaces = new(@"\s+", RegexOptions.NonBacktracking);

    private static Page ReadHtml(Uri source, string raw, bool partial, CancellationToken token)
    {
        var text = new StringBuilder();
        string? hide = null;
        string title = "";
        Uri? anchor = null;
        int labelStart = 0;
        var links = new List<Link>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        for (var match = Tokens.Match(raw); match.Success; match = match.NextMatch())
        {
            token.ThrowIfCancellationRequested();
            string name = match.Groups["name"].Value.ToLowerInvariant();
            bool end = match.Groups["end"].Length != 0;
            if (hide != null)
            {
                if (name == hide && end) hide = null;
                else if (hide == "title" && title.Length == 0 && raw[match.Index] != '<') title = Caption(match.Value);
                continue;
            }
            if (raw[match.Index] != '<')
            {
                var value = Spaces.Replace(WebUtility.HtmlDecode(match.Value), " ");
                if (text.Length == 0 || text[^1] == '\n') value = value.TrimStart();
                text.Append(value);
                continue;
            }
            if (!end && name is "title" or "script" or "style" or "noscript" or "template" or "svg" or "iframe" or "object")
            {
                hide = name;
                continue;
            }
            if (name == "a" && links.Count < 64)
            {
                if (end && anchor != null && seen.Add(anchor.AbsoluteUri))
                    links.Add(new(Caption(text.ToString(labelStart, Math.Min(300, text.Length - labelStart))), anchor));
                if (end && text.Length > 0 && !char.IsWhiteSpace(text[^1])) text.Append(' ');
                anchor = null;
                if (!end && Href.Match(match.Value) is { Success: true } attr)
                {
                    var value = attr.Groups[1].Value + attr.Groups[2].Value + attr.Groups[3].Value;
                    anchor = PublicUri(WebUtility.HtmlDecode(value).Trim(), source);
                    labelStart = text.Length;
                }
            }
            if (name is "p" or "li" or "br" or "div" or "article" or "section" or "tr" or "h1" or "h2" or "h3" or "h4" or "h5" or "h6")
                if (text.Length > 0 && text[^1] != '\n') text.Append('\n');
        }
        var body = text.ToString().Trim();
        if (body.Length == 0 && links.Count == 0) throw new ReadFailure(Failure.Empty);
        return new(source.AbsoluteUri, false, title.Length > 0 ? title : source.IdnHost, body, links, partial);
    }
}
