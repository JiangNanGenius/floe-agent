using System.Diagnostics;
using System.Net;
using System.Text.Json;
using System.Security.Cryptography;

namespace Floe.Windows.Updates;

/// <summary>
/// Downloads feed envelopes and release payloads with strict transport rules:
/// https-only, at most <see cref="UpdateOptions.MaxRedirects"/> redirects,
/// hosts restricted to the GitHub/GitHubusercontent fleet (or loopback when
/// the explicit testing switch is on), exact size and SHA-256 enforcement.
/// </summary>
public sealed class UpdateDownloader
{
    private static readonly HashSet<string> AllowedHosts = new(StringComparer.OrdinalIgnoreCase)
    {
        "github.com",
        "api.github.com",
        "raw.githubusercontent.com",
        "objects.githubusercontent.com",
        "media.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "codeload.github.com",
    };

    private const string Api = "https://api.github.com/repos/JiangNanGenius/floe-agent";
    private readonly UpdateOptions _options;
    private readonly Func<HttpMessageHandler> _createHandler = CreateHandler;
    internal UpdateDownloader(UpdateOptions options, Func<HttpMessageHandler> create) : this(options)
    {
        _createHandler = create;
    }
    private static bool TransportFailure(Exception failure, CancellationToken token) =>
        !token.IsCancellationRequested && failure switch
        {
            OperationCanceledException => true,
            HttpRequestException e when e.StatusCode.HasValue =>
                e.StatusCode is HttpStatusCode.NotFound or HttpStatusCode.RequestTimeout or HttpStatusCode.TooManyRequests ||
                (int)e.StatusCode >= 500,
            HttpRequestException e => e.HttpRequestError is HttpRequestError.ConnectionError or
                HttpRequestError.NameResolutionError or HttpRequestError.ResponseEnded or HttpRequestError.HttpProtocolError or HttpRequestError.Unknown,
            HttpIOException e => e.HttpRequestError == HttpRequestError.ResponseEnded,
            _ => false
        };

    public UpdateDownloader(UpdateOptions options)
    {
        _options = options;
    }

    public async Task<string> DownloadFeedAsync(CancellationToken token)
    {
        byte[] bytes;
        try
        {
            bytes = await DownloadAsync(new Uri(_options.FeedUrl), null, null, token);
        }
        catch (Exception e) when (_options.FeedUrl == UpdateConstants.DefaultFeedUrl && TransportFailure(e, token))
        {
            // Resolve the same path on the same repository through GitHub's
            // contents endpoint. Both callers verify the signed envelope.
            bytes = await DownloadAsync(new Uri(Api + "/contents/FloeWindows/feed/preview.json?ref=main"), null, null, token);
        }
        return System.Text.Encoding.UTF8.GetString(bytes);
    }

    /// <summary>
    /// Downloads an artifact to a fresh temp file next to destinationDirectory
    /// and returns the verified path. Throws PayloadIntegrityException on any
    /// size or hash mismatch.
    /// </summary>
    public async Task<string> DownloadArtifactAsync(FeedArtifact artifact, string destinationDirectory, CancellationToken token)
    {
        Directory.CreateDirectory(destinationDirectory);
        var tempPath = Path.Combine(destinationDirectory, artifact.Name + ".part-" + Guid.NewGuid().ToString("N"));
        try
        {
            try
            {
                await DownloadToFileAsync(new Uri(artifact.Url), artifact.Size, artifact.Sha256, tempPath, token);
            }
            catch (Exception e) when (_options.FeedUrl == UpdateConstants.DefaultFeedUrl && TransportFailure(e, token))
            {
                File.Delete(tempPath);
                var url = await AlternateAsset(artifact, token);
                await DownloadToFileAsync(url, artifact.Size, artifact.Sha256, tempPath, token);
            }
            return tempPath;
        }
        catch
        {
            TryDelete(tempPath);
            throw;
        }
    }

