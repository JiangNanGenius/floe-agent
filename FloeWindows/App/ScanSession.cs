// SPDX-License-Identifier: MPL-2.0
using System.Text.Json;

namespace Floe.Windows;

// Page order and PDF dimensions are Swift results. Only the UI owns pixels.
internal sealed class ScanSession : IAsyncDisposable
{
    internal sealed record Page(Guid Id,int Width,int Height,double PageWidth,double PageHeight);
    internal sealed record Ticket(Guid RequestID,string Format,Guid[] PageIDs);
    internal sealed record Frame(Guid Revision,Page[] Pages,Ticket? Export);
    internal sealed class Rejected(string reason) : Exception { internal string Reason => reason; }
    internal static readonly ToolboxCapability Capability=new("scanDocument");
    internal static bool Available => Capability.Available;
    private static readonly JsonSerializerOptions Json=new(JsonSerializerDefaults.Web);
    private readonly ToolboxPipe pipe=new(AppContext.BaseDirectory,"scanDocument");
    private readonly SemaphoreSlim gate=new(1);
    private bool disconnected;
    internal Frame? Current { get; private set; }
    internal bool Interrupted => disconnected;

    internal async Task<Frame> Send(string op,object? arguments=null)
    {
        if (disconnected || !gate.Wait(0)) throw new InvalidOperationException();
        try
        {
            var payload=arguments==null ? new Dictionary<string,object>() :
                JsonSerializer.SerializeToElement(arguments).EnumerateObject().ToDictionary(p=>p.Name,p=>(object)p.Value);
            payload.Add("op",op);
            if (op!="read") payload.Add("revision",Current?.Revision ?? throw new InvalidOperationException());
            using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(5));
            using var doc=await pipe.Exchange(JsonSerializer.Serialize(payload),Current==null && op=="read",timeout.Token);
            if (doc.RootElement.TryGetProperty("error",out var error)) throw new Rejected(error.GetString()??"invalid");
            var reply=doc.RootElement.Deserialize<Frame>(Json) ?? throw new IOException();
            if (reply.Revision==Guid.Empty || reply.Pages.Length>24 ||
                reply.Pages.Select(p=>p.Id).Distinct().Count()!=reply.Pages.Length ||
                reply.Pages.Any(p=>p.Id==Guid.Empty || p.Width is <1 or >4096 || p.Height is <1 or >4096 ||
                    !double.IsFinite(p.PageWidth) || !double.IsFinite(p.PageHeight) ||
                    p.PageWidth is <1 or >3000000 || p.PageHeight is <1 or >3000000) ||
                (reply.Export!=null)!=(op is "prepare" or "claim")) throw new IOException();
            if (Current is { } old)
            {
                bool changes=op is "append" or "move" or "remove";
                if (changes==(reply.Revision==old.Revision) ||
                    !changes && !reply.Pages.SequenceEqual(old.Pages)) throw new IOException();
                if (op=="append" && (reply.Pages.Length!=old.Pages.Length+1 ||
                    !reply.Pages.SkipLast(1).SequenceEqual(old.Pages))) throw new IOException();
                if (op is "move" or "remove" && (reply.Pages.Length!=old.Pages.Length-(op=="remove"?1:0) ||
                    reply.Pages.Except(old.Pages).Any())) throw new IOException();
            }
            else if (reply.Pages.Length!=0) throw new IOException();
            if (reply.Export is { } plan)
            {
                if (plan.RequestID==Guid.Empty || plan.Format is not ("pdf" or "png") ||
                    plan.PageIDs.Length==0 || plan.Format=="png" && plan.PageIDs.Length!=1 ||
                    plan.Format=="pdf" && !plan.PageIDs.SequenceEqual(reply.Pages.Select(p=>p.Id)) ||
                    plan.PageIDs.Any(id=>!reply.Pages.Any(p=>p.Id==id))) throw new IOException();
                if (op=="claim" && (Current?.Export is not { } prior || plan.RequestID!=prior.RequestID ||
                    plan.Format!=prior.Format || !plan.PageIDs.SequenceEqual(prior.PageIDs))) throw new IOException();
            }
            Current=reply;
            return reply;
        }
        catch (Rejected) { throw; }
        catch
        {
            disconnected=true;
            await pipe.Stop();
            throw;
        }
        finally { gate.Release(); }
    }

    public async ValueTask DisposeAsync()
    {
        disconnected=true;
        await gate.WaitAsync();
        try { await pipe.Stop(); }
        finally { gate.Release(); }
    }
}
