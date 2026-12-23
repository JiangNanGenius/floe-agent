// SPDX-License-Identifier: MPL-2.0

using System.Runtime.InteropServices;

namespace Floe.Windows.Link.Vault;

/// <summary>
/// DPAPI via crypt32.dll P/Invoke (no package dependency). User scope:
/// ciphertext is only decryptable by the same Windows user on the same
/// machine, which is the "local Windows vault" contract for the preview.
/// </summary>
internal static class Dpapi
{
    private const uint CryptprotectUiForbidden = 0x1;

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob
    {
        public uint CbData;
        public IntPtr PbData;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(
        ref DataBlob dataIn,
        string? description,
        IntPtr optionalEntropy,
        IntPtr reserved,
        IntPtr promptStruct,
        uint flags,
        out DataBlob dataOut);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(
        ref DataBlob dataIn,
        IntPtr description,
        IntPtr optionalEntropy,
        IntPtr reserved,
        IntPtr promptStruct,
        uint flags,
        out DataBlob dataOut);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalFree(IntPtr handle);

    public static byte[] Protect(byte[] plaintext)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new PlatformNotSupportedException(
                "The DPAPI vault is only available on Windows; use InMemoryVault on other platforms.");
        }
        IntPtr input = Marshal.AllocHGlobal(plaintext.Length);
        Marshal.Copy(plaintext, 0, input, plaintext.Length);
        var dataIn = new DataBlob { CbData = (uint)plaintext.Length, PbData = input };
        try
        {
            if (!CryptProtectData(ref dataIn, null, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero,
                    CryptprotectUiForbidden, out DataBlob dataOut))
            {
                throw new InvalidOperationException(
                    $"CryptProtectData failed (Win32 {Marshal.GetLastWin32Error()}).");
            }
            try
            {
                byte[] output = new byte[dataOut.CbData];
                Marshal.Copy(dataOut.PbData, output, 0, (int)dataOut.CbData);
                return output;
            }
            finally
            {
                LocalFree(dataOut.PbData);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(input);
        }
    }

    public static byte[] Unprotect(byte[] ciphertext)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new PlatformNotSupportedException(
                "The DPAPI vault is only available on Windows; use InMemoryVault on other platforms.");
        }
        IntPtr input = Marshal.AllocHGlobal(ciphertext.Length);
        Marshal.Copy(ciphertext, 0, input, ciphertext.Length);
        var dataIn = new DataBlob { CbData = (uint)ciphertext.Length, PbData = input };
        try
        {
            if (!CryptUnprotectData(ref dataIn, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero,
                    CryptprotectUiForbidden, out DataBlob dataOut))
            {
                throw new InvalidOperationException(
                    $"CryptUnprotectData failed (Win32 {Marshal.GetLastWin32Error()}). " +
                    "The vault belongs to a different Windows user or machine.");
            }
            try
            {
                byte[] output = new byte[dataOut.CbData];
                Marshal.Copy(dataOut.PbData, output, 0, (int)dataOut.CbData);
                return output;
            }
            finally
            {
                LocalFree(dataOut.PbData);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(input);
        }
    }
}
