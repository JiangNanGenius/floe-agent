// SPDX-License-Identifier: MPL-2.0

using System.Runtime.InteropServices;

namespace Floe.Windows.Link.Internal;

/// <summary>
/// P/Invoke surface for <c>floe_link_native.dll</c> (built from
/// <c>native/floe-link-native</c>, iroh 1.2.0). Error convention: every call
/// returns 0 on success or a negative <see cref="LinkErrorCode"/>-aligned
/// code; the message comes from <c>floe_link_last_error</c>.
/// </summary>
internal static class NativeMethods
{
    private const string Lib = "floe_link_native";

    // P/Invoke retains a reference during blocking QUIC calls, even if
    // revocation or application shutdown concurrently disposes a handle.
    internal sealed class EndpointHandle : Microsoft.Win32.SafeHandles.SafeHandleZeroOrMinusOneIsInvalid
    {
        internal EndpointHandle(IntPtr value) : base(true) => SetHandle(value);
        protected override bool ReleaseHandle() => FloeEndpointFree(handle) == 0;
    }
    internal sealed class ConnectionHandle : Microsoft.Win32.SafeHandles.SafeHandleZeroOrMinusOneIsInvalid
    {
        internal ConnectionHandle(IntPtr value) : base(true) => SetHandle(value);
        protected override bool ReleaseHandle() { FloeConnectionFree(handle); return true; }
    }

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_link_abi_version", ExactSpelling = true)]
    public static extern uint FloeLinkAbiVersion();

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_link_last_error", ExactSpelling = true)]
    public static extern IntPtr FloeLinkLastError();

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_link_string_free", ExactSpelling = true)]
    public static extern void FloeLinkStringFree(IntPtr ptr);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_link_buffer_free", ExactSpelling = true)]
    public static extern void FloeLinkBufferFree(IntPtr ptr, nuint len);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_canonical_endpoint_id", ExactSpelling = true)]
    public static extern int FloeCanonicalEndpointId(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value,
        out IntPtr outPtr);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_create", ExactSpelling = true)]
    public static extern int FloeEndpointCreate(
        [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 1)] byte[] secretKey,
        nuint secretKeyLen,
        uint relayMode,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? customRelayUrl,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? bindAddress,
        out IntPtr outHandle);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_free", ExactSpelling = true)]
    public static extern int FloeEndpointFree(IntPtr handle);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_id", ExactSpelling = true)]
    public static extern int FloeEndpointId(EndpointHandle handle, out IntPtr outPtr);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_relay_urls", ExactSpelling = true)]
    public static extern int FloeEndpointRelayUrls(EndpointHandle handle, out IntPtr outPtr);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_listening_port", ExactSpelling = true)]
    public static extern int FloeEndpointListeningPort(EndpointHandle handle, out ushort port);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_address", ExactSpelling = true)]
    public static extern int FloeEndpointAddress(EndpointHandle handle, int includeDirectAddresses, out IntPtr outPtr);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_wait_online", ExactSpelling = true)]
    public static extern int FloeEndpointWaitOnline(EndpointHandle handle, ulong timeoutMs);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_accept", ExactSpelling = true)]
    public static extern int FloeEndpointAccept(
        EndpointHandle handle, ulong timeoutMs, out IntPtr outConnection);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_endpoint_connect", ExactSpelling = true)]
    public static extern int FloeEndpointConnect(
        EndpointHandle handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string peerJson,
        ulong timeoutMs,
        out IntPtr outConnection);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_free", ExactSpelling = true)]
    public static extern void FloeConnectionFree(IntPtr handle);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_remote_id", ExactSpelling = true)]
    public static extern int FloeConnectionRemoteId(ConnectionHandle handle, out IntPtr outPtr);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_accept_request", ExactSpelling = true)]
    public static extern int FloeConnectionAcceptRequest(
        ConnectionHandle handle, ulong timeoutMs, out IntPtr outPayload, out nuint outLen);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_respond", ExactSpelling = true)]
    public static extern int FloeConnectionRespond(
        ConnectionHandle handle,
        [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 2)] byte[] payload,
        nuint len);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_discard", ExactSpelling = true)]
    public static extern int FloeConnectionDiscard(ConnectionHandle handle);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_request", ExactSpelling = true)]
    public static extern int FloeConnectionRequest(
        ConnectionHandle handle,
        [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 2)] byte[] payload,
        nuint len,
        ulong timeoutMs,
        out IntPtr outPayload,
        out nuint outLen);

    [DefaultDllImportSearchPaths(DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.System32)]
    [DllImport(Lib, EntryPoint = "floe_connection_close", ExactSpelling = true)]
    public static extern int FloeConnectionClose(ConnectionHandle handle, ulong errorCode);

    public static string ReadStringAndFree(IntPtr ptr)
    {
        if (ptr == IntPtr.Zero)
        {
            return string.Empty;
        }
        try
        {
            return Marshal.PtrToStringUTF8(ptr) ?? string.Empty;
        }
        finally
        {
            FloeLinkStringFree(ptr);
        }
    }

    public static byte[] ReadBufferAndFree(IntPtr ptr, nuint len)
    {
        if (ptr == IntPtr.Zero || len == 0)
        {
            return Array.Empty<byte>();
        }
        try
        {
            byte[] bytes = new byte[(ulong)len];
            Marshal.Copy(ptr, bytes, 0, checked((int)len));
            return bytes;
        }
        finally
        {
            FloeLinkBufferFree(ptr, len);
        }
    }

    public static void Check(int code, Func<string> context)
    {
        if (code == 0)
        {
            return;
        }
        string message = Marshal.PtrToStringUTF8(FloeLinkLastError()) ?? context();
        throw new LinkException(MapCode(code), $"{context()}: {message}");
    }

    private static LinkErrorCode MapCode(int code) => code switch
    {
        -1 => LinkErrorCode.Unavailable,
        -2 => LinkErrorCode.EndpointClosed,
        -3 => LinkErrorCode.RelayUnavailable,
        -4 => LinkErrorCode.RelayNotAllowed,
        -5 => LinkErrorCode.MissingAddress,
        -6 => LinkErrorCode.TooManyDirectAddresses,
        -7 => LinkErrorCode.SelfConnection,
        -8 => LinkErrorCode.PeerNotAuthorized,
        -9 => LinkErrorCode.UnexpectedProtocol,
        -10 => LinkErrorCode.EmptyPayload,
        -11 => LinkErrorCode.PayloadTooLarge,
        -12 => LinkErrorCode.InvalidPairingText,
        -13 => LinkErrorCode.TimedOut,
        -14 => LinkErrorCode.UnsupportedVersion,
        -15 => LinkErrorCode.NotShared,
        -16 => LinkErrorCode.InvalidResponse,
        -17 => LinkErrorCode.TooLarge,
        _ => LinkErrorCode.Unavailable,
    };
}
