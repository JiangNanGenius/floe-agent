// SPDX-License-Identifier: MPL-2.0
using System.Buffers.Binary;
using Avalonia.Media.Imaging;
using Avalonia.Platform;
using SkiaSharp;

namespace Floe.Windows;

// File and graphics adapter. The Swift frame is the sole source of annotations.
internal sealed class PhotoDrawing : IDisposable
{
    private readonly SKBitmap pixels;
    internal int Width => pixels.Width;
    internal int Height => pixels.Height;
    internal Guid Id { get; }=Guid.NewGuid();
    private PhotoDrawing(SKBitmap image) => pixels=image;
    public void Dispose() => pixels.Dispose();

    // Skia defaults invalid EXIF orientations to TopLeft. Reject them rather
    // than measuring against the wrong axes. Never decode metadata payloads.
    private static int? Orientation(ReadOnlySpan<byte> file,bool jpeg)
    {
        int? orientation=null;
        int i=jpeg ? 2 : 8;
        while (i<file.Length)
        {
            ReadOnlySpan<byte> tiff;
            if (jpeg)
            {
                while (i<file.Length && file[i]==255) i++;
                if (i>=file.Length) throw new InvalidDataException();
                byte marker=file[i++];
                if (marker is 0xda or 0xd9) break;
                if (marker is 0x01 or >=0xd0 and <=0xd8) continue;
                int n=BinaryPrimitives.ReadUInt16BigEndian(file[i..]);
                if (n<2 || n>file.Length-i) throw new InvalidDataException();
                var payload=file.Slice(i+2,n-2);
                i+=n;
                if (marker!=0xe1 || !payload.StartsWith("Exif\0\0"u8)) continue;
                tiff=payload[6..];
            }
            else
            {
                int n=BinaryPrimitives.ReadInt32BigEndian(file[i..]);
                if (n<0 || n>file.Length-i-12) throw new InvalidDataException();
                var kind=file.Slice(i+4,4);
                var payload=file.Slice(i+8,n);
                i+=n+12;
                if (kind.SequenceEqual("IEND"u8)) break;
                if (kind.SequenceEqual("acTL"u8)) throw new InvalidDataException();
                if (!kind.SequenceEqual("eXIf"u8)) continue;
                tiff=payload;
            }
            bool le=tiff.StartsWith("II"u8);
            if (!le && !tiff.StartsWith("MM"u8)) throw new InvalidDataException();
            static int Short(ReadOnlySpan<byte> s,bool little) => little
                ? BinaryPrimitives.ReadUInt16LittleEndian(s) : BinaryPrimitives.ReadUInt16BigEndian(s);
            static int Long(ReadOnlySpan<byte> s,bool little) => little
                ? BinaryPrimitives.ReadInt32LittleEndian(s) : BinaryPrimitives.ReadInt32BigEndian(s);
            if (Short(tiff[2..],le)!=42) throw new InvalidDataException();
            int offset=Long(tiff[4..],le);
            if (offset<8 || offset>tiff.Length-2) throw new InvalidDataException();
            int count=Short(tiff[offset..],le);
            if (count>(tiff.Length-offset-2)/12) throw new InvalidDataException();
            for (int j=0;j<count;j++)
            {
                var field=tiff.Slice(offset+2+12*j,12);
                if (Short(field,le)!=0x112) continue;
                int value=Short(field[8..],le);
                if (orientation!=null || Short(field[2..],le)!=3 || Long(field[4..],le)!=1 || value is <1 or >8)
                    throw new InvalidDataException();
                orientation=value;
            }
        }
        return orientation;
    }

    // Decode() has already applied the file orientation and composited onto white.
    internal byte[] Luminance(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        using var gray = pixels.Copy(SKColorType.Gray8) ?? throw new InvalidDataException();
        var bytes = new byte[checked(Width * Height)];
        IntPtr start = gray.GetPixels();
        if (start == IntPtr.Zero || gray.RowBytes < Width) throw new InvalidDataException();
        for (int y = 0; y < Height; ++y)
        {
            token.ThrowIfCancellationRequested();
            System.Runtime.InteropServices.Marshal.Copy(start + y * gray.RowBytes, bytes, y * Width, Width);
        }
        return bytes;
    }

    internal int RowBytes => pixels.RowBytes;
    internal void DrawPage(SKCanvas canvas, SKRect bounds) => canvas.DrawBitmap(pixels,bounds);
    internal static PhotoDrawing Decode(byte[] bytes, bool preserveAlpha=false)
    {
        if (bytes.Length is 0 or >CreativeStorage.MaxBytes) throw new InvalidDataException();
        using var data=new MemoryStream(bytes,false);
        using var codec=SKCodec.Create(data) ?? throw new InvalidDataException();
        int w=codec.Info.Width,h=codec.Info.Height;
        if (codec.EncodedFormat is not (SKEncodedImageFormat.Png or SKEncodedImageFormat.Jpeg) ||
            w is <1 or >4096 || h is <1 or >4096 || (long)w*h>8_000_000 || codec.FrameCount>1)
            throw new InvalidDataException();
        int direction=Orientation(bytes,codec.EncodedFormat==SKEncodedImageFormat.Jpeg) ?? (int)codec.EncodedOrigin;
        using var original=new SKBitmap(w,h);
        if (original.GetPixels()==IntPtr.Zero || codec.GetPixels(original.Info,original.GetPixels())!=SKCodecResult.Success)
            throw new InvalidDataException();
        var upright=new SKBitmap(direction>=5?h:w,direction>=5?w:h);
        try
        {
            using var canvas=new SKCanvas(upright);
            canvas.Clear(preserveAlpha ? SKColors.Transparent : SKColors.White);
            switch (direction)
            {
                case 1: break;
                case 2: canvas.Translate(w,0); canvas.Scale(-1,1); break;
                case 3: canvas.Translate(w,h); canvas.RotateDegrees(180); break;
                case 4: canvas.Translate(0,h); canvas.Scale(1,-1); break;
                case 5: canvas.RotateDegrees(90); canvas.Scale(1,-1); break;
                case 6: canvas.Translate(h,0); canvas.RotateDegrees(90); break;
                case 7: canvas.Translate(h,w); canvas.RotateDegrees(90); canvas.Scale(-1,1); break;
                case 8: canvas.Translate(0,w); canvas.RotateDegrees(-90); break;
                default: throw new InvalidDataException();
            }
            canvas.DrawBitmap(original,0,0);
            return new PhotoDrawing(upright);
        }
        catch { upright.Dispose(); throw; }
    }