    private async Task<Uri> AlternateAsset(FeedArtifact artifact, CancellationToken token)
    {
        // The signed URL binds the repository, immutable tag and filename.
        // Only a numeric asset ID may come from unsigned API metadata.
        const string prefix = UpdateConstants.ReleaseAssetBase + "/";
        if (!artifact.Url.StartsWith(prefix, StringComparison.Ordinal)) throw new PayloadIntegrityException("Unapproved release path");
        var parts = artifact.Url[prefix.Length..].Split('/');
        if (parts.Length != 2 || parts[1] != artifact.Name ||
            !System.Text.RegularExpressions.Regex.IsMatch(parts[0], @"\Afloe-windows-v[0-9]+\.[0-9]+\.[0-9]+(?:-preview\.[0-9]+)?\z"))
            throw new PayloadIntegrityException("Unexpected Windows tag or asset");
        var bytes = await DownloadAsync(new Uri(Api + "/releases/tags/" + parts[0]), null, null, token);
        using var doc = JsonDocument.Parse(bytes);
        var release = doc.RootElement;
        if (release.GetProperty("tag_name").GetString() != parts[0] || release.GetProperty("draft").GetBoolean() ||
            release.GetProperty("prerelease").GetBoolean() != parts[0].Contains("-preview.", StringComparison.Ordinal)) throw new PayloadIntegrityException("Release mismatch");
        var asset = release.GetProperty("assets").EnumerateArray().Single(a => a.GetProperty("name").GetString() == artifact.Name);
        var id = asset.GetProperty("id").GetInt64();
        if (id <= 0 || asset.GetProperty("browser_download_url").GetString() != artifact.Url ||
            asset.GetProperty("size").GetInt64() != artifact.Size || asset.GetProperty("digest").GetString() != "sha256:" + artifact.Sha256)
            throw new PayloadIntegrityException("Release metadata does not match the signed feed");
        return new Uri(Api + "/releases/assets/" + id.ToString(System.Globalization.CultureInfo.InvariantCulture));
    }

    private async Task<byte[]> DownloadAsync(Uri uri, long? expectedSize, string? expectedSha256, CancellationToken token)
    {
        using var handler = _createHandler();
        using var client = new HttpClient(handler) { Timeout = _options.HttpTimeout };
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(_options.HttpTimeout);
        token = timeout.Token;
        using var response = await ResolveRedirectsAsync(client, uri, token);
        response.EnsureSuccessStatusCode();
        await using var stream = await response.Content.ReadAsStreamAsync(token);
        using var memory = new MemoryStream();
        await CopyAndHashAsync(stream, memory, expectedSize, expectedSha256, null, token);
        return memory.ToArray();
    }

