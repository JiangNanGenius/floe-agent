// SPDX-License-Identifier: MPL-2.0
using System.Globalization;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;

namespace Floe.Windows;

internal sealed partial class DocumentFlow
{
    internal enum Region { Body, Header, Footer, Slide, Cell }
    internal sealed record Field(Region Section, string Location, string Value, bool Editable, bool Numeric);
    sealed record Entry(Field Field, string Path, XElement? Text, bool Shared);
    readonly List<Entry> entries = [];
    string? poolPath;
    XElement[] pool = [];
    int characters;
    internal IReadOnlyList<Field> Fields => entries.Select(e => e.Field).ToArray();

    static bool Set(XAttribute? attr) => attr != null && attr.Value is not ("0" or "false" or "off");
    static bool Simple(XElement? e) => e != null && e.Nodes().All(n => n is XText and not XCData);
    static bool Encoded(string text) => Regex.IsMatch(text, "_[xX][0-9a-fA-F]{4}_");
    void Add(Region section, string location, string path, string value, XElement? text,
        bool numeric = false, bool shared = false)
    {
        token.ThrowIfCancellationRequested();
        Require(entries.Count < 20000 && (characters += value.Length + location.Length) <= MiB);
        var editable = Simple(text) && value.Length <= 8192 && !Encoded(value) &&
            value.IndexOfAny(['\n','\r','\t']) < 0;
        entries.Add(new(new(section, location, value, editable, numeric), path, text, shared));
    }

    void Word(string main, XElement body)
    {
        void Paragraphs(string path, XElement container, Region region)
        {
            int i = 0;
            foreach (var p in container.Descendants(W+"p"))
            {
                if (p.Ancestors().Any(n => n.Name == W+"del" || n.Name == W+"moveFrom")) continue;
                var runs = p.Descendants(W+"t").Where(x => x.Ancestors(W+"p").First() == p &&
                    x.Parent?.Name == W+"r" && !x.Ancestors().Any(a => a.Name == W+"del" || a.Name == W+"moveFrom") &&
                    !x.Parent.Elements(W+"rPr").Any(pr => pr.Elements().Any(n => n.Name.LocalName is "vanish" or "webHidden"))).ToArray();
                if (runs.Length == 0) continue;
                // Preserve run boundaries and styles. Complex paragraphs are display-only.
                bool basic = runs.Length == 1 && runs[0].Parent?.Parent == p &&
                    p.Elements().All(n => n.Name == W+"pPr" || n.Name == W+"r") &&
                    p.Elements(W+"r").Elements().All(n => n.Name == W+"rPr" || n.Name == W+"t") &&
                    p.Descendants(W+"t").Count() == 1;
                Add(region, (++i).ToString(), path, string.Concat(runs.Select(t=>t.Value)), basic ? runs[0] : null);
            }
        }
        Paragraphs(main, body, Region.Body);
        var seen = new HashSet<string>();
        foreach (var refNode in body.Descendants().Where(x => x.Name == W+"headerReference" || x.Name == W+"footerReference"))
        {
            bool header = refNode.Name == W+"headerReference";
            var path = Linked(main, refNode, header ? "header" : "footer");
            Require(trees[path].Name == W+(header ? "hdr" : "ftr"));
            if (seen.Add(path)) Paragraphs(path, trees[path], header ? Region.Header : Region.Footer);
        }
    }

    void Slides(string main, XElement root)
    {
        int slide = 0;
        var seen = new HashSet<string>();
        foreach (var id in root.Elements(P+"sldIdLst").Elements(P+"sldId"))
        {
            ++slide;
            var path = Linked(main, id, "slide");
            var page = trees[path];
            Require(seen.Add(path) && page.Name == P+"sld" && types[path] == Mime+"presentationml.slide+xml");
            if (page.Attribute("show") is { } show && show.Value is not ("true" or "1")) continue;
            int line = 0;
            foreach (var shape in page.Elements(P+"cSld").Elements(P+"spTree").Descendants(P+"sp"))
            {
                if (shape.Elements(P+"nvSpPr").Elements(P+"cNvPr").Any(n => Set(n.Attribute("hidden"))) ||
                    shape.Ancestors(P+"grpSp").Any(g => g.Elements(P+"nvGrpSpPr").Elements(P+"cNvPr").Any(n => Set(n.Attribute("hidden"))))) continue;
                foreach (var p in shape.Elements(P+"txBody").Elements(A+"p"))
                {
                    var runs = p.Elements(A+"r").Elements(A+"t").ToArray();
                    if (runs.Length == 0) continue;
                    bool basic = runs.Length == 1 && p.Elements().All(n =>
                        n.Name == A+"pPr" || n.Name == A+"r" || n.Name == A+"endParaRPr");
                    Add(Region.Slide, slide + " · " + (++line), path,
                        string.Concat(runs.Select(t=>t.Value)), basic ? runs[0] : null);
                }
            }
        }
    }

    static int Column(string address, int row)
    {
        int index = 0, value = 0;
        while (index < address.Length && address[index] is >= 'A' and <= 'Z')
        {
            value = value * 26 + address[index++] - 'A' + 1;
            Require(value <= 16384);
        }
        Require(index > 0 && address[index..] == row.ToString(CultureInfo.InvariantCulture));
        return value;
    }

