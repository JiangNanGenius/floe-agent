// SPDX-License-Identifier: MPL-2.0
using System.IO.Compression;
using System.Text.Json;
using System.Text.Json.Nodes;
using static Floe.Windows.CreativeStorage;

namespace Floe.Windows;

// The interoperable subset is deliberately narrow. Never extract archive paths.
// A canvas with features owned by another editor must not be silently flattened.
internal static class CreativeArchive
{
    const int MetadataBytes = 512 * 1024;
    static readonly string[] Extras = ["childProjects", "assets", "externalNodeAssets", "missingChildProjects",
        "missingAssets", "missingExternalNodeAssets", "cadDrafts", "cadRevisionAssets", "missingCADRevisionAssets",
        "nativeCADPackages", "missingNativeCADPackages"];
    static void Require(bool condition)
    {
        if (!condition) throw new InvalidDataException();
    }
    static void Check(CreativeLayer l)
    {
        Require(l.Id != Guid.Empty && l.Text.Length <= 2048 && l.Title?.Length is not > 200 &&
                (l.Picture == null ? !string.IsNullOrWhiteSpace(l.Text) && l.Asset == null :
                 l.Asset is Guid asset && asset != Guid.Empty && asset != l.Id && l.Text.Length == 0) &&
                l.X >= 0 && l.Y >= 0 && l.Width >= 1 && l.Height >= 1 &&
                l.X + l.Width <= CreativeBoard.Width && l.Y + l.Height <= CreativeBoard.Height);
    }

    internal static byte[] Encode(CreativeBoard board, CancellationToken ct)
    {
        Require(board.Id != Guid.Empty && board.Document != Guid.Empty && board.Layers.Length <= CreativeBoard.MaxLayers);
        var nodes = new JsonArray();
        var materials = new JsonArray();
        var name = CreativeBoard.CheckName(board.Name);
        var ids = new HashSet<Guid>();
        double date = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 978307200d;
        using var data = new MemoryStream();
        using (var zip = new ZipArchive(data, ZipArchiveMode.Create, true))
        {
            int available = MaxBytes - MetadataBytes;
            long pixels = 0;
            void Write(string key, byte[] bytes)
            {
                using var part = zip.CreateEntry(key, CompressionLevel.NoCompression).Open();
                part.Write(bytes);
            }
            foreach (var l in board.Layers)
            {
                ct.ThrowIfCancellationRequested();
                Check(l);
                Require(ids.Add(l.Id));
                var node = new JsonObject
                {
                    ["id"] = l.Id, ["kind"] = l.Picture == null ? "text" : "image", ["text"] = l.Text,
                    ["position"] = new JsonObject { ["x"] = l.X, ["y"] = l.Y },
                    ["size"] = new JsonObject { ["width"] = l.Width, ["height"] = l.Height },
                    ["rotation"] = 0, ["zIndex"] = nodes.Count, ["isLocked"] = false,
                    ["sourceURLs"] = new JsonArray(), ["metadata"] = new JsonObject()
                };
                if (l.Title != null) node["title"] = l.Title;
                if (l.Picture is byte[] bytes && l.Asset is Guid asset)
                {
                    Require(ids.Add(asset) && (available -= bytes.Length) >= 0);
                    var info = ImageSize(bytes);
                    Require((pixels += (long)info.Width * info.Height) <= 16000000);
                    string file = $"{asset:D}.{info.Extension}";
                    Write("materials/" + file, bytes);
                    materials.Add(new JsonObject { ["fileName"] = file, ["byteCount"] = bytes.Length, ["sha256"] = Hash(bytes) });
                    node["asset"] = new JsonObject { ["id"] = asset, ["localRelativePath"] = "Materials/" + file,
                        ["mimeType"] = info.Extension == "png" ? "image/png" : "image/jpeg", ["byteCount"] = bytes.Length };
                }
                nodes.Add(node);
            }
            var canvas = JsonSerializer.SerializeToUtf8Bytes(new {
                id = board.Id, schemaVersion = 7, name, selectedDocumentID = board.Document,
                documents = new[] { new { id = board.Document, name, nodes, backgroundStyle = "blank", connections = Array.Empty<int>(),
                    strokes = Array.Empty<int>(), createdAt = date, updatedAt = date }},
                revision = 1, sync = new { isEnabled = false, revision = 0, pendingReleaseBytes = 0 },
                assistantSessions = Array.Empty<int>(), agentConversationIDsByDocument = Array.Empty<int>(),
                viewports = Array.Empty<int>(), createdAt = date, updatedAt = date
            });
            var manifest = new JsonObject {
                ["formatVersion"] = 1, ["canvasID"] = board.Id, ["canvasName"] = name,
                ["canvasSchemaVersion"] = 7, ["exportedAt"] = date, ["canvasByteCount"] = canvas.Length,
                ["canvasSHA256"] = Hash(canvas), ["materials"] = materials
            };
            foreach (string key in Extras) manifest[key] = new JsonArray();
            var description = JsonSerializer.SerializeToUtf8Bytes(manifest);
            Require(canvas.Length + description.Length <= MetadataBytes);
            Write("canvas.json", canvas);
            Write("manifest.json", description);
        }
        Require(data.Length <= MaxBytes);
        return data.ToArray();
    }

