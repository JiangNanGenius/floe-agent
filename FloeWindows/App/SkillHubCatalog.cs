// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using NSec.Cryptography;

namespace Floe.Windows;

// Read-only discovery. The iOS package URLs and instructions are never opened.
internal static class SkillHubCatalog
{
    private const string Repo = "JiangNanGenius/floe-skill-hub";
    internal record Listing(string Zh, string En, string DescriptionZh, string DescriptionEn, string Version);

    internal static async Task<Listing[]> Refresh(CancellationToken token)
    {
        using var client = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false });
        client.DefaultRequestHeaders.UserAgent.ParseAdd("Floe-Windows");
        async Task<byte[]> Get(string url, int limit)
        {
            using var response = await client.GetAsync(url,HttpCompletionOption.ResponseHeadersRead,token);
            response.EnsureSuccessStatusCode();
            await response.Content.LoadIntoBufferAsync(limit,token);
            return await response.Content.ReadAsByteArrayAsync(token);
        }
        using var head = JsonDocument.Parse(await Get($"https://api.github.com/repos/{Repo}/git/ref/heads/main",16384));
        string? sha = head.RootElement.GetProperty("object").GetProperty("sha").GetString();
        if (sha?.Length!=40 || !sha.All(char.IsAsciiHexDigit)) throw new InvalidDataException();
        string root = $"https://raw.githubusercontent.com/{Repo}/{sha}/catalog-full.";
        var bytes = await Get(root+"json",4*1024*1024);
        return Verify(bytes, await Get(root+"sig",4096));
    }

    internal static Listing[] Verify(byte[] bytes,byte[] envelope)
    {
        using var signature = JsonDocument.Parse(envelope);
        var algorithm = SignatureAlgorithm.Ed25519;
        var key = PublicKey.Import(algorithm,Convert.FromBase64String("qOMhhkiyMpw1tWRgbuNH79PjlL6nynbFGqBxeNX2Hco="),KeyBlobFormat.RawPublicKey);
        var sig = signature.RootElement;
        if (sig.GetProperty("keyID").GetString()!="official-2026-09" ||
            !algorithm.Verify(key,bytes,sig.GetProperty("signature").GetBytesFromBase64())) throw new InvalidDataException();
        using var catalog = JsonDocument.Parse(bytes);
        var data = catalog.RootElement;
        if (data.GetProperty("schemaVersion").GetInt32()!=3 || data.GetProperty("channel").GetString()!="ios" ||
            data.GetProperty("hubRepository").GetString()!=Repo || data.GetProperty("publisher").GetString()!="JiangNanGenius" ||
            data.GetProperty("feedStatus").GetString()!="production") throw new InvalidDataException();
        static string Field(JsonElement row,string field) => row.GetProperty(field).GetString() is { Length: >0 and <=2048 } s
            ? s : throw new InvalidDataException();
        return data.GetProperty("entries").EnumerateArray().Where(row =>
            row.GetProperty("status").GetProperty("published").GetBoolean() &&
            row.GetProperty("runtime").GetProperty("installPlatforms").EnumerateArray().Any(p=>p.GetString()=="ios"))
            .Take(512).Select(row => {
                var name=row.GetProperty("name");
                var summary=row.GetProperty("description");
                return new Listing(Field(name,"zh-Hans"),Field(name,"en"),Field(summary,"zh-Hans"),Field(summary,"en"),Field(row,"version"));
            }).ToArray();
    }
}
