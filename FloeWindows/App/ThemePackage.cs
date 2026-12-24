// SPDX-License-Identifier: MPL-2.0
using Avalonia.Media.Imaging;
using System.Buffers.Binary;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed record ThemePackage(DesktopTheme Theme, string? Author, string Json)
{
    private const int Limit=256*1024;
    private static readonly UTF8Encoding Strict=new(false,true);

    private static void Require(bool valid)
    {
        if (!valid) throw new InvalidDataException();
    }

    internal static ThemePackage Read(byte[] data)
    {
        Require(data.Length is >0 and <=Limit);
        var json=Strict.GetString(data);
        using var doc=JsonDocument.Parse(json,new JsonDocumentOptions { MaxDepth=4 });
        ThemeLayer[] layers=[];
        var fields=new Dictionary<string,string>(StringComparer.Ordinal);
        foreach (var field in doc.RootElement.EnumerateObject())
        {
            Require(field.Name is "format" or "version" or "id" or "name" or "light" or "dark" or "primary"
                or "secondary" or "nameEn" or "author" or "ribbonPNG" or "badgePNG" or "texturePNG" or "wash" or "surface" or "corners"
                or "motion" or "durationMs" or "interaction" or "layers" or "ambient" or "density" or "speed" or "wind");
            if (field.Name=="layers")
            {
                Require(fields.TryAdd("layers","") && field.Value.GetArrayLength()<=8);
                layers=field.Value.EnumerateArray().Select(ParseLayer).ToArray();
                continue;
            }
            string value=field.Name is "version" or "wash" or "durationMs" or "density" or "speed" or "wind" ? field.Value.GetRawText() : field.Value.GetString() ?? throw new InvalidDataException();
            Require(fields.TryAdd(field.Name,value));
        }
        Require(fields["format"]=="floe-theme" && fields["version"]=="1");
        string id=fields["id"];
        Require(id.Length<=64 && Regex.IsMatch(id,@"\A[a-z][a-z0-9_-]*(\.[a-z][a-z0-9_-]*)+\z") &&
            !id.StartsWith("floe.",StringComparison.Ordinal) && !id.StartsWith("builtin.",StringComparison.Ordinal));
        string Label(string key)
        {
            string raw=fields[key], value=raw.Trim();
            Require(Strict.GetByteCount(value) is >0 and <=96 &&
                !raw.Any(c=>char.IsControl(c) || c is '\u061C' or '\u200E' or '\u200F' or
                    >= '\u2028' and <= '\u202E' or >= '\u2066' and <= '\u2069' or '<' or '>') &&
                !Regex.IsMatch(raw,@"://|(?:javascript|data|file|vbscript):",RegexOptions.IgnoreCase|RegexOptions.CultureInvariant));
            return value;
        }
        Color Rgb(string key)
        {
            var color=fields[key];
            Require(Regex.IsMatch(color,@"\A#[0-9a-fA-F]{6}\z"));
            return Color.Parse(color);
        }
        string name=Label("name");
        Color light=Rgb("light"), dark=Rgb("dark");
        static double Luma(Color color)
        {
            static double Linear(double n) => n<=0.04045 ? n/12.92 : Math.Pow((n+0.055)/1.055,2.4);
            return 0.2126*Linear(color.R/255d)+0.7152*Linear(color.G/255d)+0.0722*Linear(color.B/255d);
        }
        Require(1.05/(Luma(light)+0.05)>=4.5 && (Luma(dark)+0.05)/(Luma(Color.Parse("#14161A"))+0.05)>=4.5);
        var en=fields.ContainsKey("nameEn") ? Label("nameEn") : name;
        var author=fields.ContainsKey("author") ? Label("author") : null;
        Color primary=Rgb("primary"), secondary=Rgb("secondary");
        int Number(string key,int fallback,int min,int max) =>
            fields.TryGetValue(key,out var text) ? Integer(text,min,max) : fallback;
        var motion=fields.GetValueOrDefault("motion","none");
        var surface=fields.GetValueOrDefault("surface","soft");
        var corners=fields.GetValueOrDefault("corners","round");
        var interaction=fields.GetValueOrDefault("interaction","none");
        Require(motion is "none" or "sway" or "pulse" or "drift");
        Require(surface is "soft" or "outline" && corners is "round" or "compact" && interaction is "none" or "glow");
        Require(motion!="none" || layers.Length==0);
        var effect=fields.GetValueOrDefault("ambient","none");
        Require(effect!="auto" && ThemeCatalog.Effects.Contains(effect));
        var density=Number("density",2,1,3);
        var speed=Number("speed",100,50,150);
        var wind=Number("wind",15,-100,100);
        var wash=Number("wash",6,0,12);
        var duration=Number("durationMs",1600,800,2400);
        Bitmap? Image(string key,int width,int height)=>fields.TryGetValue(key,out var png) ? Decode(png,width,height) : null;
        var image=Image("ribbonPNG",480,72);
        return new(new("user:"+id,name,en,light,dark,primary,secondary,image,motion,null,
            Image("badgePNG",128,128),Image("texturePNG",256,256),wash,surface=="outline",corners=="compact",
            duration,interaction=="glow",layers,effect,density,speed,wind),author,json);
    }

    private static int Integer(string text,int min,int max)
    {
        if (!int.TryParse(text,System.Globalization.NumberStyles.AllowLeadingSign,
            System.Globalization.CultureInfo.InvariantCulture,out int value) || value<min || value>max)
            throw new InvalidDataException();
        return value;
    }

    private static ThemeLayer ParseLayer(JsonElement layer)
    {
        var values=layer.EnumerateObject().ToDictionary(p=>p.Name,p=>p.Value);
        string kind=values["kind"].GetString()!;
        Require(values.Count==8 && kind is "spark" or "glow" or "snow" or "cloud");
        var hex=values["color"].GetString()!;
        Require(Regex.IsMatch(hex,@"\A#[0-9a-fA-F]{6}\z"));
        int N(string key,int min,int max) => Integer(values[key].GetRawText(),min,max);
        return new(kind,N("x",0,480),N("y",0,72),N("dx",-80,80),N("dy",-36,36),
            N("size",2,64),N("delay",0,70),Color.Parse(hex));
    }

    private static Bitmap Decode(string text,int width,int height)
    {
        Require(text.Length is >0 and <=Limit && text.Length%4==0 && !text.Any(char.IsWhiteSpace));
        var bytes=Convert.FromBase64String(text);
        Require(Convert.ToBase64String(bytes)==text && bytes.Length>=57 &&
            bytes.AsSpan(0,29).SequenceEqual(new byte[] {137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,
                0,0,(byte)(width>>8),(byte)width,0,0,(byte)(height>>8),(byte)height,8,6,0,0,0}));
        // A bitmap decoder may accept an incomplete stream. Check each chunk and
        // every scanline first, without inflating untrusted ancillary metadata.
        using var compressed=new MemoryStream();
        using var clean=new MemoryStream();
        clean.Write(bytes,0,8);
        bool ended=false, seenData=false, afterData=false, palette=false;
        for (int offset=8;offset<bytes.Length;)
        {
            int left=bytes.Length-offset;
            Require(!ended && left>=12);
            int size=BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(offset));
            Require(size>=0 && size<=left-12);
            var type=bytes.AsSpan(offset+4,4);
            foreach(byte letter in type) Require(letter is >=65 and <=90 or >=97 and <=122);
            uint crc=uint.MaxValue;
            foreach (byte b in bytes.AsSpan(offset+4,4+size))
            {
                crc^=b;
                for (int bit=0;bit<8;bit++) crc=(crc&1)==1 ? (crc>>1)^0xedb88320U : crc>>1;
            }
            Require(~crc==BinaryPrimitives.ReadUInt32BigEndian(bytes.AsSpan(offset+8+size)));
            bool keep=true;
            if (type.SequenceEqual("IHDR"u8)) Require(offset==8);
            else if (type.SequenceEqual("IDAT"u8))
            {
                Require(!afterData);
                seenData=true;
                compressed.Write(bytes,offset+8,size);
            }
            else if (type.SequenceEqual("IEND"u8)) { Require(size==0); ended=true; }
            else
            {
                if (type.SequenceEqual("PLTE"u8))
                {
                    Require(!palette && !seenData && size is >0 and <=768 && size%3==0);
                    palette=true;
                }
                else Require((type[0]&32)!=0 && !type.SequenceEqual("tRNS"u8) && !type.SequenceEqual("acTL"u8)
                    && !type.SequenceEqual("fcTL"u8) && !type.SequenceEqual("fdAT"u8));
                afterData=seenData;
                keep=false;
            }
            if (keep) clean.Write(bytes,offset,size+12);
            offset+=size+12;
        }
        Require(ended && compressed.Length>6);
        compressed.Position=0;
        using var z=new ZLibStream(compressed,CompressionMode.Decompress);
        Span<byte> line=stackalloc byte[1+width*4];
        uint a=1,bSum=0;
        for (int y=0;y<height;y++)
        {
            z.ReadExactly(line);
            Require(line[0]<=4);
            foreach (byte sample in line) { a=(a+sample)%65521; bSum=(bSum+a)%65521; }
        }
        Require(z.ReadByte()==-1 && BinaryPrimitives.ReadUInt32BigEndian(compressed.ToArray().AsSpan()[^4..])==((bSum<<16)|a));
        clean.Position=0;
        var bitmap=new Bitmap(clean);
        Require(bitmap.PixelSize==new PixelSize(width,height));
        return bitmap;
    }

    private static bool Extension(string path) => path.EndsWith(".json",StringComparison.OrdinalIgnoreCase) ||
        path.EndsWith(".floeTheme",StringComparison.OrdinalIgnoreCase);

    internal static Uri PublicSource(string address)
    {
        Require(address.Length<=2048);
        const string github="https://github.com/", raw="https://raw.githubusercontent.com/";
        bool repo=address.StartsWith(github,StringComparison.Ordinal);
        Require(repo || address.StartsWith(raw,StringComparison.Ordinal));
        string path=address[(repo?github.Length:raw.Length)..];
        if (repo && path.EndsWith('/') && path.Count(c=>c=='/')==2) path=path[..^1];
        string[] parts=path.Split('/');
        Require(parts.All(s=>s is not ("." or "..") && Regex.IsMatch(s,@"\A[A-Za-z0-9._-]+\z")));
        if (repo && parts.Length==2) return new Uri(raw+path+"/HEAD/floe-theme.json");
        Require(parts.Length>=(repo?5:4) && (!repo || parts[2]=="blob") &&
            (parts[^1].EndsWith(".floeTheme",StringComparison.Ordinal) || parts[^1].EndsWith(".json",StringComparison.Ordinal)));
        return new Uri(raw+(repo ? string.Join('/',parts.Where((_,i)=>i!=2)) : path));
    }

    private static async Task<byte[]> ReadLimited(Stream source,CancellationToken token)
    {
        var bytes=new byte[Limit+1];
        int size=await source.ReadAtLeastAsync(bytes,bytes.Length,false,token);
        Require(size<=Limit);
        return bytes[..size];
    }

    internal static async Task<byte[]> FromFile(string path,CancellationToken token)
    {
        Require(Extension(path) && Path.IsPathFullyQualified(path) && !new Uri(path).IsUnc &&
            (File.GetAttributes(path)&(FileAttributes.Directory|FileAttributes.ReparsePoint|FileAttributes.Device))==0);
        await using var file=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read,8192,FileOptions.Asynchronous);
        Require(file.CanSeek && file.Length is >0 and <=Limit);
        return await ReadLimited(file,token);
    }

    internal static async Task<byte[]> Download(string address,CancellationToken token)
    {
        using var client=new HttpClient(new SocketsHttpHandler { AllowAutoRedirect=false, UseCookies=false,
            Credentials=null, UseProxy=false, ConnectTimeout=TimeSpan.FromSeconds(6), MaxResponseHeadersLength=32 });
        return await Fetch(client,address,token);
    }

    internal static async Task<byte[]> Fetch(HttpClient client,string address,CancellationToken token)
    {
        using var budget=CancellationTokenSource.CreateLinkedTokenSource(token);
        budget.CancelAfter(TimeSpan.FromSeconds(15));
        using var result=await client.GetAsync(PublicSource(address),HttpCompletionOption.ResponseHeadersRead,budget.Token);
        Require(result.StatusCode==HttpStatusCode.OK && result.Content.Headers.ContentLength is not >Limit);
        using var stream=await result.Content.ReadAsStreamAsync(budget.Token);
        return await ReadLimited(stream,budget.Token);
    }
}
