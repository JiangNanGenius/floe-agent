// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — error model.
//
// Every tool-level failure is reported by throwing a HostToolException from
// ToolHost.ExecuteAsync. Error codes are stable strings so coordinators can
// map them without parsing message text.

namespace Floe.Windows.Host;

/// <summary>Stable, machine-readable error codes for host tool failures.</summary>
public enum HostErrorCode
{
    ValidationFailed,
    NotFound,
    AlreadyExists,
    Conflict,
    Denied,
    TooLarge,
    Unsupported,
    NetworkBlocked,
    Cancelled,
    ExternalFailure,
}

/// <summary>
/// The single exception type thrown by <see cref="ToolHost.ExecuteAsync"/>
/// for any tool failure (validation, missing paths, conflicts, denials,
/// blocked network targets, cancellation). Non-zero shell exit codes do not
/// throw; they are reported in the returned output text.
/// </summary>
public sealed class HostToolException : Exception
{
    public HostErrorCode Code { get; }

    public HostToolException(HostErrorCode code, string message)
        : base(message)
    {
        Code = code;
    }

    public HostToolException(HostErrorCode code, string message, Exception inner)
        : base(message, inner)
    {
        Code = code;
    }

    public static HostToolException Validation(string message) =>
        new(HostErrorCode.ValidationFailed, message);

    public static HostToolException NotFound(string message) =>
        new(HostErrorCode.NotFound, message);

    public static HostToolException Conflict(string expected, string actual) =>
        new(HostErrorCode.Conflict, $"conflict: expected {expected}, actual {actual}");

    public static HostToolException Denied(string what) =>
        new(HostErrorCode.Denied, $"denied by user: {what}");
}
