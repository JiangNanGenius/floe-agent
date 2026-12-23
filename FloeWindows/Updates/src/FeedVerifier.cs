using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using NSec.Cryptography;

namespace Floe.Windows.Updates;

/// <summary>
/// Verifies the single signed envelope served by the fixed feed URL and
/// validates the feed document against the pinned product identity.
/// The signed bytes are transported base64-encoded in the envelope, so the
/// exact byte sequence that was signed is what gets verified - no JSON
/// canonicalisation is ever re-constructed on the client.
/// </summary>
public static class FeedVerifier
{
    private static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNameCaseInsensitive = false,
        ReadCommentHandling = JsonCommentHandling.Disallow,
        AllowTrailingCommas = false,
    };

    public static FeedDocument VerifyEnvelope(string envelopeJson, UpdateOptions options)
    {
        SignedFeedEnvelope? envelope;
        try
        {
            envelope = JsonSerializer.Deserialize<SignedFeedEnvelope>(envelopeJson, SerializerOptions);
        }
        catch (JsonException ex)
        {
            throw new FeedVerificationException("Feed envelope is not valid JSON.", ex);
        }

        if (envelope is null
            || string.IsNullOrEmpty(envelope.Signed)
            || envelope.Signature is null)
        {
            throw new FeedVerificationException("Feed envelope is missing required fields.");
        }

        byte[] signedBytes;
        try
        {
            signedBytes = Convert.FromBase64String(envelope.Signed);
        }
        catch (FormatException ex)
        {
            throw new FeedVerificationException("Feed envelope 'signed' field is not valid base64.", ex);
        }

        VerifySignature(envelope.Signature, signedBytes);

        FeedDocument? document;
        try
        {
            document = JsonSerializer.Deserialize<FeedDocument>(signedBytes, SerializerOptions);
        }
        catch (JsonException ex)
        {
            throw new FeedVerificationException("Signed feed document is not valid JSON.", ex);
        }

        if (document is null)
        {
            throw new FeedVerificationException("Signed feed document is empty.");
        }

        ValidateDocument(document, options);
        return document;
    }

    private static void VerifySignature(FeedSignature signature, byte[] signedBytes)
    {
        if (!string.Equals(signature.Alg, "Ed25519", StringComparison.Ordinal))
        {
            throw new FeedVerificationException($"Unsupported feed signature algorithm '{signature.Alg}'.");
        }

        byte[] pinnedKey = PinnedPublicKey.Load();
        byte[] envelopeKey;
        byte[] signatureBytes;
        try
        {
            envelopeKey = Convert.FromBase64String(signature.PublicKey);
            signatureBytes = Convert.FromBase64String(signature.Signature);
        }
        catch (FormatException ex)
        {
            throw new FeedVerificationException("Feed signature fields are not valid base64.", ex);
        }

        // The envelope must claim exactly the pinned key, and the signature
        // must verify under it. Anything else is a refusal, never a warning.
        if (!CryptographicOperations.FixedTimeEquals(envelopeKey, pinnedKey))
        {
            throw new FeedVerificationException(
                "Feed signature key does not match the pinned update key.");
        }

        var algorithm = SignatureAlgorithm.Ed25519;
        var publicKey = PublicKey.Import(algorithm, pinnedKey, KeyBlobFormat.RawPublicKey);
        if (!algorithm.Verify(publicKey, signedBytes, signatureBytes))
        {
            throw new FeedVerificationException("Feed signature is invalid.");
        }
    }

    private static void ValidateDocument(FeedDocument document, UpdateOptions options)
    {
        if (document.Schema != UpdateConstants.FeedSchema)
        {
            throw new FeedVerificationException(
                $"Unsupported feed schema {document.Schema}; expected {UpdateConstants.FeedSchema}.");
        }

        if (!string.Equals(document.Identity, options.Identity, StringComparison.Ordinal)
            || !string.Equals(document.Channel, options.Channel, StringComparison.Ordinal)
            || !string.Equals(document.Arch, options.Arch, StringComparison.Ordinal))
        {
            throw new FeedVerificationException(
                "Feed identity/channel/arch does not match this application build.");
        }

        var seenBuilds = new HashSet<int>();
        foreach (var release in document.Releases)
        {
            if (!VersionComparer.IsValidVersion(release.Version))
            {
                throw new FeedVerificationException(
                    $"Release version '{release.Version}' is not a valid semantic version.");
            }

            if (release.Build <= 0)
            {
                throw new FeedVerificationException(
                    $"Release build {release.Build} must be a positive integer.");
            }

            if (!seenBuilds.Add(release.Build))
            {
                throw new FeedVerificationException(
                    $"Duplicate release build {release.Build} in feed.");
            }

            ValidateArtifact(release.Artifacts.Payload, required: true, release, options);
            ValidateArtifact(release.Artifacts.Installer, required: false, release, options);
        }
    }

    private static void ValidateArtifact(
        FeedArtifact? artifact, bool required, FeedRelease release, UpdateOptions options)
    {
        if (artifact is null)
        {
            if (required)
            {
                throw new FeedVerificationException(
                    $"Release {release.Version}+{release.Build} has no payload artifact.");
            }

            return;
        }

        if (string.IsNullOrEmpty(artifact.Name) || artifact.Name.Length > 160 ||
            !System.Text.RegularExpressions.Regex.IsMatch(artifact.Name, @"\A[A-Za-z0-9][A-Za-z0-9._-]*\z") ||
            (!options.AllowInsecureTransportForTesting &&
             artifact.Url != $"{UpdateConstants.ReleaseAssetBase}/floe-windows-v{release.Version}/{artifact.Name}"))
            throw new FeedVerificationException("Artifact is outside the Windows preview release.");
        if (artifact.Size <= 0 || artifact.Size > int.MaxValue)
        {
            throw new FeedVerificationException($"Artifact '{artifact.Name}' has a non-positive size.");
        }

        if (!Sha256Hex.IsValid(artifact.Sha256))
        {
            throw new FeedVerificationException($"Artifact '{artifact.Name}' has an invalid sha256.");
        }

        if (!Uri.TryCreate(artifact.Url, UriKind.Absolute, out var uri))
        {
            throw new FeedVerificationException($"Artifact '{artifact.Name}' has an invalid URL.");
        }

        var isHttps = string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
        var isLoopbackFixture = options.AllowInsecureTransportForTesting
            && string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && uri.IsLoopback;
        if (!isHttps && !isLoopbackFixture)
        {
            throw new FeedVerificationException($"Artifact '{artifact.Name}' must use an https URL.");
        }
    }

    internal static class Sha256Hex
    {
        public static bool IsValid(string value)
        {
            if (value.Length != 64)
            {
                return false;
            }

            foreach (var c in value)
            {
                var isDigit = c >= '0' && c <= '9';
                var isLowerHex = c >= 'a' && c <= 'f';
                if (!isDigit && !isLowerHex)
                {
                    return false;
                }
            }

            return true;
        }
    }
}
