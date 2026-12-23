// SPDX-License-Identifier: MPL-2.0
using System.IO.Compression;
using System.Text;
using System.Xml;
using System.Xml.Linq;

namespace Floe.Windows;

// Bounded, in-memory OPC. Never extract paths, dereference links or run document code.
internal sealed partial class DocumentFlow
{
    static readonly XNamespace Opc = "http://schemas.openxmlformats.org/package/2006/relationships";
    static readonly XNamespace Types = "http://schemas.openxmlformats.org/package/2006/content-types";
    static readonly XNamespace Rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
    static readonly XNamespace W = "http://schemas.openxmlformats.org/wordprocessingml/2006/main";
    static readonly XNamespace S = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";
    static readonly XNamespace P = "http://schemas.openxmlformats.org/presentationml/2006/main";
    static readonly XNamespace A = "http://schemas.openxmlformats.org/drawingml/2006/main";
    const string Mime = "application/vnd.openxmlformats-officedocument.";
    const int MiB = 1024 * 1024;
    readonly Dictionary<string, byte[]> parts = new(StringComparer.Ordinal);
    readonly Dictionary<string, XElement> trees = new(StringComparer.Ordinal);
    readonly Dictionary<string, string> types = new(StringComparer.Ordinal);
    readonly Dictionary<(string, string), (string Kind, string Target)> links = [];
    readonly CancellationToken token;
    int nodes;
    bool locked;
    internal static bool Supports(string path) =>
        Path.GetExtension(path).ToLowerInvariant() is ".docx" or ".xlsx" or ".pptx";
    static void Require(bool ok) { if (!ok) throw new InvalidDataException(); }

    static readonly uint[] Table = Enumerable.Range(0, 256).Select(i =>
    {
        uint value = (uint)i;
        for (int bit = 0; bit < 8; bit++) value = (value >> 1) ^ ((value & 1) == 0 ? 0u : 0xedb88320u);
        return value;
    }).ToArray();

    void Unpack(byte[] bytes)
    {
        Require(bytes.Length <= WorkspaceFolder.MaxBytes && bytes.AsSpan().StartsWith("PK\u0003\u0004"u8));
        using var zip = new ZipArchive(new MemoryStream(bytes, false));
        Require(zip.Entries.Count is > 0 and <= 1024);
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        long budget = 32 * MiB;
        foreach (var entry in zip.Entries)
        {
            token.ThrowIfCancellationRequested();
            string path = entry.FullName;
            Require(path.Length is > 0 and <= 512 && names.Add(path) &&
                !path.Any(char.IsControl) && path.IndexOfAny(['\\', ':', '?', '#', '%']) < 0 &&
                path.TrimEnd('/').Split('/').All(x => x is not ("" or "." or "..")) &&
                !entry.IsEncrypted && ((entry.ExternalAttributes >> 16) & 0xf000) != 0xa000 &&
                entry.Length <= 8 * MiB && (budget -= entry.Length) >= 0 &&
                entry.Length <= Math.Max(64 * 1024L, entry.CompressedLength * 300));
            using var stream = entry.Open();
            var data = new byte[checked((int)entry.Length)];
            stream.ReadExactly(data);
            uint crc = uint.MaxValue;
            foreach (byte b in data) crc = Table[(crc ^ b) & 255] ^ (crc >> 8);
            Require(stream.ReadByte() == -1 && ~crc == entry.Crc32);
            parts.Add(path, data);
            if (path.EndsWith('/')) { Require(data.Length == 0); continue; }
            var lower = path.ToLowerInvariant();
            if (lower.Contains("vbaproject") || lower.Contains("_xmlsignatures") ||
                lower.Contains("activex/") || lower.Contains("embeddings/") ||
                lower.Contains("customxml/") || lower.Contains("externallinks/") ||
                lower.EndsWith(".bin")) locked = true;
            if (lower.EndsWith(".xml") || lower.EndsWith(".rels"))
                trees.Add(path, Parse(data));
            else if (Path.GetExtension(lower) is not (".png" or ".gif" or ".jpeg" or ".jpg" or ".bmp" or ".emf" or ".wmf"))
                locked = true;
        }
    }

    XElement Parse(byte[] bytes)
    {
        var settings = new XmlReaderSettings {
            DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null, MaxCharactersInDocument = 4 * MiB
        };
        using var stream = new MemoryStream(bytes, false);
        using (var scan = XmlReader.Create(stream, settings))
            while (scan.Read())
            {
                if ((nodes & 1023) == 0) token.ThrowIfCancellationRequested();
                Require(++nodes <= 350000 && scan.Depth <= 96 && scan.AttributeCount <= 256);
            }
        stream.Position = 0;
        using var reader = XmlReader.Create(stream, settings);
        var doc = XDocument.Load(reader, LoadOptions.PreserveWhitespace);
        return doc.Root ?? throw new InvalidDataException();
    }