    static byte[] Part(ZipArchive zip, string path, int limit)
    {
        var item = zip.GetEntry(path) ?? throw new InvalidDataException();
        Require(item.Length > 0 && item.Length <= limit && !item.IsEncrypted &&
            (item.ExternalAttributes >> 16 & 0xF000) != 0xA000);
        var bytes = new byte[(int)item.Length];
        using var stream = item.Open();
        stream.ReadExactly(bytes);
        Require(stream.ReadByte() < 0);
        return bytes;
    }
    static JsonObject Json(byte[] data) =>
        JsonNode.Parse(data, documentOptions: new() { MaxDepth = 24 })?.AsObject() ?? throw new InvalidDataException();
    static T Get<T>(JsonNode? obj, string key) => obj?[key] is JsonNode n ? n.GetValue<T>() : throw new InvalidDataException();
    static void Only(JsonNode item, string fields)
    {
        var allowed = fields.Split(' ');
        Require(item.AsObject().All(p => p.Value == null || allowed.Contains(p.Key)));
    }
    static void Empty(JsonNode item, params string[] keys)
    {
        foreach (var key in keys)
            Require(item[key] == null || item[key] is JsonArray { Count: 0 } or JsonObject { Count: 0 });
    }
    internal static (string Name,string Text) ReadSummary(byte[] bytes, Guid id)
    {
        using var zip = new ZipArchive(new MemoryStream(bytes, false));
        var manifest = Json(Part(zip, "manifest.json", MetadataBytes));
        Require(Get<Guid>(manifest, "canvasID") == id);
        var raw = Part(zip, "canvas.json", MetadataBytes);
        Require(Get<int>(manifest,"canvasByteCount") == raw.Length && Get<string>(manifest,"canvasSHA256") == Hash(raw));
        var canvas = Json(raw);
        Require(Get<Guid>(canvas,"id") == id && canvas["documents"] is JsonArray { Count: 1 });
        var nodes = canvas["documents"]![0]!["nodes"]!.AsArray();
        Require(nodes.Count <= CreativeBoard.MaxLayers);
        var text = nodes.Where(n=>Get<string>(n,"kind")=="text").Select(n=>Get<string>(n,"text")).ToArray();
        Require(text.All(t=>t.Length<=2048));
        return (CreativeBoard.CheckName(Get<string>(manifest, "canvasName")),string.Join("\n",text));
    }

