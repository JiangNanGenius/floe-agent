// SPDX-License-Identifier: MPL-2.0
// Floe Windows Extensions — error model.
//
// Every Extensions failure is reported by throwing an ExtensionException
// (ConfigureAsync / ExecuteAsync / MCP transport). Codes are stable strings
// so coordinators can map them without parsing message text. Messages are
// written for the settings dialog and always name the offending entry.

namespace Floe.Windows.Extensions;

/// <summary>Stable, machine-readable error codes for Extensions failures.</summary>
public enum ExtensionErrorCode
{
    ValidationFailed,
    NotFound,
    Denied,
    NotConfigured,
    NetworkError,
    ProtocolError,
    TooLarge,
    Cancelled,
    ExternalFailure,
}

/// <summary>
/// The single exception type thrown by <see cref="ExtensionService"/> for any
/// failure: invalid configuration, unreadable skills, refused approvals,
/// unreachable or misbehaving MCP servers, oversized responses, cancellation.
/// </summary>
public sealed class ExtensionException : Exception
{
    public ExtensionErrorCode Code { get; }

    public ExtensionException(ExtensionErrorCode code, string message)
        : base(message)
    {
        Code = code;
    }

    public ExtensionException(ExtensionErrorCode code, string message, Exception inner)
        : base(message, inner)
    {
        Code = code;
    }

    public static ExtensionException Validation(string message) =>
        new(ExtensionErrorCode.ValidationFailed, message);

    public static ExtensionException NotFound(string message) =>
        new(ExtensionErrorCode.NotFound, message);

    public static ExtensionException TooLarge(string message) =>
        new(ExtensionErrorCode.TooLarge, message);

    public static ExtensionException Denied(string what) =>
        new(ExtensionErrorCode.Denied, $"denied by user: {what}");
}
