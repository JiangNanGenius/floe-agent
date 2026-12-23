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
        foreach (var (expr, value) in new (string, double)[] {
            ("2+3*4",14), ("2^3^2",512), ("-2^2",-4), ("2^-2",.25), ("sin(30)",.5),
            ("(3+2)×6÷2",15), ("1e-3",.001), ("log(100)",2), ("sqrt(4)",2) })
            Check(Math.Abs(ToolboxMath.Evaluate(expr) - value) < 1e-12, expr);
        foreach (var expr in new[] { "", "1/0", "2+", "1E999", "1e", "sqrt(-1)", "tan(90)", "2(3)", new string('-', 300), new string('(', 10000) })
            Reject(() => ToolboxMath.Evaluate(expr), "expression rejected");
        Check(Math.Abs(ToolboxMath.Evaluate("sin(π/2)", true)-1)<1e-12, "radians");
        double Unit(string text, string source, string target)
        {
            var g = ToolboxMath.Groups.Single(g => g.Units.Any(u => u.Symbol == source));
            return ToolboxMath.ConvertValue(text, g, g.Units.Single(u => u.Symbol == source), g.Units.Single(u => u.Symbol == target));
        }
        Check(Unit("1.5","h","min") == 90, "hours");
        Check(Unit("1","MiB","B") == 1048576, "MiB");
        Check(Unit("1","MB","B") == 1000000, "MB");
        Check(Unit("32","°F","°C") == 0, "freezing");
        Reject(() => Unit("-0.1","K","°C"), "absolute zero");
        Reject(() => Unit("NaN","h","min"), "invalid number");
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
            Reject(() => ToolboxQr.Generate("", 1, 8, default), "empty QR");
            Reject(() => ToolboxQr.Generate("test", 1, int.MaxValue, default), "invalid scale");
        }
        var temp = Directory.CreateTempSubdirectory("tool-");
        try
        {
            string path = Path.Combine(temp.FullName, "sample.txt");
            await File.WriteAllTextAsync(path, "abc");
            var hash = await ToolboxText.Hash(path, _ => { }, default);
            Check(hash=="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA256 abc");
            string other = new string('0',64);
            void Compare(string list, CheckResult outcome) =>
                Check(ToolboxText.Compare(hash,"sample.txt",list)==outcome, "manifest " + outcome);
            Compare(hash.ToUpperInvariant(), CheckResult.Match);
            Compare(other, CheckResult.Different);
            Compare(other + "  one.md\n" + hash + " *data/sample.txt", CheckResult.Match);
            Compare(hash + "  a/sample.txt\n" + other + " *b/sample.txt", CheckResult.Ambiguous);
            Compare("SHA256 (x/sample.txt) = " + hash, CheckResult.Match);
            Compare("wrong", CheckResult.Invalid);
            Compare(other + "  none.md", CheckResult.Missing);
            using (var file = File.Create(path)) file.SetLength(128L * 1024 * 1024);
            using var stop = new CancellationTokenSource();
            try
            {
                await ToolboxText.Hash(path, p => { if (p >= 1) stop.Cancel(); }, stop.Token);
                throw new InvalidOperationException();
            }
            catch (OperationCanceledException) { Check(stop.IsCancellationRequested,"128 MiB streaming cancellation"); }
            File.Delete(path);
            Check(!File.Exists(path), "stream released");
        }
        finally { temp.Delete(true); }
    }
}