    // The kit snapshot is authoritative on the Mac. A stale outer projection
    // must never be offered as an editable copy of the current page.
    static bool MatchesPayload(JsonNode? projected, JsonNode? encoded)
    {
        if (projected is JsonObject obj)
            return encoded is JsonObject payload && obj.Count == payload.Count &&
                obj.All(p => payload.ContainsKey(p.Key) && MatchesPayload(p.Value,payload[p.Key]));
        if (projected?.GetValueKind() == JsonValueKind.Number)
            return encoded is JsonObject { Count: 1 } numbers &&
                numbers["$floecanvas.rawNumber"] is JsonObject { Count: 1 } raw &&
                Get<string>(raw,"literal") == projected.ToJsonString();
        return JsonNode.DeepEquals(projected,encoded);
    }
    static void VerifyKit(JsonObject canvas, JsonObject doc, JsonArray nodes)
    {
        var state = Json(Convert.FromBase64String(Get<string>(canvas,"canvasKitState")));
        Only(state, "schemaVersion snapshot receipts history");
        var snapshot = state["snapshot"]!.AsObject();
        Only(snapshot,"id schemaVersion selectedPageID name revision createdAt updatedAt viewports pages metadata");
        Empty(snapshot,"viewports");
        Require(Get<int>(state,"schemaVersion") == 1 && Get<int>(snapshot,"schemaVersion") == 1 &&
            Get<Guid>(snapshot,"id") == Get<Guid>(canvas,"id") && Get<string>(snapshot,"name") == Get<string>(canvas,"name") &&
            Get<Guid>(snapshot,"selectedPageID") == Get<Guid>(doc,"id") && snapshot["pages"] is JsonArray { Count: 1 });
        var metadata = snapshot["metadata"]!.AsObject();
        Only(metadata,"floe.framework.project");
        var mirror = Json(System.Text.Encoding.UTF8.GetBytes(Get<string>(metadata,"floe.framework.project")));
        foreach (var key in new[] { "id", "name", "selectedDocumentID", "documents" })
            Require(JsonNode.DeepEquals(mirror[key],canvas[key]));
        var page = snapshot["pages"]![0]!.AsObject();
        Only(page,"id name background nodes connections strokes scenes flowGraphs groups regions");
        Empty(page,"connections","strokes","scenes","flowGraphs","groups","regions");
        Require(Get<Guid>(page,"id") == Get<Guid>(doc,"id") && Get<string>(page,"name") == Get<string>(doc,"name") &&
            Get<string>(page,"background") == Get<string>(doc,"backgroundStyle") && page["nodes"]!.AsArray().Count == nodes.Count);
        for (int i = 0; i < nodes.Count; ++i)
        {
            var outer = nodes[i]!;
            var inner = page["nodes"]![i]!;
            Only(inner,"id kind frame content metadata title zIndex rotationDegrees isLocked");
            Empty(inner,"metadata");
            Require(Get<string>(inner,"kind") == "content" && !Get<bool>(inner,"isLocked") && Get<double>(inner,"rotationDegrees")==0);
            foreach (var key in new[] { "id", "title", "zIndex" }) Require(JsonNode.DeepEquals(outer[key],inner[key]));
            var frame = inner["frame"]!;
            Only(frame,"center size");
            Require(JsonNode.DeepEquals(frame["center"], outer["position"]) && JsonNode.DeepEquals(frame["size"], outer["size"]));
            var content = inner["content"]!;
            Only(content,"payload kind unknownKind");
            Require(Get<string>(content,"kind") == "unknown" && Get<string>(content,"unknownKind") == "floe.framework.node" &&
                    MatchesPayload(outer,content["payload"]));
        }
    }

    internal static CreativeBoard Load(byte[] bytes, CancellationToken ct)
    {
        var import = Inspect(bytes,ct);
        Require(!import.BasicCopy);
        return import.Board;
    }

