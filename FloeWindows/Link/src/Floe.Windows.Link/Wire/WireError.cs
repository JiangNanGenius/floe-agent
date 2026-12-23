// SPDX-License-Identifier: MPL-2.0

namespace Floe.Windows.Link.Wire;

/// <summary>Internal wire failure categories.</summary>
internal enum WireError
{
    /// <summary>The v1 version field is missing or not 1. Maps to the
    /// <c>unsupportedVersion</c> wire failure.</summary>
    UnsupportedVersion,
    /// <summary>A known-shape value violated the frozen contract. Maps to the
    /// <c>invalidResponse</c> wire failure.</summary>
    InvalidResponse,
    /// <summary>The peer refused authorization (<c>notShared</c>).</summary>
    NotShared,
    /// <summary>The bytes are not a decodable v1 request at all. The serve
    /// loop closes the stream without a failure reply, exactly like the
    /// Apple (<c>JSONDecoder</c> throw) and Android
    /// (<c>RequestDecodeException</c>) peers.</summary>
    MalformedRequest,
}

internal sealed class WireException : Exception
{
    public WireException(WireError error) : base(error.ToString())
    {
        Error = error;
    }

    public WireError Error { get; }

    /// <summary>The typed v1 failure string sent to or received from the
    /// peer.</summary>
    public string FailureWireValue => Error switch
    {
        WireError.UnsupportedVersion => "unsupportedVersion",
        WireError.InvalidResponse => "invalidResponse",
        WireError.NotShared => "notShared",
        _ => "unavailable",
    };
}
