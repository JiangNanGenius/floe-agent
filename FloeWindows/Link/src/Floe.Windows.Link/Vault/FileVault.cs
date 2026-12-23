// SPDX-License-Identifier: MPL-2.0

using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Floe.Windows.Link.Wire;

namespace Floe.Windows.Link.Vault;

/// <summary>
/// Production vault: the endpoint identity key and the peer table live under
/// <c>dataDirectory</c> as DPAPI-protected blobs (user scope).
/// All writes are atomic (temp file + replace).
/// </summary>
public sealed class FileVault : IVault
{
    private const string IdentityFileName = "link-identity.dpapi";
    private const string PeersFileName = "link-peers.dpapi";

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = false,
    };

    private readonly string _directory;
    private readonly object _gate = new();

    public FileVault(string dataDirectory)
    {
        if (string.IsNullOrWhiteSpace(dataDirectory))
        {
            throw new ArgumentException("Data directory is required.", nameof(dataDirectory));
        }
        _directory = Path.GetFullPath(dataDirectory);
    }

    private string IdentityPath => Path.Combine(_directory, IdentityFileName);
    private string PeersPath => Path.Combine(_directory, PeersFileName);

    public byte[] LoadOrCreateIdentity()
    {
        lock (_gate)
        {
            Directory.CreateDirectory(_directory);
            if (File.Exists(IdentityPath))
            {
                byte[] plaintext = Dpapi.Unprotect(File.ReadAllBytes(IdentityPath));
                if (plaintext.Length != 32)
                {
                    throw new InvalidOperationException(
                        "Stored link identity is corrupt (not 32 bytes); remove it to re-pair.");
                }
                return plaintext;
            }
            byte[] identity = RandomNumberGenerator.GetBytes(32);
            WriteAtomic(IdentityPath, Dpapi.Protect(identity));
            return identity;
        }
    }

    public IReadOnlyList<StoredPeer> LoadPeers()
    {
        lock (_gate)
        {
            if (!File.Exists(PeersPath))
            {
                return Array.Empty<StoredPeer>();
            }
            byte[] plaintext = Dpapi.Unprotect(File.ReadAllBytes(PeersPath));
            JsonNode? node = JsonNode.Parse(plaintext);
            if (node is not JsonArray array)
            {
                throw new InvalidOperationException("Stored peer table is corrupt.");
            }
            var peers = new List<StoredPeer>(array.Count);
            foreach (JsonNode? entry in array)
            {
                if (entry is not JsonObject obj)
                {
                    throw new InvalidOperationException("Stored peer table is corrupt.");
                }
                JsonObject addressJson = JsonStrict.RequiredObject(obj, "address", WireError.InvalidResponse);
                LinkAddress address = LinkAddress.FromJson(addressJson, WireError.InvalidResponse);
                peers.Add(new StoredPeer(
                    JsonStrict.RequiredString(obj, "id", WireError.InvalidResponse),
                    JsonStrict.RequiredString(obj, "name", WireError.InvalidResponse),
                    JsonStrict.RequiredBool(obj, "trusted", WireError.InvalidResponse),
                    address));
            }
            return peers;
        }
    }

    public void SavePeers(IReadOnlyList<StoredPeer> peers)
    {
        lock (_gate)
        {
            Directory.CreateDirectory(_directory);
            var array = new JsonArray();
            foreach (StoredPeer peer in peers)
            {
                array.Add(new JsonObject
                {
                    ["id"] = peer.Id,
                    ["name"] = peer.Name,
                    ["trusted"] = peer.Trusted,
                    ["address"] = peer.Address.ToJson(),
                });
            }
            byte[] plaintext = Encoding.UTF8.GetBytes(array.ToJsonString(JsonOptions));
            WriteAtomic(PeersPath, Dpapi.Protect(plaintext));
        }
    }

    private static void WriteAtomic(string path, byte[] bytes)
    {
        string temp = path + ".tmp-" + Guid.NewGuid().ToString("N");
        File.WriteAllBytes(temp, bytes);
        File.Move(temp, path, overwrite: true);
    }
}
