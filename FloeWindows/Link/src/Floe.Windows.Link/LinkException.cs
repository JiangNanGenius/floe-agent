// SPDX-License-Identifier: MPL-2.0

namespace Floe.Windows.Link;

/// <summary>Error categories mirroring <c>FloeDeviceLinkError</c> and
/// <c>DeviceHistorySyncError</c> on the Apple/Android peers.</summary>
public enum LinkErrorCode
{
    Unavailable,
    EndpointClosed,
    RelayUnavailable,
    RelayNotAllowed,
    MissingAddress,
    TooManyDirectAddresses,
    SelfConnection,
    PeerNotAuthorized,
    UnexpectedProtocol,
    EmptyPayload,
    PayloadTooLarge,
    InvalidPairingText,
    PeerNotFound,
    UnsupportedVersion,
    NotShared,
    InvalidResponse,
    TooLarge,
    TimedOut,
    NativeUnavailable,
}

/// <summary>The single exception type thrown by <see cref="LinkService"/>.</summary>
public sealed class LinkException : Exception
{
    public LinkException(LinkErrorCode code, string message) : base(message)
    {
        Code = code;
    }

    public LinkErrorCode Code { get; }
}