    internal Bitmap Thumbnail()
    {
        double scale=Math.Min(1,1024d/Math.Max(Width,Height));
        int width=Math.Max(1,(int)Math.Round(Width*scale)),height=Math.Max(1,(int)Math.Round(Height*scale));
        using var bitmap=new SKBitmap(width,height);
        using var canvas=new SKCanvas(bitmap);
        canvas.Clear(SKColors.Transparent);
        DrawPage(canvas,SKRect.Create(width,height));
        canvas.Flush();
        using var image=SKImage.FromBitmap(bitmap);
        using var png=image.Encode(SKEncodedImageFormat.Png,100) ?? throw new IOException();
        using var stream=png.AsStream();
        return new Bitmap(stream);
    }

    internal WriteableBitmap Preview(PhotoSession.Frame frame,Size view,double density)
    {
        var size=new PixelSize(Math.Clamp((int)Math.Ceiling(view.Width*density),1,4096),
            Math.Clamp((int)Math.Ceiling(view.Height*density),1,4096));
        var image=new WriteableBitmap(size,new Vector(96,96),PixelFormat.Bgra8888,AlphaFormat.Premul);
        try
        {
            using var map=image.Lock();
            using var surface=SKSurface.Create(new SKImageInfo(size.Width,size.Height,SKColorType.Bgra8888,
                SKAlphaType.Premul),map.Address,map.RowBytes) ?? throw new IOException();
            var canvas=surface.Canvas;
            canvas.Scale((float)(size.Width/view.Width),(float)(size.Height/view.Height));
            Paint(canvas,frame,frame.Transform,view);
            canvas.Flush();
            return image;
        }
        catch { image.Dispose(); throw; }
    }

    internal SKBitmap Annotated(PhotoSession.Frame frame)
    {
        if (!frame.CanExportPNG) throw new InvalidOperationException();
        double scale=Math.Min(1,2048d/Math.Max(Width,Height));
        int w=Math.Max(1,(int)Math.Round(Width*scale)),h=Math.Max(1,(int)Math.Round(Height*scale));
        var output=new SKBitmap(w,h);
        try
        {
            using var canvas=new SKCanvas(output);
            Paint(canvas,frame,new(scale,new(0,0)),new Size(w,h));
            return output;
        }
        catch { output.Dispose(); throw; }
    }

    private void Paint(SKCanvas canvas,PhotoSession.Frame frame,PhotoSession.Transform map,Size bounds)
    {
        if (frame.ImageID!=Id) throw new InvalidOperationException();
        canvas.Clear(new SKColor(30,34,40));
        float X(PhotoSession.XY point) => (float)(map.Offset.X+point.X*map.Scale);
        float Y(PhotoSession.XY point) => (float)(map.Offset.Y+point.Y*map.Scale);
        using var brush=new SKPaint { IsAntialias=true, FilterQuality=SKFilterQuality.Low, TextSize=13 };
        canvas.DrawBitmap(pixels,SKRect.Create((float)map.Offset.X,(float)map.Offset.Y,
            (float)(Width*map.Scale),(float)(Height*map.Scale)),brush);
        foreach (var p in frame.Primitives)
        {
            float x=X(p.A),y=Y(p.A);
            var ink=p.Role=="reference" ? new SKColor(255,182,55) : new SKColor(68,223,240);
            brush.Color=new SKColor(14,26,40,225);
            switch (p.Kind)
            {
                case "segment" when p.B is { } end:
                    brush.StrokeWidth=4;
                    canvas.DrawLine(x,y,X(end),Y(end),brush);
                    brush.Color=ink; brush.StrokeWidth=2;
                    canvas.DrawLine(x,y,X(end),Y(end),brush);
                    break;
                case "marker":
                    canvas.DrawCircle(x,y,5,brush);
                    brush.Color=ink;
                    canvas.DrawCircle(x,y,3.5f,brush);
                    break;
                case "label" when p.Text is { } label:
                    float width=brush.MeasureText(label)+12;
                    x=Math.Clamp(x-width/2,0,Math.Max(0,(float)bounds.Width-width));
                    y=Math.Clamp(y-24,0,Math.Max(0,(float)bounds.Height-21));
                    canvas.DrawRoundRect(SKRect.Create(x,y,width,21),5,5,brush);
                    brush.Color=SKColors.White;
                    canvas.DrawText(label,x+6,y+15,brush);
                    break;
                default: throw new InvalidDataException();
            }
        }
    }
}
