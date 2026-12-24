// SPDX-License-Identifier: MPL-2.0
using System.Globalization;
using System.Text;

namespace Floe.Windows;

// The shared calendar already resolves overlaps and leap months. Never infer
// missing lunar dates or reapply a fixed holiday inside the covered years.
internal sealed class HolidayCalendar
{
    private readonly Dictionary<int,int> dates, fixedDates;
    private readonly int first, last;
    internal static Stream Open(string name) =>
        typeof(HolidayCalendar).Assembly.GetManifestResourceStream("FloeHolidays."+name) ?? throw new InvalidDataException();

    internal static readonly Lazy<HolidayCalendar?> Shared = new(() =>
    {
        try
        {
            using var daily = Open("dates.csv");
            using var yearly = Open("fixed.csv");
            return Parse(daily,yearly);
        }
        catch (Exception error) when (error is not OutOfMemoryException) { return null; }
    });

    private HolidayCalendar(Dictionary<int,int> all, Dictionary<int,int> yearly)
    {
        dates = all;
        fixedDates = yearly;
        first = dates.Keys.Min()/10000;
        last = dates.Keys.Max()/10000;
        if (last-first > 100 || dates.Values.Distinct().Count()!=25) throw new InvalidDataException();
        for (int year=first; year<=last; ++year)
            foreach (int key in yearly.Keys)
                if (!dates.ContainsKey(year*10000+key)) throw new InvalidDataException();
    }

    internal static HolidayCalendar Parse(Stream daily, Stream yearly)
    {
        static Dictionary<int,int> Read(Stream input, int width)
        {
            if (input.Length is <=0 or > 131072) throw new InvalidDataException();
            using var reader = new StreamReader(input,new UTF8Encoding(false,true),false,1024,true);
            var result = new Dictionary<int,int>();
            while (reader.ReadLine() is { } row)
            {
                if (row.Length < width+2 || row.Length > width+3 || row[width]!=',' ||
                    !DateOnly.TryParseExact((width==4 ? "2000" : "")+row[..width],"yyyyMMdd",
                        CultureInfo.InvariantCulture,DateTimeStyles.None,out var date) ||
                    !int.TryParse(row.AsSpan(width+1),NumberStyles.None,CultureInfo.InvariantCulture,out var index) ||
                    index is <0 or >=25 || !result.TryAdd((width==4 ? 0 : date.Year*10000)+date.Month*100+date.Day,index))
                    throw new InvalidDataException();
            }
            if (result.Count==0) throw new InvalidDataException();
            return result;
        }
        return new(Read(daily,8),Read(yearly,4));
    }

    internal int? Index(DateOnly local)
    {
        int key = local.Month*100 + local.Day;
        bool covered = local.Year >= first && local.Year <= last;
        return (covered ? dates : fixedDates).TryGetValue(covered ? local.Year*10000+key : key,out var i) ? i : null;
    }
}

internal sealed partial class Store
{
    // Local UI state only. A short bounded set prevents a timezone round-trip
    // from playing a second time. Never write to the task or the model settings.
    internal bool ClaimHoliday(DateOnly day)
    {
        const string key = "ui.holiday.played";
        string today = day.ToString("yyyyMMdd",CultureInfo.InvariantCulture);
        var recent = (Get(key) ?? "").Split(',',StringSplitOptions.RemoveEmptyEntries)
            .Where(d=>DateOnly.TryParseExact(d,"yyyyMMdd",CultureInfo.InvariantCulture,DateTimeStyles.None,out _))
            .Take(8).ToArray();
        if (recent.Contains(today)) return false;
        Set(key,string.Join(',',recent.Prepend(today).Take(8)));
        return true;
    }
}