    static string Attr(XElement node, XName name) =>
        (string?)node.Attribute(name) is { Length: > 0 } s ? s : throw new InvalidDataException();

    void Relationships()
    {
        var manifest = trees["[Content_Types].xml"];
        Require(manifest.Name == Types + "Types");
        foreach (var e in manifest.Elements())
        {
            string type = Attr(e, "ContentType");
            if (type.Contains("macroEnabled", StringComparison.OrdinalIgnoreCase) ||
                type.Contains("digital-signature", StringComparison.OrdinalIgnoreCase)) locked = true;
            if (e.Name == Types + "Override")
            {
                var key = Attr(e, "PartName");
                Require(key.StartsWith('/') && types.TryAdd(key[1..], type));
            }
            else Require(e.Name == Types + "Default");
        }
        foreach (var (path, root) in trees)
        {
            if (root.DescendantsAndSelf().Any(n => n.Name.LocalName is
                "documentProtection" or "writeProtection" or "workbookProtection" or "sheetProtection"
                or "writeReserved" or "modifyVerifier" or "fileSharing" or "trackRevisions" or "fldChar" or "instrText"
                or "sdt" or "ins" or "del" or "AlternateContent" or "externalReferences"
                or "dataValidations" or "mergeCells" or "pivotTableDefinition" or "calcChain"
                || n.Name == S + "f")) locked = true;
            if (!path.EndsWith(".rels", StringComparison.Ordinal)) continue;
            Require(root.Name == Opc + "Relationships");
            string owner = "";
            if (path != "_rels/.rels")
            {
                int pos = path.LastIndexOf("_rels/", StringComparison.Ordinal);
                Require(pos >= 0 && (pos == 0 || path[pos-1] == '/'));
                owner = path[..pos] + path[(pos+6)..^5];
                Require(parts.ContainsKey(owner));
            }
            var ids = new HashSet<string>();
            foreach (var link in root.Elements())
            {
                Require(link.Name == Opc + "Relationship");
                var id = Attr(link, "Id");
                Require(ids.Add(id));
                var kind = Attr(link, "Type");
                var target = Attr(link, "Target");
                if ((string?)link.Attribute("TargetMode") is not (null or "Internal"))
                { locked = true; continue; }
                Require(!target.Any(char.IsControl) && target.IndexOfAny(['\\', ':', '?', '#']) < 0);
                string parent = owner[..(owner.LastIndexOf('/') + 1)];
                var pieces = new List<string>();
                foreach (string part in (target.StartsWith('/') ? target[1..] : parent + target).Split('/'))
                {
                    if (part == ".") continue;
                    if (part == "..") { Require(pieces.Count != 0); pieces.RemoveAt(pieces.Count - 1); }
                    else { Require(part.Length > 0); pieces.Add(part); }
                }
                string result = string.Join('/', pieces);
                Require(parts.ContainsKey(result));
                links.Add((owner, id), (kind, result));
            }
        }
    }

    string Linked(string owner, XElement element, string kind)
    {
        var link = links[(owner, Attr(element, Rel + "id"))];
        Require(link.Kind == Rel.NamespaceName + "/" + kind);
        return link.Target;
    }

    DocumentFlow(byte[] bytes, string ext, CancellationToken ct)
    {
        token = ct;
        Unpack(bytes);
        Relationships();
        var main = links.Where(p => p.Key.Item1 == "" && p.Value.Kind == Rel.NamespaceName + "/officeDocument")
            .Single().Value.Target;
        var root = trees[main];
        switch (ext)
        {
            case ".docx":
                Require(types[main] == Mime + "wordprocessingml.document.main+xml" && root.Name == W+"document");
                Word(main, root.Element(W+"body") ?? throw new InvalidDataException());
                break;
            case ".xlsx":
                Require(types[main] == Mime + "spreadsheetml.sheet.main+xml" && root.Name == S+"workbook");
                Workbook(main, root);
                break;
            case ".pptx":
                Require(types[main] == Mime + "presentationml.presentation.main+xml" && root.Name == P+"presentation");
                Slides(main, root);
                break;
            default: throw new InvalidDataException();
        }
    }

    // Rebuild only the edited XML payloads. Compare every payload after reopening.
    byte[] Encode(HashSet<string> changed)
    {
        using var output = new MemoryStream();
        using (var archive = new ZipArchive(output, ZipArchiveMode.Create, true))
            foreach (var (path, original) in parts)
            {
                token.ThrowIfCancellationRequested();
                using var stream = archive.CreateEntry(path, CompressionLevel.Fastest).Open();
                if (!changed.Contains(path)) stream.Write(original);
                else
                {
                    using var writer = XmlWriter.Create(stream, new XmlWriterSettings {
                        Encoding = new UTF8Encoding(false, true), NewLineHandling = NewLineHandling.Entitize
                    });
                    trees[path].Document!.Save(writer);
                }
            }
        Require(output.Length <= WorkspaceFolder.MaxBytes);
        return output.ToArray();
    }
}
