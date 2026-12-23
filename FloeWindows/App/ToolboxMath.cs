// SPDX-License-Identifier: MPL-2.0
using System.Globalization;

namespace Floe.Windows;

internal sealed class ToolboxError(string zh, string en) : Exception(en)
{
    public string Display(bool chinese) => chinese ? zh : Message;
    internal static ToolboxError Limit() => new("内容过长，请缩短后重试。", "Input too long. Shorten it and retry.");
}

internal static class ToolboxMath
{
    internal sealed record Unit(string Symbol, double Factor, double Offset = 0)
    {
        public override string ToString() => Symbol;
    }
    internal sealed record Group(string Zh, string En, Unit[] Units);
    internal static readonly Group[] Groups =
    [
        new("长度", "Length", [new("mm", .001), new("cm", .01), new("m", 1), new("km", 1000),
            new("in", .0254), new("ft", .3048), new("yd", .9144), new("mi", 1609.344)]),
        new("面积", "Area", [new("mm²", 1e-6), new("cm²", .0001), new("m²", 1), new("km²", 1e6),
            new("ha", 10000), new("ft²", .09290304), new("ac", 4046.8564224)]),
        new("体积", "Volume", [new("mL", .001), new("L", 1), new("cm³", .001), new("m³", 1000),
            new("ft³", 28.316846592), new("US gal", 3.785411784)]),
        new("温度", "Temperature", [new("°C", 1), new("°F", 5d / 9, -160d / 9), new("K", 1, -273.15)]),
        new("压力", "Pressure", [new("Pa", 1), new("kPa", 1000), new("bar", 100000), new("atm", 101325),
            new("psi", 6894.757293168), new("mmHg", 133.322387415)]),
        new("质量", "Mass", [new("mg", 1e-6), new("g", .001), new("kg", 1), new("t", 1000),
            new("oz", .028349523125), new("lb", .45359237)]),
        new("速度", "Speed", [new("m/s", 1), new("km/h", 1d / 3.6), new("mph", .44704), new("kn", 1852d / 3600), new("ft/s", .3048)]),
        new("时间", "Time", [new("ms", .001), new("s", 1), new("min", 60), new("h", 3600), new("d", 86400), new("wk", 604800)]),
        new("数据容量", "Data size", [new("bit", .125), new("B", 1), new("kB", 1e3), new("MB", 1e6),
            new("GB", 1e9), new("TB", 1e12), new("KiB", 1024), new("MiB", 1048576), new("GiB", 1073741824), new("TiB", 1099511627776)])
    ];

    internal static double ConvertValue(string input, Group group, Unit source, Unit target)
    {
        if (input.Length > 128 || !double.TryParse(input.Replace('−','-'), NumberStyles.Float,
            CultureInfo.InvariantCulture, out var value) || !double.IsFinite(value) ||
            !group.Units.Contains(source) || !group.Units.Contains(target))
            throw new ToolboxError("请输入有效数值。", "Enter a valid number.");
        if (group.En == "Temperature" && value < (source.Symbol switch { "°F" => -459.67, "°C" => -273.15, _ => 0 }))
            throw new ToolboxError("温度不能低于绝对零度。", "Temperature cannot fall below absolute zero.");
        if (source == target) return value;
        var result = Finite((value * source.Factor + source.Offset - target.Offset) / target.Factor);
        return group.En == "Temperature" && Math.Abs(result) < 1e-13 ? 0 : result;
    }

    internal static string Show(double value) => (value == 0 ? 0 : value).ToString("G15", CultureInfo.InvariantCulture);
    private static double Finite(double value) => double.IsFinite(value) ? value :
        throw new ToolboxError("结果超出范围。", "Result out of range.");
    internal static double Evaluate(string input, bool radians = false)
    {
        if (string.IsNullOrWhiteSpace(input)) throw new ToolboxError("请输入算式。", "Enter an expression.");
        if (input.Length > 2048) throw ToolboxError.Limit();
        return new Parser(input.Replace('−','-').Replace('×','*').Replace('÷','/').Replace("π","pi"), radians).Read();
    }

    // Right-associative powers bind more tightly than a unary sign. All
    // recursion, including unary signs and function calls, passes the same guard.
    private sealed class Parser(string text, bool radians)
    {
        private int at;
        private char Current => at < text.Length ? text[at] : '\0';
        private ToolboxError Syntax() => new($"请检查第 {at + 1} 个字符附近的算式。", $"Check the expression near character {at + 1}.");
        private void Space() { while (char.IsWhiteSpace(Current)) at++; }
        private bool Eat(char c) { Space(); if (Current != c) return false; at++; return true; }
        internal double Read()
        {
            double answer = Expression(0, 0);
            Space();
            return at == text.Length ? answer : throw Syntax();
        }

        private double Expression(int minimum, int depth)
        {
            if (depth > 48) throw ToolboxError.Limit();
            Space();
            double left;
            if (Eat('-')) left = -Expression(3, depth + 1);
            else if (Eat('+')) left = Expression(3, depth + 1);
            else if (Eat('(')) { left = Expression(0, depth + 1); if (!Eat(')')) throw Syntax(); }
            else if (char.IsAsciiLetter(Current))
            {
                int start = at;
                while (char.IsAsciiLetter(Current)) at++;
                var name = text[start..at].ToLowerInvariant();
                if (name == "pi") left = Math.PI;
                else if (name == "e") left = Math.E;
                else
                {
                    if (!Eat('(')) throw Syntax();
                    double x = Expression(0, depth + 1);
                    if (!Eat(')')) throw Syntax();
                    double angle = radians ? x : x * (Math.PI / 180);
                    double scale = radians ? 1 : 180 / Math.PI;
                    left = name switch
                    {
                        "sqrt" => Math.Sqrt(x), "cbrt" => Math.Cbrt(x), "log" => Math.Log10(x),
                        "ln" => Math.Log(x), "exp" => Math.Exp(x), "sin" => Math.Sin(angle),
                        "cos" => Math.Cos(angle), "tan" when Math.Abs(Math.Cos(angle)) > 1e-14 => Math.Tan(angle),
                        "tan" => double.NaN, "asin" => Math.Asin(x) * scale,
                        "acos" => Math.Acos(x) * scale, "atan" => Math.Atan(x) * scale,
                        _ => throw Syntax()
                    };
                    if (!double.IsFinite(left)) throw new ToolboxError("函数参数超出范围。", "Value outside the function domain.");
                }
            }
            else
            {
                int start = at;
                while (char.IsAsciiDigit(Current)) at++;
                if (Current == '.') { at++; while (char.IsAsciiDigit(Current)) at++; }
                if (Current is 'e' or 'E')
                {
                    at++;
                    if (Current is '+' or '-') at++;
                    while (char.IsAsciiDigit(Current)) at++;
                }
                if (!double.TryParse(text.AsSpan(start, at - start), NumberStyles.Float, CultureInfo.InvariantCulture, out left)) throw Syntax();
                Finite(left);
            }
            while (true)
            {
                Space();
                char op = Current;
                int precedence = op switch { '+' or '-' => 1, '*' or '/' => 2, '^' => 4, _ => -1 };
                if (precedence < minimum) return left;
                at++;
                double right = Expression(op == '^' ? precedence : precedence + 1, depth + 1);
                left = Finite(op switch
                {
                    '+' => left + right, '-' => left - right, '*' => left * right,
                    '/' when right == 0 => throw new ToolboxError("除数不能为零。", "Cannot divide by zero."),
                    '/' => left / right, _ => Math.Pow(left, right)
                });
            }
        }
    }
}
