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

    static NativeMethods()
    {
        // Resolve floe_link_native.dll next to the assembly when present;
        // otherwise fall back to the default load order (PATH, app dir).
        try
        {
            string? probe = Path.Combine(AppContext.BaseDirectory, "floe_link_native.dll");
            if (File.Exists(probe))
            {
                NativeLibrary.Load(probe);
            }
        }
        catch (Exception)
        {
            // Leave resolution to the default loader so the caller receives
            // the standard DllNotFoundException mapped by NativeLinkTransport.
        }
    }

    [DllImport(Lib, EntryPoint = "floe_link_abi_version", ExactSpelling = true)]
    public static extern uint FloeLinkAbiVersion();

    [DllImport(Lib, EntryPoint = "floe_link_last_error", ExactSpelling = true)]
    public static extern IntPtr FloeLinkLastError();

    [DllImport(Lib, EntryPoint = "floe_link_string_free", ExactSpelling = true)]
    public static extern void FloeLinkStringFree(IntPtr ptr);

    [DllImport(Lib, EntryPoint = "floe_link_buffer_free", ExactSpelling = true)]
    public static extern void FloeLinkBufferFree(IntPtr ptr, nuint len);

    [DllImport(Lib, EntryPoint = "floe_canonical_endpoint_id", ExactSpelling = true)]
    public static extern int FloeCanonicalEndpointId(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value,
        out IntPtr outPtr);

    [DllImport(Lib, EntryPoint = "floe_endpoint_create", ExactSpelling = true)]
    public static extern int FloeEndpointCreate(
        [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 1)] byte[] secretKey,
        nuint secretKeyLen,
        uint relayMode,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? customRelayUrl,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string? bindAddress,
        out IntPtr outHandle);

    [DllImport(Lib, EntryPoint = "floe_endpoint_free", ExactSpelling = true)]
    public static extern int FloeEndpointFree(IntPtr handle);

    [DllImport(Lib, EntryPoint = "floe_endpoint_id", ExactSpelling = true)]
    public static extern int FloeEndpointId(IntPtr handle, out IntPtr outPtr);

    [DllImport(Lib, EntryPoint = "floe_endpoint_relay_urls", ExactSpelling = true)]
    public static extern int FloeEndpointRelayUrls(IntPtr handle, out IntPtr outPtr);

    [DllImport(Lib, EntryPoint = "floe_endpoint_listening_port", ExactSpelling = true)]
    public static extern int FloeEndpointListeningPort(IntPtr handle, out ushort port);

    [DllImport(Lib, EntryPoint = "floe_endpoint_address", ExactSpelling = true)]
    public static extern int FloeEndpointAddress(IntPtr handle, int includeDirectAddresses, out IntPtr outPtr);

    [DllImport(Lib, EntryPoint = "floe_endpoint_wait_online", ExactSpelling = true)]
    public static extern int FloeEndpointWaitOnline(IntPtr handle, ulong timeoutMs);

    [DllImport(Lib, EntryPoint = "floe_endpoint_accept", ExactSpelling = true)]
    public static extern int FloeEndpointAccept(
        IntPtr handle, ulong timeoutMs, out IntPtr outConnection);

    [DllImport(Lib, EntryPoint = "floe_endpoint_connect", ExactSpelling = true)]
    public static extern int FloeEndpointConnect(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string peerJson,
        ulong timeoutMs,
        out IntPtr outConnection);

    [DllImport(Lib, EntryPoint = "floe_connection_free", ExactSpelling = true)]
    public static extern void FloeConnectionFree(IntPtr handle);

    [DllImport(Lib, EntryPoint = "floe_connection_remote_id", ExactSpelling = true)]
    public static extern int FloeConnectionRemoteId(IntPtr handle, out IntPtr outPtr);

    [DllImport(Lib, EntryPoint = "floe_connection_accept_request", ExactSpelling = true)]
    public static extern int FloeConnectionAcceptRequest(
        IntPtr handle, ulong timeoutMs, out IntPtr outPayload, out nuint outLen);

    [DllImport(Lib, EntryPoint = "floe_connection_respond", ExactSpelling = true)]
    public static extern int FloeConnectionRespond(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 2)] byte[] payload,
        nuint len);

    [DllImport(Lib, EntryPoint = "floe_connection_discard", ExactSpelling = true)]
    public static extern int FloeConnectionDiscard(IntPtr handle);

    [DllImport(Lib, EntryPoint = "floe_connection_request", ExactSpelling = true)]
    public static extern int FloeConnectionRequest(
        IntPtr handle,
        [MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 2)] byte[] payload,
        nuint len,
        ulong timeoutMs,
        out IntPtr outPayload,
        out nuint outLen);

    [DllImport(Lib, EntryPoint = "floe_connection_close", ExactSpelling = true)]
    public static extern int FloeConnectionClose(IntPtr handle, ulong errorCode);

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
