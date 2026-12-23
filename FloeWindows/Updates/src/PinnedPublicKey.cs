using System.Text;

namespace Floe.Windows.Updates;

/// <summary>
/// Loads the Ed25519 trust root that was compiled into the assembly from
/// public.key (base64-encoded raw 32-byte key). This is the only key the
/// updater trusts; feed envelopes carrying any other key are rejected.
/// </summary>
internal static class PinnedPublicKey
{
    private const string ResourceName = "Floe.Windows.Updates.PinnedPublicKey";

    public static byte[] Load()
    {
        var assembly = typeof(PinnedPublicKey).Assembly;
        using var stream = assembly.GetManifestResourceStream(ResourceName)
            ?? throw new FeedVerificationException(
                "Pinned public key resource is missing; the build must embed public.key.");
        using var reader = new StreamReader(stream, Encoding.UTF8);
        var text = reader.ReadToEnd().Trim();
        byte[] key;
        try
        {
            key = Convert.FromBase64String(text);
        }
        catch (FormatException ex)
        {
            throw new FeedVerificationException("Pinned public key is not valid base64.", ex);
        }

        if (key.Length != 32)
        {
            throw new FeedVerificationException(
                $"Pinned public key must decode to 32 bytes, got {key.Length}.");
        }

        return key;
    }
}
