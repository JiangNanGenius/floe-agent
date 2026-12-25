// SPDX-License-Identifier: MPL-2.0
using Floe.Windows;

internal static class ToolboxTests
{
    internal static async Task Verify()
    {
        void Check(bool ok, string label)
        {
            if (!ok) throw new InvalidDataException(label);
            Console.WriteLine("PASS " + label);
        }
        void Reject(Action action, string label)
        {
            try { action(); }
            catch (ToolboxError) { Check(true, label); return; }
            throw new InvalidDataException(label);
        }
        await using var math = new ToolboxMath();
        async Task RejectMath(Func<Task> action, string label)
        {
            try { await action(); }
            catch (ToolboxError) { Check(true, label); return; }
            throw new InvalidDataException(label);
        }
        async Task<double> Evaluate(string expr, bool radians = false) =>
            double.Parse((await math.Evaluate(expr, radians)).Input, System.Globalization.CultureInfo.InvariantCulture);
        foreach (var (expr, value) in new (string, double)[] {
            ("2+3*4",14), ("2^3^2",512), ("-2^2",-4), ("2^-2",.25), ("sin(30)",.5),
            ("(3+2)×6÷2",15), ("1e-3",.001), ("log(100)",2), ("sqrt(4)",2) })
            Check(Math.Abs(await Evaluate(expr) - value) < 1e-12, expr);
        foreach (var expr in new[] { "", "1/0", "2+", "1E999", "1e", "sqrt(-1)", "tan(90)", "2(3)", new string('-', 300), new string('(', 10000) })
            await RejectMath(() => Evaluate(expr), "expression rejected");
        Check(Math.Abs(await Evaluate("sin(π/2)", true)-1)<1e-12, "radians");
        var groups = await math.Groups();
        async Task<double> Unit(string text, string source, string target)
        {
            var g = groups.Single(g => g.Units.Any(u => u.Symbol == source));
            var value = await math.ConvertValue(text, g.Category, g.Units.Single(u => u.Symbol == source).Id,
                g.Units.Single(u => u.Symbol == target).Id, 6);
            return double.Parse(value.Result, System.Globalization.CultureInfo.InvariantCulture);
        }
        Check(await Unit("1.5","h","min") == 90, "hours");
        Check(await Unit("1","MiB","B") == 1048576, "MiB");
        Check(await Unit("1","MB","B") == 1000000, "MB");
        Check(await Unit("32","°F","°C") == 0, "freezing");
        await RejectMath(() => Unit("-0.1","K","°C"), "absolute zero");
        await RejectMath(() => Unit("NaN","h","min"), "invalid number");
        string Transform(string input, TextOperation kind) => ToolboxText.Transform(input, kind, default);
        string text = "中文 + 100%\n测试";
        Check(Transform(Transform(text, TextOperation.Url),TextOperation.Unescape) == text && Transform("+",TextOperation.Unescape)=="+", "URL round trip");
        Check(Transform(Transform(text, TextOperation.Base64),TextOperation.Decode64)==text, "Base64 round trip");
        Reject(() => Transform("%FF", TextOperation.Unescape), "non UTF8");
        Reject(() => Transform("%3", TextOperation.Unescape), "partial escape");
        Reject(() => Transform("/w==", TextOperation.Decode64), "binary base64");
        Reject(() => Transform("xxx", TextOperation.Decode64), "invalid Base64");
        string json = """{"b":[{"三":1,"a":9007199254740993}],"a":true}""";
        Check(Transform(Transform(json,TextOperation.Sort),TextOperation.Compact) ==
            """{"a":true,"b":[{"a":9007199254740993,"三":1}]}""","recursive sort preserves numbers and Chinese");
        Reject(() => Transform("""{"a":1,"a":2}""", TextOperation.Format), "duplicate keys");
        Reject(() => Transform(new string('[',400),TextOperation.Format), "deep input");
        Reject(() => Transform(new string('中',100000),TextOperation.Base64), "large input");
        try { Transform("{\n\"中文\": ]\n}",TextOperation.Format); throw new InvalidDataException(); }
        catch (ToolboxError e) { Check(e.Message.Contains("line 2, column 7") && e.Display(true).Contains("第 7 列"), "Chinese error location"); }

        if (Environment.GetEnvironmentVariable("FLOE_TEST_QR") is { } directory)
        {
            Directory.CreateDirectory(directory);
            int[][] capacities =
            [
                [17,32,53,78,106,134,154,192,230,271], [14,26,42,62,84,106,122,152,180,213],
                [11,20,32,46,60,74,86,108,130,151], [7,14,24,34,44,58,64,84,98,119]
            ];
            for (int level = 0; level < 4; level++)
            {
                string name = ToolboxQr.Levels[level];
                for (int v = 1; v <= 10; v++)
                {
                    int size = capacities[level][v - 1];
                    string code = ("Floe-" + name + "-").PadRight(size, (char)('a' + v));
                    File.WriteAllBytes(Path.Combine(directory, name + v + ".png"), ToolboxQr.Generate(code, level, 8, default));
                }
                File.WriteAllBytes(Path.Combine(directory, name + ".png"), ToolboxQr.Generate(text, level, 8, default));
                Reject(() => ToolboxQr.Generate(new string('a', capacities[level][9] + 1), level, 8, default), name + " over capacity");
            }
            if (await QrReadSession.Capability.Check())
            {
                string path = Path.GetFullPath(Path.Combine(directory, "H.png"));
                Check((await QrReadSession.Read(path, default)).SequenceEqual(new[] { text }), "QR read from generated PNG");
                var records = new[] { "", " ", "a\nb", "a\nb", new string('a', 8192) };
                Check(QrReadSession.Results(System.Text.Json.JsonSerializer.SerializeToElement(new { results = records }))
                    .SequenceEqual(records), "QR result boundaries");
                using var cancelled = new CancellationTokenSource();
                cancelled.Cancel();
                try { await QrReadSession.Read(path, cancelled.Token); throw new InvalidDataException("QR cancellation"); }
                catch (OperationCanceledException) { }
            }
            Reject(() => ToolboxQr.Generate("", 1, 8, default), "empty QR");
            Reject(() => ToolboxQr.Generate("test", 1, int.MaxValue, default), "invalid scale");
        }
        var temp = Directory.CreateTempSubdirectory("tool-");
        try
        {
            string path = Path.Combine(temp.FullName, "sample.txt");
            await File.WriteAllTextAsync(path, "abc");
            await using var session = new ChecksumSession();
            var keys = await session.Algorithms(default);
            Check(keys.SequenceEqual(new[] { "sha256", "sha512", "sha1", "md5", "crc32" }), "algorithms");
            async Task<ChecksumSession.Result> ReadFile(Action<int> progress, CancellationToken token)
            {
                using var input = new ChecksumSession.Input(path, "");
                var value = await session.Calculate(input, "sha256", progress, token);
                input.Verify();
                return value;
            }
            var result = await ReadFile(_ => { }, default);
            var hash = result.Hex;
            Check(hash=="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA256 abc");
            string other = new string('0',64);
            async Task Compare(string list, CheckResult outcome) =>
                Check(await session.Compare(result, list, default)==outcome, "manifest " + outcome);
            await Compare(hash.ToUpperInvariant(), CheckResult.Match);
            await Compare(other, CheckResult.Different);
            await Compare(other + "  one.md\n" + hash + " *data/sample.txt", CheckResult.Match);
            await Compare(hash + "  a/sample.txt\n" + other + " *b/sample.txt", CheckResult.Ambiguous);
            await Compare("SHA256 (x/sample.txt) = " + hash, CheckResult.Match);
            await Compare("wrong", CheckResult.Invalid);
            await Compare(other + "  none.md", CheckResult.Missing);
            await Compare("SHA-256 (x/sample.txt) = " + hash, CheckResult.Match);
            if (OperatingSystem.IsWindows()) await Compare(hash + @" *dir\SAMPLE.txt", CheckResult.Match);
            await Compare(new string('a', 131073), CheckResult.Invalid);
            await Compare("", CheckResult.None);
            foreach (var (key, expected) in new[] {
                ("sha256", hash), ("sha512", "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"),
                ("sha1", "a9993e364706816aba3e25717850c26c9cd0d89d"), ("md5", "900150983cd24fb0d6963f7d28e17f72"), ("crc32", "352441c2") })
            {
                using var sample = new ChecksumSession.Input(null, "abc");
                var value = await session.Calculate(sample, key, _ => { }, default);
                Check(value.Hex == expected && value.Size == 3, key + " text");
                Check(await session.Compare(value, expected, default) == CheckResult.Match, key + " bare digest");
                Check(await session.Compare(value, expected + " *sample.txt", default) == CheckResult.Invalid, key + " text rejects list");
            }
            using (var file = File.Create(path)) file.SetLength(128L * 1024 * 1024);
            using var stop = new CancellationTokenSource();
            try
            {
                await ReadFile(p => { if (p >= 1) stop.Cancel(); }, stop.Token);
                throw new InvalidOperationException();
            }
            catch (OperationCanceledException) { Check(stop.IsCancellationRequested,"128 MiB streaming cancellation"); }
            File.Delete(path);
            Check(!File.Exists(path), "stream released");
        }
        finally { temp.Delete(true); }
    }
}