    private async Task DownloadToFileAsync(Uri uri, long expectedSize, string expectedSha256, string destinationPath, CancellationToken token)
    {
        using var handler = _createHandler();
        using var client = new HttpClient(handler) { Timeout = _options.HttpTimeout };
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(_options.HttpTimeout);
        token = timeout.Token;
        using var response = await ResolveRedirectsAsync(client, uri, token);
        response.EnsureSuccessStatusCode();

        if (response.Content.Headers.ContentLength is { } contentLength && contentLength != expectedSize)
        {
            throw new PayloadIntegrityException(
                $"Server announced {contentLength} bytes but the signed manifest requires {expectedSize}.");
        }

        await using var stream = await response.Content.ReadAsStreamAsync(token);
        await using (var file = new FileStream(destinationPath, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            await CopyAndHashAsync(stream, file, expectedSize, expectedSha256, _options.DownloadProgress, token);

        // Revalidate the staged bytes on disk: size plus digest of exactly what
        // was written, before any later step trusts the file.
        var stagedInfo = new FileInfo(destinationPath);
        if (stagedInfo.Length != expectedSize)
        {
            throw new PayloadIntegrityException(
                $"Staged file has {stagedInfo.Length} bytes, expected {expectedSize}.");
        }

        var stagedHash = await ComputeSha256Async(destinationPath, token);
        if (!string.Equals(stagedHash, expectedSha256, StringComparison.Ordinal))
        {
            throw new PayloadIntegrityException(
                $"Staged file hash {stagedHash} does not match the signed manifest {expectedSha256}.");
        }
    }

    /// <summary>
    /// Follows redirects manually so every hop can be checked. Refuses http,
    /// refused hosts, relative chains deeper than MaxRedirects and missing
    /// Location headers.
    /// </summary>
    private async Task<HttpResponseMessage> ResolveRedirectsAsync(HttpClient client, Uri uri, CancellationToken token)
    {
        var current = uri;
        for (var hop = 0; ; hop++)
        {
            ValidateTransport(current);
            using var request = new HttpRequestMessage(HttpMethod.Get, current);
            request.Headers.UserAgent.ParseAdd("FloeAgent-Windows/1.0");
            if (current.Host == "api.github.com")
            {
                var path = current.AbsolutePath;
                request.Headers.Accept.ParseAdd(path.Contains("/contents/") ? "application/vnd.github.raw+json" :
                    path.Contains("/releases/assets/") ? "application/octet-stream" : "application/vnd.github+json");
            }
            var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token);
            var status = (int)response.StatusCode;
            if (status is >= 300 and < 400)
            {
                using var redirect = response;
                if (hop >= _options.MaxRedirects)
                {
                    throw new UpdateException("Too many redirects while downloading.");
                }

                var location = response.Headers.Location
                    ?? throw new UpdateException($"Redirect from {current} has no Location header.");
                current = location.IsAbsoluteUri ? location : new Uri(current, location);
                continue;
            }

            return response;
        }
    }

    private void ValidateTransport(Uri uri)
    {
        if (uri.UserInfo.Length == 0 && uri.IsDefaultPort && AllowedHosts.Contains(uri.IdnHost) &&
            string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        // Only the explicit testing switch may relax transport, and only to
        // loopback - never to arbitrary http hosts.
        if (_options.AllowInsecureTransportForTesting
            && string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && IsLoopback(uri))
        {
            return;
        }

        throw new UpdateException($"Refusing transport scheme '{uri.Scheme}' for '{uri}'.");
    }

    private static bool IsLoopback(Uri uri)
    {
        if (uri.IsLoopback)
        {
            return true;
        }

        return uri.Host.Equals("localhost", StringComparison.OrdinalIgnoreCase);
    }

    private async Task CopyAndHashAsync(
        Stream source,
        Stream destination,
        long? expectedSize,
        string? expectedSha256,
        IProgress<long>? progress,
        CancellationToken token)
    {
        using var hasher = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        var buffer = new byte[81920];
        long total = 0;
        int read;
        var sw = Stopwatch.StartNew();
        while ((read = await source.ReadAsync(buffer.AsMemory(0, buffer.Length), token)) > 0)
        {
            total += read;
            if (expectedSize == null && total > 1024 * 1024)
                throw new FeedVerificationException("Feed exceeds 1 MiB.");
            if (expectedSize is { } size && total > size)
            {
                throw new PayloadIntegrityException(
                    $"Download exceeded the signed size of {size} bytes.");
            }

            await destination.WriteAsync(buffer.AsMemory(0, read), token);
            hasher.AppendData(buffer.AsSpan(0, read));
            progress?.Report(total);
            if (sw.Elapsed > _options.HttpTimeout)
            {
                throw new UpdateException("Download stalled and exceeded the HTTP timeout.");
            }
        }

        var hashBytes = hasher.GetHashAndReset();
        if (expectedSize is { } expected && total != expected)
        {
            throw new PayloadIntegrityException(
                $"Downloaded {total} bytes, expected {expected}.");
        }

        if (expectedSha256 is { } hash)
        {
            var actual = Convert.ToHexString(hashBytes).ToLowerInvariant();
            if (!string.Equals(actual, hash, StringComparison.Ordinal))
            {
                throw new PayloadIntegrityException(
                    $"Downloaded hash {actual} does not match the signed manifest {hash}.");
            }
        }
    }

    private static async Task<string> ComputeSha256Async(string path, CancellationToken token)
    {
        using var stream = File.OpenRead(path);
        var hash = await SHA256.HashDataAsync(stream, token);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    private static HttpMessageHandler CreateHandler()
    {
        return new HttpClientHandler
        {
            AllowAutoRedirect = false,
            AutomaticDecompression = DecompressionMethods.All,
        };
    }

    private static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (IOException)
        {
            // best effort cleanup
        }
        catch (UnauthorizedAccessException)
        {
            // best effort cleanup
        }
    }
}
