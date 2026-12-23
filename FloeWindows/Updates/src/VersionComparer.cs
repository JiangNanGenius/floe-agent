using System.Text.RegularExpressions;

namespace Floe.Windows.Updates;

/// <summary>
/// Semantic-version comparison (SemVer 2.0.0 ordering rules) used to order
/// releases. The integer build number is the monotonic update authority; the
/// version string must never order below the installed version for an update
/// to be offered.
/// </summary>
public static class VersionComparer
{
    // Loose but strict-enough SemVer: MAJOR.MINOR.PATCH with optional
    // -prerelease and +build metadata. Numeric parts must not be padded.
    private static readonly Regex VersionPattern = new(
        @"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)" +
        @"(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?" +
        @"(?:\+[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*)?$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    public static bool IsValidVersion(string version)
    {
        return VersionPattern.IsMatch(version);
    }

    /// <summary>
    /// Compares two SemVer strings. Returns a negative value if a orders
    /// before b, zero if equal, positive if a orders after b.
    /// </summary>
    public static int CompareVersions(string a, string b)
    {
        if (!TryParse(a, out var left))
        {
            throw new ArgumentException($"'{a}' is not a valid semantic version.", nameof(a));
        }

        if (!TryParse(b, out var right))
        {
            throw new ArgumentException($"'{b}' is not a valid semantic version.", nameof(b));
        }

        return Compare(left, right);
    }

    /// <summary>
    /// True when candidate is a strictly newer release than installed:
    /// the build number must increase monotonically and the version string
    /// must not order below the installed one.
    /// </summary>
    public static bool IsUpgrade(FeedRelease candidate, InstalledInfo installed)
    {
        if (candidate.Build <= installed.Build)
        {
            return false;
        }

        return CompareVersions(candidate.Version, installed.Version) >= 0;
    }

    private static bool TryParse(string version, out SemVersion result)
    {
        result = default;
        var match = VersionPattern.Match(version);
        if (!match.Success)
        {
            return false;
        }

        result = new SemVersion(
            int.Parse(match.Groups[1].Value),
            int.Parse(match.Groups[2].Value),
            int.Parse(match.Groups[3].Value),
            match.Groups[4].Success ? match.Groups[4].Value.Split('.') : null);
        return true;
    }

    private static int Compare(SemVersion a, SemVersion b)
    {
        if (a.Major != b.Major)
        {
            return a.Major.CompareTo(b.Major);
        }

        if (a.Minor != b.Minor)
        {
            return a.Minor.CompareTo(b.Minor);
        }

        if (a.Patch != b.Patch)
        {
            return a.Patch.CompareTo(b.Patch);
        }

        // A version without a prerelease orders after one with a prerelease.
        if (a.Prerelease is null && b.Prerelease is null)
        {
            return 0;
        }

        if (a.Prerelease is null)
        {
            return 1;
        }

        if (b.Prerelease is null)
        {
            return -1;
        }

        var count = Math.Min(a.Prerelease.Length, b.Prerelease.Length);
        for (var i = 0; i < count; i++)
        {
            var comparison = ComparePrereleaseIdentifier(a.Prerelease[i], b.Prerelease[i]);
            if (comparison != 0)
            {
                return comparison;
            }
        }

        return a.Prerelease.Length.CompareTo(b.Prerelease.Length);
    }

    private static int ComparePrereleaseIdentifier(string a, string b)
    {
        var aNumeric = IsNumericIdentifier(a);
        var bNumeric = IsNumericIdentifier(b);
        if (aNumeric && bNumeric)
        {
            // No leading zeros are allowed by the pattern, so ordinal length
            // plus digit comparison is exact for the numeric range we accept.
            var lengthComparison = a.Length.CompareTo(b.Length);
            return lengthComparison != 0 ? lengthComparison : string.CompareOrdinal(a, b);
        }

        if (aNumeric)
        {
            return -1; // numeric identifiers order before alphanumeric
        }

        if (bNumeric)
        {
            return 1;
        }

        return string.CompareOrdinal(a, b);
    }

    private static bool IsNumericIdentifier(string value)
    {
        foreach (var c in value)
        {
            if (c < '0' || c > '9')
            {
                return false;
            }
        }

        return value.Length > 0;
    }

    private readonly struct SemVersion
    {
        public SemVersion(int major, int minor, int patch, string[]? prerelease)
        {
            Major = major;
            Minor = minor;
            Patch = patch;
            Prerelease = prerelease;
        }

        public int Major { get; }
        public int Minor { get; }
        public int Patch { get; }
        public string[]? Prerelease { get; }
    }
}
