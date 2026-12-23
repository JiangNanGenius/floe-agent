// SPDX-License-Identifier: MPL-2.0
// Floe Windows Host — shared bounds. Values mirror the Floe workspace tool
// table (FloeWorkspace WorkspaceFileService) so cross-platform behavior stays
// aligned: 200-entry directory pages, 64 KiB read pages, 100 search hits,
// 4 MiB text writes, 32/64 MiB download caps.

namespace Floe.Windows.Host;

public static class FloeLimits
{
    public const int PageSize = 200;
    public const int ReadChunkBytes = 64 * 1024;
    public const int MaxSearchHits = 100;
    public const int MaxSearchFiles = 10_000;
    public const long MaxSearchFileBytes = 4 * 1024 * 1024;
    public const int MaxWriteBytes = 4 * 1024 * 1024;
    public const int MaxPatchBytes = 1024 * 1024;

    public const int MaxStdinBytes = 256 * 1024;
    public const int MaxEnvEntries = 32;
    public const int MaxEnvValueBytes = 16 * 1024;
    public const int DefaultOutputBytes = 64 * 1024;
    public const int MaxOutputBytes = 256 * 1024;

    public const long DefaultDownloadBytes = 32 * 1024 * 1024;
    public const long MaxDownloadBytes = 64 * 1024 * 1024;

    public const long MaxFetchBytes = 2 * 1024 * 1024;
    public const int MinFetchCharacters = 1_000;
    public const int MaxFetchCharacters = 200_000;
    public const int DefaultFetchCharacters = 40_000;

    public const int MaxRedirectHops = 8;
    public const int MaxSearchResults = 20;
    public const int DefaultSearchResults = 5;

    /// <summary>Hard-timeout ceiling: one week of wall clock.</summary>
    public const double MaxHardTimeoutSeconds = 604_800;

    /// <summary>Long-lived background job output capture cap.</summary>
    public const int MaxBackgroundOutputBytes = 1024 * 1024;
}
