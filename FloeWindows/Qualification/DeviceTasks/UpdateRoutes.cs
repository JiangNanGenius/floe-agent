// SPDX-License-Identifier: MPL-2.0
using System.Net;
using System.Text;
using System.Security.Cryptography;
using System.Text.Json;
using Floe.Windows.Updates;

static class UpdateRoutes
{
    const string Tag = "floe-windows-v1.0.0-preview.1";
    const string Name = "Floe-Agent-1.0.0-preview.1-win-x64.zip";
    sealed class Handler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage r, CancellationToken token)
        { token.ThrowIfCancellationRequested(); return Task.FromResult(respond(r)); }
    }

    internal static async Task Verify(string path)
    {
        var original = File.ReadAllBytes("FloeWindows/feed/preview.json");
        var options = UpdateOptions.Default;
        byte[] bytes = "synthetic immutable artifact"u8.ToArray();
        var payload = new FeedArtifact
        {
            Name = Name,
            Size = bytes.Length,
            Url = $"{UpdateConstants.ReleaseAssetBase}/{Tag}/{Name}",
            Sha256 = Convert.ToHexStringLower(SHA256.HashData(bytes))
        };
        var tag = Tag;
        string scenario = "normal";
        var hits = new List<string>();
        HttpResponseMessage Respond(HttpRequestMessage r)
        {
            var url = r.RequestUri!;
            hits.Add(url.Host + url.AbsolutePath);
            HttpResponseMessage Ok(byte[] b) => new(HttpStatusCode.OK) { Content = new ByteArrayContent(b) };
            if (url.Host == "raw.githubusercontent.com" || url.Host == "github.com")
            {
                if (scenario == "unsigned") return Ok("{}"u8.ToArray());
                if (scenario == "denied") return new(HttpStatusCode.Forbidden);
                if (scenario == "tamper") return Ok(new byte[bytes.Length]);
                if (scenario == "redirect") return new(HttpStatusCode.Redirect) { Headers = { Location = new Uri("https://invalid.example/") } };
                return new(HttpStatusCode.ServiceUnavailable);
            }
            if (url.Host != "api.github.com") throw new InvalidOperationException();
            if (url.AbsolutePath.Contains("/contents/") && r.Headers.Accept.ToString() == "application/vnd.github.raw+json")
                return Ok(original);
            if (url.AbsolutePath.EndsWith("/releases/tags/" + tag, StringComparison.Ordinal))
                return Ok(JsonSerializer.SerializeToUtf8Bytes(new
                {
                    tag_name = tag,
                    draft = scenario == "draft",
                    prerelease = tag.Contains("-preview.", StringComparison.Ordinal) != (scenario == "wrong-status"),
                    assets = new[]{new{name=payload.Name,id=500,size=bytes.Length,browser_download_url=payload.Url,
                        digest="sha256:"+(scenario=="digest"?"bad":payload.Sha256)}}
                }));
            if (url.AbsolutePath.EndsWith("/releases/assets/500") && r.Headers.Accept.ToString() == "application/octet-stream")
                return Ok(scenario == "second-tamper" ? new byte[bytes.Length] : bytes);
            throw new InvalidOperationException();
        }
        var service = new UpdateDownloader(options, () => new Handler(Respond));
        var feed = await service.DownloadFeedAsync(default);
        var verified = FeedVerifier.VerifyEnvelope(feed, options);
        if (hits.Count != 2 || verified.Arch != "x64" || verified.Channel != "preview") throw new Exception();
        hits.Clear();
        string destination = await service.DownloadArtifactAsync(payload, path, default);
        if (hits.Count != 3 || !File.ReadAllBytes(destination).SequenceEqual(bytes)) throw new Exception();
        File.Delete(destination);
        foreach (var item in new[] { "denied", "tamper", "unsigned", "redirect", "digest", "second-tamper" })
        {
            scenario = item; hits.Clear();
            try
            {
                if (item == "unsigned") FeedVerifier.VerifyEnvelope(await service.DownloadFeedAsync(default), options);
                else await service.DownloadArtifactAsync(payload, path, default);
                throw new Exception("Accepted invalid artifact");
            }
            catch (Exception ex) when (ex is UpdateException or HttpRequestException)
            {
                if (hits.Count != (item == "digest" ? 2 : item == "second-tamper" ? 3 : 1) || Directory.EnumerateFiles(path, "*.part-*").Any())
                    throw new Exception("Incorrect fallback or leaked partial");
            }
        }
        const string old = "1.0.0-preview.8";
        const string stable = "1.0.0";
        var previous = new InstalledInfo
        {
            VersionDirectory = path,
            Manifest = new InstallManifest
            {
                Identity = UpdateConstants.Identity, Channel = "preview", Arch = "x64",
                Version = old, Build = 8, EntryPoint = "FloeAgent.exe"
            }
        };
        var current = previous with { Manifest = previous.Manifest with { Version = stable, Build = 9 } };
        var next = new FeedRelease { Version = stable, Build = 9, Artifacts = new() };
        if (!VersionComparer.IsUpgrade(next, previous) || VersionComparer.IsUpgrade(next, current) ||
            VersionComparer.IsUpgrade(next with { Version = old, Build = 8 }, current) ||
            VersionComparer.IsUpgrade(next with { Version = old, Build = 10 }, current) ||
            VersionComparer.IsUpgrade(next with { Build = 8 }, previous) ||
            !InstallLayout.IsVersionDirectoryName(InstallLayout.VersionDirectoryName(next)))
            throw new InvalidDataException("Windows version ordering");

        const string patchVersion = "1.0.1";
        var patch = next with { Version = patchVersion, Build = 10 };
        var upgraded = current with { Manifest = current.Manifest with { Version = patchVersion, Build = 10 } };
        if (!VersionComparer.IsUpgrade(patch, current) || !VersionComparer.IsUpgrade(patch, previous) ||
            VersionComparer.IsUpgrade(patch, upgraded) || VersionComparer.IsUpgrade(next, upgraded) ||
            VersionComparer.IsUpgrade(next with { Build = 11 }, upgraded) ||
            VersionComparer.IsUpgrade(patch with { Build = 9 }, current) ||
            InstallLayout.VersionDirectoryName(patch) != "1.0.1+10" ||
            !InstallLayout.IsVersionDirectoryName(InstallLayout.VersionDirectoryName(patch)))
            throw new InvalidDataException("Stable patch upgrade ordering");
        var successor = patch with { Version = "1.0.2", Build = 11 };
        var future = upgraded with { Manifest = upgraded.Manifest with { Version = "1.0.2", Build = 11 } };
        if (InstallLayout.VersionDirectoryName(successor) != "1.0.2+11" ||
            !InstallLayout.IsVersionDirectoryName(InstallLayout.VersionDirectoryName(successor)) ||
            !VersionComparer.IsUpgrade(successor, current) ||
            !VersionComparer.IsUpgrade(successor, upgraded) ||
            VersionComparer.IsUpgrade(successor, future) ||
            !VersionComparer.IsUpgrade(successor with { Version = "1.0.3", Build = 12 }, future) ||
            VersionComparer.IsUpgrade(patch, future) ||
            VersionComparer.IsUpgrade(patch with { Build = 12 }, future) ||
            VersionComparer.IsUpgrade(successor with { Build = 10 }, upgraded))
            throw new InvalidDataException("Next patch ordering");
        var candidate = successor with { Version = "1.0.3", Build = 12 };
        var installed = future with { Manifest = future.Manifest with { Version = candidate.Version, Build = candidate.Build } };
        if (InstallLayout.VersionDirectoryName(candidate) != "1.0.3+12" ||
            !InstallLayout.IsVersionDirectoryName(InstallLayout.VersionDirectoryName(candidate)) ||
            !VersionComparer.IsUpgrade(candidate, previous) || !VersionComparer.IsUpgrade(candidate, current) ||
            !VersionComparer.IsUpgrade(candidate, upgraded) || !VersionComparer.IsUpgrade(candidate, future) ||
            VersionComparer.IsUpgrade(candidate, installed) || VersionComparer.IsUpgrade(successor, installed) ||
            VersionComparer.IsUpgrade(successor with { Build = 13 }, installed) ||
            VersionComparer.IsUpgrade(candidate with { Build = 11 }, future) ||
            !VersionComparer.IsUpgrade(candidate with { Version = "1.0.4", Build = 13 }, installed))
            throw new InvalidDataException("Build 12 upgrade ordering");
        var release = candidate with { Version = "1.0.4", Build = 13 };
        var latest = installed with { Manifest = installed.Manifest with { Version = release.Version, Build = release.Build } };
        if (InstallLayout.VersionDirectoryName(release) != "1.0.4+13" ||
            !VersionComparer.IsUpgrade(release, installed) || VersionComparer.IsUpgrade(release, latest) ||
            VersionComparer.IsUpgrade(candidate with { Build = 14 }, latest) ||
            VersionComparer.IsUpgrade(release with { Build = 12 }, installed))
            throw new InvalidDataException("Build 13 upgrade ordering");
        var nextPatch = release with { Version = "1.0.5", Build = 14 };
        if (InstallLayout.VersionDirectoryName(nextPatch) != "1.0.5+14" ||
            !VersionComparer.IsUpgrade(nextPatch, latest) || VersionComparer.IsUpgrade(nextPatch with { Build = 13 }, latest))
            throw new InvalidDataException("Build 14 upgrade ordering");
        var installed105 = installed with { Manifest = installed.Manifest with { Version = nextPatch.Version, Build = nextPatch.Build } };
        var candidate106 = nextPatch with { Version = "1.0.6", Build = 15 };
        if (InstallLayout.VersionDirectoryName(candidate106) != "1.0.6+15" ||
            !VersionComparer.IsUpgrade(candidate106, installed105) || VersionComparer.IsUpgrade(candidate106 with { Build = 14 }, installed105))
            throw new InvalidDataException("Build 15 upgrade ordering");
        var installed106 = installed with { Manifest = installed.Manifest with { Version = candidate106.Version, Build = candidate106.Build } };
        var candidate107 = candidate106 with { Version = "1.0.7", Build = 16 };
        if (InstallLayout.VersionDirectoryName(candidate107) != "1.0.7+16" ||
            !VersionComparer.IsUpgrade(candidate107, installed106) || VersionComparer.IsUpgrade(candidate107 with { Build = 15 }, installed106))
            throw new InvalidDataException("Build 16 upgrade ordering");
        var installed107 = installed with { Manifest = installed.Manifest with { Version = candidate107.Version, Build = candidate107.Build } };
        var candidate108 = candidate107 with { Version = "1.0.8", Build = 17 };
        if (InstallLayout.VersionDirectoryName(candidate108) != "1.0.8+17" ||
            !VersionComparer.IsUpgrade(candidate108, installed107) || VersionComparer.IsUpgrade(candidate108 with { Build = 16 }, installed107))
            throw new InvalidDataException("Build 17 upgrade ordering");
        Console.WriteLine("PASS 1.0.0 to 1.0.1 to 1.0.2 to 1.0.3 to 1.0.4 to 1.0.5 to 1.0.6 to 1.0.7 to 1.0.8 and monotonic patch/build checks");

        var originalPayload = payload;
        foreach (var version in new[] { old, stable, patchVersion, successor.Version, candidate.Version, release.Version, nextPatch.Version, candidate106.Version, candidate107.Version, candidate108.Version })
        {
            tag = "floe-windows-v" + version;
            string name = $"Floe-Agent-{version}-win-x64.zip";
            payload = originalPayload with { Name = name, Url = $"{UpdateConstants.ReleaseAssetBase}/{tag}/{name}" };
            foreach (var mode in new[] { "normal", "wrong-status", "draft" })
            {
                scenario = mode;
                hits.Clear();
                try
                {
                    destination = await service.DownloadArtifactAsync(payload, path, default);
                    if (mode != "normal" || hits.Count != 3 || !File.ReadAllBytes(destination).SequenceEqual(bytes))
                        throw new InvalidDataException("Unexpected release route");
                    File.Delete(destination);
                }
                catch (PayloadIntegrityException) when (mode != "normal" && hits.Count == 2) { }
                if (Directory.EnumerateFiles(path, "*.part-*").Any()) throw new InvalidDataException("Release residue");
            }
        }
        tag = Tag;
        payload = originalPayload;
        Console.WriteLine("PASS P8 to stable, no downgrade, preview and stable fallback, wrong status and draft rejected");
        if (Environment.GetEnvironmentVariable("FLOE_OTA_ARCHIVE") is { } archive)
        {
            payload = verified.Releases.Single(r => r.Artifacts.Payload?.Name == Name).Artifacts.Payload!;
            bytes = File.ReadAllBytes(archive);
            scenario = "normal";
            hits.Clear();
            destination = await service.DownloadArtifactAsync(payload, path, default);
            if (hits.Count != 3 || new FileInfo(destination).Length != payload.Size) throw new InvalidDataException();
            File.Delete(destination);
            Console.WriteLine($"PASS signed preview archive via simulated API fallback {payload.Size} {payload.Sha256}");
        }
        Console.WriteLine("PASS OTA fallback, signature, API asset identity, no bypass on denial, redirect or tampering");
    }
}