    internal static (CreativeBoard Board, bool BasicCopy) Inspect(byte[] bytes, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        Require(bytes.Length <= MaxBytes);
        using var zip = new ZipArchive(new MemoryStream(bytes, false));
        Require(zip.Entries.Count is >= 2 and <= CreativeBoard.MaxLayers + 2);
        var unique = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var item in zip.Entries) Require(unique.Add(item.FullName));
        var manifest = Json(Part(zip, "manifest.json", MetadataBytes));
        Require(Get<int>(manifest,"formatVersion") == 1 && Get<int>(manifest,"canvasSchemaVersion") == 7);
        Empty(manifest, Extras);
        byte[] body = Part(zip, "canvas.json", MetadataBytes);
        Require(Get<int>(manifest,"canvasByteCount") == body.Length && Get<string>(manifest,"canvasSHA256") == Hash(body));
        var canvas = Json(body);
        Only(canvas, "canvasKitState id schemaVersion name selectedDocumentID documents revision sync assistantSessions agentConversationIDsByDocument viewports createdAt updatedAt");
        Empty(canvas, "assistantSessions", "agentConversationIDsByDocument", "viewports");
        Require(Get<int>(canvas,"schemaVersion") == 7 && canvas["documents"] is JsonArray { Count: 1 });
        Guid id = Get<Guid>(canvas,"id");
        string title = CreativeBoard.CheckName(Get<string>(canvas,"name"));
        Require(id != Guid.Empty && id == Get<Guid>(manifest,"canvasID") && title == Get<string>(manifest,"canvasName"));
        var doc = canvas["documents"]![0]!.AsObject();
        Only(doc, "id name nodes connections strokes backgroundStyle createdAt updatedAt");
        Empty(doc, "connections", "strokes");
        Require(doc["backgroundStyle"] == null || Get<string>(doc,"backgroundStyle") is "grid" or "blank");
        var document = Get<Guid>(doc,"id");
        Require(document != Guid.Empty && document == Get<Guid>(canvas,"selectedDocumentID"));
        var nodes = doc["nodes"]!.AsArray();
        Require(nodes.Count <= CreativeBoard.MaxLayers);
        bool kit = canvas["canvasKitState"] != null;
        if (kit) VerifyKit(canvas,doc,nodes);
        var materials = manifest["materials"]!.AsArray();
        Require(materials.Count + 2 == zip.Entries.Count);
        var refs = materials.ToDictionary(n => Get<string>(n,"fileName"));
        var ids = new HashSet<Guid>();
        var layers = new List<(int, CreativeLayer)>();
        long pixels = 0;
        int available = MaxBytes - MetadataBytes;
        foreach (var raw in nodes)
        {
            ct.ThrowIfCancellationRequested();
            var n = raw!.AsObject();
            Only(n, "id kind title text position size rotation zIndex isLocked asset sourceURLs metadata");
            Empty(n, "sourceURLs","metadata");
            var node = Get<Guid>(n, "id");
            string kind = Get<string>(n,"kind");
            Require(ids.Add(node) && kind is "text" or "image" && Get<double>(n,"rotation") == 0 && !Get<bool>(n,"isLocked"));
            Guid? assetId = null;
            byte[]? picture = null;
            if (kind == "image")
            {
                var asset = n["asset"]!.AsObject();
                Only(asset, "id localRelativePath mimeType byteCount contentHash");
                assetId = Get<Guid>(asset,"id");
                Require(ids.Add(assetId.Value));
                string relative = Get<string>(asset,"localRelativePath");
                Require(relative.StartsWith("Materials/", StringComparison.Ordinal));
                string file = relative[10..];
                Require(file.Length is > 0 and <= 160 && !file.Contains('/') && !file.Contains('\\') &&
                    !file.Contains(':') && !file.StartsWith('.') && !file.Any(char.IsControl));
                if (!refs.Remove(file, out var material)) throw new InvalidDataException();
                picture = Part(zip, "materials/" + file, available);
                available -= picture.Length;
                Require(Get<int>(material,"byteCount") == picture.Length && Get<string>(material,"sha256") == Hash(picture));
                Require(asset["byteCount"] == null || Get<int>(asset,"byteCount") == picture.Length);
                var size = ImageSize(picture);
                Require(asset["mimeType"] == null || Get<string>(asset,"mimeType") == (size.Extension == "png" ? "image/png" : "image/jpeg"));
                Require((pixels += (long)size.Width * size.Height) <= 16000000);
            }
            else Require(n["asset"] == null);
            var layer = new CreativeLayer(node, Get<string>(n,"text"), Get<double>(n["position"],"x"),
                Get<double>(n["position"],"y"), Get<double>(n["size"],"width"), Get<double>(n["size"],"height"),
                picture, assetId, n["title"]?.GetValue<string>());
            Check(layer);
            layers.Add((Get<int>(n,"zIndex"),layer));
        }
        Require(refs.Count == 0);
        return (new(id, document, title, layers.OrderBy(item => item.Item1).Select(item => item.Item2).ToArray()), kit);
    }
}
