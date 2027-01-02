// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — SKILL.md discovery.
//
// A configured skill is a plain markdown file with a small YAML frontmatter
// block. Only the frontmatter subset used by Floe skills is parsed:
//
//   ---
//   name: floe-network
//   description: One-line purpose shown to the model.
//   ---
//
// The body is untrusted content: it is returned verbatim as plain text for
// the model to read and is never executed, interpreted or auto-run. Front
// matter values are bounded and validated as data only.

using System.Text;

namespace Floe.Windows.Extensions;

public sealed record SkillDocument(string Name, string Description, string Path, string Content);

public static class SkillDiscovery
{
    public static SkillDocument Load(string path)
    {
        if (WindowsSkillHub.Find(path) is { } guide)
        {
            var fields = ParseFrontmatter(path, guide.Markdown);
            return new SkillDocument(fields.Item1, fields.Item2, path, guide.Markdown);
        }
        string text;
        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (stream.Length > ExtensionLimits.MaxSkillBytes)
            {
                throw ExtensionException.TooLarge(
                    $"skill file \"{ExtensionConfig.Shorten(path)}\" exceeds {ExtensionLimits.MaxSkillBytes / 1024} KiB");
            }
            using var reader = new StreamReader(stream, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
            text = reader.ReadToEnd();
        }
        catch (ExtensionException)
        {
            throw;
        }
        catch (FileNotFoundException)
        {
            throw ExtensionException.NotFound($"skill file not found: {ExtensionConfig.Shorten(path)}");
        }
        catch (DirectoryNotFoundException)
        {
            throw ExtensionException.NotFound($"skill directory not found: {ExtensionConfig.Shorten(path)}");
        }
        catch (IOException ex)
        {
            throw new ExtensionException(ExtensionErrorCode.ExternalFailure,
                $"skill file \"{ExtensionConfig.Shorten(path)}\" could not be read: {ex.Message}", ex);
        }
        catch (UnauthorizedAccessException ex)
        {
            throw new ExtensionException(ExtensionErrorCode.Denied,
                $"skill file \"{ExtensionConfig.Shorten(path)}\" is not readable", ex);
        }

        var (name, description) = ParseFrontmatter(path, text);
        return new SkillDocument(name, description, path, text);
    }

    private static (string Name, string Description) ParseFrontmatter(string path, string text)
    {
        var where = ExtensionConfig.Shorten(path);
        if (!text.StartsWith("---", StringComparison.Ordinal) ||
            (text.Length > 3 && text[3] is not ('\r' or '\n')))
        {
            throw ExtensionException.Validation(
                $"skill \"{where}\" must start with a frontmatter block (--- name: ... ---)");
        }

        var lines = text.Split('\n');
        string? name = null;
        string? description = null;
        var end = -1;
        for (var i = 1; i < lines.Length; i++)
        {
            var line = lines[i].TrimEnd('\r');
            if (line.Trim() == "---")
            {
                end = i;
                break;
            }
            var colon = line.IndexOf(':');
            if (colon <= 0)
            {
                continue; // ignore unrecognized frontmatter lines; untrusted content is data
            }
            var key = line.Substring(0, colon).Trim();
            var value = line.Substring(colon + 1).Trim();
            if (value.Length >= 2 && value.StartsWith("\"", StringComparison.Ordinal) && value.EndsWith("\"", StringComparison.Ordinal))
            {
                value = value.Substring(1, value.Length - 2);
            }
            if (key.Equals("name", StringComparison.Ordinal))
            {
                name = value;
            }
            else if (key.Equals("description", StringComparison.Ordinal) && description == null)
            {
                description = value;
            }
        }
        if (end < 0)
        {
            throw ExtensionException.Validation($"skill \"{where}\" has an unterminated frontmatter block");
        }
        if (string.IsNullOrWhiteSpace(name))
        {
            throw ExtensionException.Validation($"skill \"{where}\" frontmatter is missing \"name: <skill-name>\"");
        }
        name = name.Trim();
        if (name.Length > ExtensionLimits.MaxNameChars || !IsValidSkillName(name))
        {
            throw ExtensionException.Validation(
                $"skill \"{where}\" name \"{ExtensionConfig.Shorten(name)}\" must be 1-{ExtensionLimits.MaxNameChars} characters of lowercase letters, digits and \"-\"");
        }
        return (name, (description ?? string.Empty).Trim());
    }

    private static bool IsValidSkillName(string name)
    {
        foreach (var c in name)
        {
            if (char.IsAsciiDigit(c) || c is >= 'a' and <= 'z' || c == '-')
            {
                continue;
            }
            return false;
        }
        return true;
    }
}