    void Workbook(string main, XElement book)
    {
        poolPath = links.Where(l => l.Key.Item1 == main && l.Value.Kind == Rel.NamespaceName + "/sharedStrings")
            .Select(l => l.Value.Target).SingleOrDefault();
        if (poolPath != null)
        {
            Require(trees[poolPath].Name == S+"sst" && types[poolPath] == Mime+"spreadsheetml.sharedStrings+xml");
            pool = trees[poolPath].Elements(S+"si").ToArray();
        }
        var seen = new HashSet<string>();
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var id in book.Elements(S+"sheets").Elements(S+"sheet"))
        {
            var sheet = Attr(id, "name");
            Require(sheet.Length <= 31 && names.Add(sheet));
            var path = Linked(main, id, "worksheet");
            var root = trees[path];
            Require(seen.Add(path) && root.Name == S+"worksheet" && types[path] == Mime+"spreadsheetml.worksheet+xml");
            if ((string?)id.Attribute("state") is not (null or "visible")) continue;
            var hidden = new bool[16385];
            int ranges = 0;
            foreach (var col in root.Elements(S+"cols").Elements(S+"col"))
            {
                int start = (int)col.Attribute("min")!, end = (int)col.Attribute("max")!;
                Require(start >= 1 && start <= end && end <= 16384 && (ranges += end-start+1) <= 65536);
                if (Set(col.Attribute("hidden")) || (double?)col.Attribute("width") == 0)
                    Array.Fill(hidden, true, start, end-start+1);
            }
            var addresses = new HashSet<string>();
            bool zero = Set(root.Element(S+"sheetFormatPr")?.Attribute("zeroHeight"));
            int last = 0;
            foreach (var row in root.Elements(S+"sheetData").Elements(S+"row"))
            {
                int number = (int)row.Attribute("r")!;
                Require(number > last && number <= 1048576);
                last = number;
                if (Set(row.Attribute("hidden")) || (double?)row.Attribute("ht") == 0 ||
                    (zero && row.Attribute("hidden") == null)) continue;
                foreach (var c in row.Elements(S+"c"))
                {
                    string address = Attr(c, "r");
                    Require(addresses.Add(address));
                    if (hidden[Column(address, number)]) continue;
                    string type = (string?)c.Attribute("t") ?? "n";
                    var v = c.Elements(S+"v").SingleOrDefault();
                    var formula = c.Element(S+"f");
                    string location = sheet + " · " + address;
                    if (formula != null)
                    {
                        Add(Region.Cell, location, path, "=" + formula.Value, null);
                        continue;
                    }
                    if (c.Attribute("cm") != null || c.Attribute("vm") != null ||
                        c.Elements().Any(n => n.Name != S+"v" && n.Name != S+"is")) locked = true;
                    if (type is "inlineStr" or "s")
                    {
                        bool shared = type == "s";
                        if (shared) Require(v != null && (int)v >= 0 && (int)v < pool.Length);
                        var str = shared ? pool[(int)v!] : c.Elements(S+"is").Single();
                        var raw = str.Elements(S+"t").SingleOrDefault();
                        string text = raw?.Value ?? string.Concat(str.Elements(S+"r").Elements(S+"t").Select(t=>t.Value));
                        bool basic = raw != null && str.Elements().Count() == 1 && c.Elements().Count() == 1;
                        Add(Region.Cell, location, path, text, basic ? (shared ? v : raw) : null, shared: shared);
                    }
                    else if (v != null)
                    {
                        bool numberCell = type == "n" && ValidNumber(v.Value) && c.Elements().Count() == 1;
                        Add(Region.Cell, location, path, v.Value, numberCell ? v : null, numberCell);
                    }
                }
            }
        }
    }

    static bool ValidNumber(string text) => double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture,
        out var number) && double.IsFinite(number);

    void Update(int index, string value, HashSet<string> changed)
    {
        Require(index >= 0 && index < entries.Count);
        var entry = entries[index];
        var f = entry.Field;
        Require(!locked && f.Editable && value != f.Value && value.Length is > 0 and <= 8192 &&
            !string.IsNullOrWhiteSpace(value) && value.IndexOfAny(['\r','\n','\t']) < 0 &&
            !Encoded(value) && (!f.Numeric || ValidNumber(value) && value.Trim() == value));
        XmlConvert.VerifyXmlChars(value);
        var text = entry.Text!;
        changed.Add(entry.Path);
        if (entry.Shared)
        {
            // Never mutate a shared node referenced by other (even hidden) cells.
            var table = trees[poolPath!];
            var target = table.Elements(S+"si").Select((si,i) => (si,i)).FirstOrDefault(pair =>
                pair.si.Elements().Count() == 1 && pair.si.Element(S+"t")?.Value == value);
            if (target.si != null) { text.Value = target.i.ToString(CultureInfo.InvariantCulture); return; }
            var items = table.Elements(S+"si").ToArray();
            var originalIndex = (int)text;
            text.Value = items.Length.ToString(CultureInfo.InvariantCulture);
            var item = new XElement(pool[originalIndex]);
            items.Last().AddAfterSelf(item);
            if (table.Attribute("uniqueCount") != null) table.SetAttributeValue("uniqueCount", items.Length + 1);
            changed.Add(poolPath!);
            text = item.Element(S+"t")!;
        }
        text.Value = value;
        if (!f.Numeric && value.Trim() != value) text.SetAttributeValue(XNamespace.Xml+"space","preserve");
    }
}
