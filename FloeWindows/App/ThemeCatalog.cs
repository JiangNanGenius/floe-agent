// SPDX-License-Identifier: MPL-2.0
using Avalonia.Media.Imaging;
using System.Text;
using System.Text.RegularExpressions;

namespace Floe.Windows;

internal sealed record ThemeLayer(string Kind,int X,int Y,int Dx,int Dy,int Size,int Delay,Color Color);

internal sealed record DesktopTheme(string Key, string Zh, string En, Color Light, Color Dark,
    Color Primary, Color Secondary, IImage? Ribbon, string Motion="none", int? Holiday=null,
    IImage? Badge=null,IImage? Texture=null,int Wash=6,bool Outline=false,bool Compact=false,
    int Duration=1600,bool Glow=false,ThemeLayer[]? Layers=null,
    string Ambient="none",int Density=2,int Speed=100,int Wind=15)
{
    public string Name(bool chinese) => chinese ? Zh : En;
    internal static readonly DesktopTheme Floe = new("floe","Floe","Floe",Color.Parse("#1468D9"),
        Color.Parse("#619AFF"), Color.Parse("#3675EF"), Color.Parse("#619AFF"), null);
}

internal sealed class ThemeCatalog
{
    private static readonly string[] SeasonalEffects=[
        "fireworks","snow","fireworks","fireworks","fireflies","hearts","petals","none","petals","confetti",
        "petals","confetti","confetti","fireflies","meteors","fireflies","fireworks","leaves","fireflies",
        "leaves","snow","snow","snow","fireworks","petals"
    ];
    internal static readonly string[] Effects=["auto","none","snow","petals","leaves","fireflies","confetti","fireworks","meteors","hearts"];

    internal static string Effect(DesktopTheme theme,string? preference)
    {
        if (theme.Holiday==7 || preference=="none") return "none";
        if (theme.Holiday!=null || preference=="auto" || !Effects.Contains(preference)) return theme.Ambient;
        return preference!;
    }

    private readonly Dictionary<int,DesktopTheme> dates = [];
    internal readonly List<DesktopTheme> Daily = [DesktopTheme.Floe];
    internal static readonly Lazy<ThemeCatalog> BuiltIn = new(() =>
    {
        try
        {
            using var table = HolidayCalendar.Open("colors.csv");
            using var image = HolidayCalendar.Open("ribbons.png");
            if (image.Length > 4194304 || table.Length > 16384) throw new InvalidDataException();
            var atlas = new Bitmap(image);
            if (atlas.PixelSize != new PixelSize(480,2088)) { atlas.Dispose(); throw new InvalidDataException(); }
            return new ThemeCatalog(table,atlas);
        }
        catch (Exception error) when (error is not OutOfMemoryException) { return new ThemeCatalog(); }
    });

    private ThemeCatalog() { }
    private ThemeCatalog(Stream table, Bitmap atlas)
    {
        HashSet<string> keys = ["floe"];
        using var rows = new StreamReader(table,new UTF8Encoding(false,true));
        static Color Read(string hex) => Regex.IsMatch(hex,@"\A[A-F0-9]{6}\z") ?
            Color.Parse("#"+hex) : throw new InvalidDataException();
        for (int slot=0; slot<29; slot++)
        {
            var f=rows.ReadLine()?.Split(',');
            if (f is not { Length:9 } || f[0]!=slot.ToString(System.Globalization.CultureInfo.InvariantCulture) ||
                !Regex.IsMatch(f[1],@"\A[a-z][a-z_0-9]*\z") || !keys.Add(f[1]) ||
                f[6] is not ("none" or "drift" or "pulse" or "sway") ||
                (slot>=25 || slot==7) && f[6]!="none" || f[7].Length==0 || f[8].Length==0)
                throw new InvalidDataException();
            var ribbon=new CroppedBitmap { Source=atlas, SourceRect=new PixelRect(0,slot*72,480,72) };
            var item=new DesktopTheme(f[1],f[7],f[8],Read(f[2]),Read(f[3]),Read(f[4]),Read(f[5]),ribbon,
                f[6],slot<25 ? slot:null,Duration:f[1] switch
                { "spring_festival"=>1900,"mid_autumn"=>2250,"christmas_eve"=>2100,_=>1600 },
                Ambient:slot<25?SeasonalEffects[slot]:"none");
            if (slot<25) dates.Add(slot,item);
            else Daily.Add(item);
        }
        if (rows.ReadLine()!=null) throw new InvalidDataException();
    }

    internal DesktopTheme Select(string? key, IEnumerable<ThemePackage> packages)
        => Daily.FirstOrDefault(t=>t.Key==key) ?? packages.FirstOrDefault(t=>t.Theme.Key==key)?.Theme ?? DesktopTheme.Floe;

    internal DesktopTheme Resolve(DateOnly day,bool automatic,DesktopTheme normal) =>
        automatic && HolidayCalendar.Shared.Value?.Index(day) is int index && dates.TryGetValue(index,out var holiday)
            ? holiday : normal.Holiday==null ? normal : DesktopTheme.Floe;
}

internal sealed partial class Store
{
    private const string ThemePrefix="ui.themes/";
    internal IEnumerable<ThemePackage> LocalThemes()
    {
        using var query=Cmd("SELECT k,v FROM preferences WHERE k GLOB 'ui.themes/user:*' AND length(v)<=262144 ORDER BY k");
        using var rows=query.ExecuteReader();
        while (rows.Read())
        {
            ThemePackage package;
            try { package=ThemePackage.Read(Encoding.UTF8.GetBytes(rows.GetString(1))); }
            catch (Exception error) when (error is not OutOfMemoryException) { continue; }
            if (ThemePrefix+package.Theme.Key==rows.GetString(0)) yield return package;
        }
    }

    internal void SaveThemes(Preferences settings, Dictionary<string,ThemePackage?> changes) =>
        ScheduleTransaction(() =>
        {
            foreach (var (key,package) in changes)
            {
                if (!key.StartsWith("user:",StringComparison.Ordinal)) throw new InvalidDataException();
                if (package==null) Exec("DELETE FROM preferences WHERE k=@p0",ThemePrefix+key);
                else if (package.Theme.Key==key) Set(ThemePrefix+key,package.Json);
                else throw new InvalidDataException();
            }
            Save(settings);
        });
}
