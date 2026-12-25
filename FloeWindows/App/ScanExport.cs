// SPDX-License-Identifier: MPL-2.0
using Floe.Windows.Host;
using SkiaSharp;

namespace Floe.Windows;

internal static class ScanExport
{
    private const int Limit=64*1024*1024;
    internal sealed class Unverified : IOException;

    internal static byte[] Encode(ScanSession.Frame frame,IReadOnlyDictionary<Guid,PhotoDrawing> images,
        CancellationToken ct)
    {
        var plan=frame.Export ?? throw new InvalidDataException();
        using var stream=new MemoryStream();
        using var document=plan.Format=="pdf" ? SKDocument.CreatePdf(stream) ?? throw new IOException() : null;
        foreach (Guid id in plan.PageIDs)
        {
            ct.ThrowIfCancellationRequested();
            var page=frame.Pages.Single(p=>p.Id==id);
            var image=images[id];
            if (page.Width!=image.Width || page.Height!=image.Height) throw new InvalidDataException();
            if (document!=null)
            {
                float width=(float)page.PageWidth,height=(float)page.PageHeight;
                var canvas=document.BeginPage(width,height) ?? throw new IOException();
                canvas.Clear(SKColors.White);
                image.DrawPage(canvas,SKRect.Create(width,height));
                document.EndPage();
            }
            else
            {
                using var bitmap=new SKBitmap(page.Width,page.Height);
                using var canvas=new SKCanvas(bitmap);
                canvas.Clear(SKColors.Transparent);
                image.DrawPage(canvas,SKRect.Create(page.Width,page.Height));
                canvas.Flush();
                using var png=SKImage.FromBitmap(bitmap);
                using var bytes=png.Encode(SKEncodedImageFormat.Png,100) ?? throw new IOException();
                bytes.SaveTo(stream);
            }
            if (stream.Length>Limit) throw new InvalidDataException();
        }
        document?.Close();
        ct.ThrowIfCancellationRequested();
        if (stream.Length is <1 or >Limit) throw new InvalidDataException();
        return stream.ToArray();
    }

    // The save picker belongs to the toolbox. The selected parent and file
    // must still be the ones verified before staging, through publication.
    internal static async Task<bool> Publish(FileInfo file,byte[] bytes,Func<bool> current,Func<Task> claim)
    {
        if (bytes.Length is <1 or >Limit || !current()) return false;
        var parent=file.DirectoryName ?? throw new IOException();
        var stamp=ProjectGrant.RootStamp(parent);
        var guard=new WorkspaceGuard(parent);
        var path=guard.Resolve(file.Name,true);
        if (!WorkspaceFolder.Paths.Equals(path,file.FullName) || File.Exists(path) || Directory.Exists(path))
            throw new IOException();
        var temp=guard.Resolve("floe-"+Guid.NewGuid().ToString("N")+".tmp",true);
        bool staged=false;
        void Validate(string name)
        {
            if (ProjectGrant.RootStamp(parent)!=stamp) throw new IOException();
            guard.EnsureChainCheckForCommit(name);
        }
        async Task Verify(string name)
        {
            Validate(name);
            using var stream=new FileStream(name,FileMode.Open,FileAccess.Read,FileShare.Read,65536,true);
            if (!Runtime.WorkspaceHandleMatches(stream,name) || stream.Length!=bytes.Length) throw new IOException();
            byte[] buffer=new byte[65536];
            for (int i=0;i<bytes.Length;i+=buffer.Length)
            {
                int n=Math.Min(buffer.Length,bytes.Length-i);
                await stream.ReadExactlyAsync(buffer.AsMemory(0,n));
                if (!buffer.AsSpan(0,n).SequenceEqual(bytes.AsSpan(i,n))) throw new IOException();
            }
            Validate(name);
            if (stream.Length!=bytes.Length || !Runtime.WorkspaceHandleMatches(stream,name)) throw new IOException();
        }
        try
        {
            Validate(temp);
            await using (var stream=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None,65536,true))
            {
                staged=true;
                if (!Runtime.WorkspaceHandleMatches(stream,temp)) throw new IOException();
                await stream.WriteAsync(bytes);
                await stream.FlushAsync();
            }
            await Verify(temp);
            if (!current()) return false;
            await claim();
            if (!current()) return false;
            await Verify(temp);
            if (!current()) return false;
            Validate(path);
            Validate(temp);
            File.Move(temp,path,false);
            staged=false;
            try { await Verify(path); }
            catch (Exception ex) when (ex is not OutOfMemoryException) { throw new Unverified(); }
            return true;
        }
        finally
        {
            if (staged)
            {
                try { Validate(temp); File.Delete(temp); }
                catch (Exception ex) when (ex is not OutOfMemoryException) { }
            }
        }
    }
}
