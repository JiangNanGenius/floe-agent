// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;
using System.Text;

namespace Floe.Windows;

internal sealed class ToolboxError(string zh, string en) : Exception(en)
{
    public string Display(bool chinese) => chinese ? zh : Message;
    internal static ToolboxError Limit() => new("内容过长，请缩短后重试。", "Input too long. Shorten it and retry.");
}

// One calculator pipe per toolbox. The Swift utility owns evaluation, units,
// precision and formatted output. Only the current edit may consume a reply.
internal sealed class ToolboxMath : IAsyncDisposable
{
    internal static readonly ToolboxCapability Capability = new("calculator");
    internal sealed record Unit(string Id, string Symbol)
    {
        public override string ToString() => Symbol;
    }
    internal sealed record Group(string Category, Unit[] Units);
    internal sealed record Answer(string Expression, string Result, string Input);
    internal sealed record Conversion(string Result, string Equation);
    private sealed record Catalog(Group[] Groups);
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly ToolboxPipe pipe = new(AppContext.BaseDirectory,"calculator");
    private readonly SemaphoreSlim gate = new(1);
    private readonly CancellationTokenSource lifetime = new();

    private static ToolboxError Error(string? reason) => reason switch
    {
        "empty" => new("请输入算式。", "Enter an expression."),
        "syntax" => new("请检查算式中的括号和符号。", "Check the parentheses and operators."),
        "divisionByZero" => new("除数不能为零。", "Cannot divide by zero."),
        "domain" => new("函数参数超出范围。", "Value outside the function domain."),
        "range" => new("结果超出范围。", "Result out of range."),
        "limit" => ToolboxError.Limit(),
        "number" => new("请输入有效数值。", "Enter a valid number."),
        "units" => new("请检查所选单位。", "Check the selected units."),
        "absoluteZero" => new("温度不能低于绝对零度。", "Temperature cannot be below absolute zero."),
        _ => new("计算未完成，请重试。", "Could not calculate. Try again.")
    };

    private async Task<T> Send<T>(object request, CancellationToken token) where T : class
    {
        await gate.WaitAsync(token);
        try
        {
            token.ThrowIfCancellationRequested();
            return await Exchange<T>(request);
        }
        finally { gate.Release(); }
    }

    private async Task<T> Exchange<T>(object request) where T : class
    {
        try
        {
            lifetime.Token.ThrowIfCancellationRequested();
            // Finish reading the outstanding frame even if the user has typed again.
            // A timeout or EOF discards the pipe, never the next request's reply.
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(6));
            using var response = await pipe.Exchange(JsonSerializer.Serialize(request),true,deadline.Token);
            var root = response.RootElement;
            if (root.TryGetProperty("error",out var error)) throw Error(error.GetString());
            return root.Deserialize<T>(Json) ?? throw new InvalidDataException();
        }
        catch (ToolboxError) { throw; }
        catch
        {
            await pipe.Stop();
            throw;
        }
    }

    internal async Task<Group[]> Groups(CancellationToken token = default)
    {
        var groups = (await Send<Catalog>(new { op="units" },token)).Groups;
        if (groups is not { Length: >0 and <=32 } ||
            groups.Any(g=>g==null || string.IsNullOrWhiteSpace(g.Category) ||
                g.Units is not { Length: >=2 and <=128 } ||
                g.Units.Any(u=>u==null || string.IsNullOrWhiteSpace(u.Id) || string.IsNullOrWhiteSpace(u.Symbol)) ||
                g.Units.Select(u=>u.Id).Distinct().Count()!=g.Units.Length) ||
            groups.Select(g=>g.Category).Distinct().Count()!=groups.Length) throw new InvalidDataException();
        return groups;
    }

    internal async Task<Answer> Evaluate(string expression, bool radians=false, string locale="en_US",
        CancellationToken token=default)
    {
        if (Encoding.UTF8.GetByteCount(expression)>1024) throw ToolboxError.Limit();
        var answer = await Send<Answer>(new { op="evaluate",expression,angleMode=radians?"radians":"degrees",locale },token);
        if (string.IsNullOrWhiteSpace(answer.Expression) || string.IsNullOrWhiteSpace(answer.Result) ||
            string.IsNullOrWhiteSpace(answer.Input)) throw new InvalidDataException();
        return answer;
    }

    internal async Task<Conversion> ConvertValue(string input, string category, string source, string target,
        int precision, string locale="en_US", CancellationToken token=default)
    {
        if (Encoding.UTF8.GetByteCount(input)>128) throw ToolboxError.Limit();
        var conversion = await Send<Conversion>(new { op="convert",input,category,source,target,precision,locale },token);
        if (string.IsNullOrWhiteSpace(conversion.Result) || string.IsNullOrWhiteSpace(conversion.Equation))
            throw new InvalidDataException();
        return conversion;
    }

    public async ValueTask DisposeAsync()
    {
        lifetime.Cancel();
        await gate.WaitAsync();
        try { await pipe.Stop(); }
        finally { gate.Release(); lifetime.Dispose(); }
    }
}
