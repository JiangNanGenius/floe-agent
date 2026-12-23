// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels

/// Capability surface for one mode. Bridge advertises only the lightweight
/// digest/probe surface and never touches task state; execution advertises
/// local workloads and outbound text chat. Neither opens a listener.
public struct FloeLinuxCapabilityReport: Sendable, Codable {
    public var mode: FloeLinuxHostMode
    public var capabilities: [String]
    public var hostVersion: String

    public static let version = "1.1.0"
}

/// File-content digest or a versioned directory manifest digest. Version 2
/// covers relative path bytes, file/directory type, file size and content;
/// empty directories are included. Permissions and timestamps are excluded.
/// It is a bounded point-in-time observation, not an atomic snapshot, an
/// authorization proof or a filesystem sandbox.
public struct FloeLinuxBridgeDigest: Sendable, Codable {
    public var subject: String
    public var isDirectoryTree: Bool
    public var entries: Int
    public var totalBytes: Int64
    public var sha256: String
    /// 2 for the length-framed directory manifest; nil for a single file or legacy result.
    public var manifestVersion: Int? = nil
    public var directories: Int? = nil
}

public enum FloeLinuxBridgeCore {
    public static func probe(mode: FloeLinuxHostMode) -> FloeLinuxCapabilityReport {
        switch mode {
        case .bridge:
            return FloeLinuxCapabilityReport(
                mode: mode,
                capabilities: ["probe", "bridge.digest"],
                hostVersion: FloeLinuxCapabilityReport.version
            )
        case .execution:
            return FloeLinuxCapabilityReport(
                mode: mode,
                capabilities: [
                    "probe", "task.init", "task.run", "task.events", "task.wait", "task.logs", "task.schedule",
                    "chat.interactive", "chat.resume", "chat.stream",
                    "task.workload.workspace-summary", "task.workload.exec", "task.workload.chat",
                    "task.status", "task.list", "task.cancel", "task.recover", "task.results",
                ],
                hostVersion: FloeLinuxCapabilityReport.version
            )
        }
    }

    /// Version 2 hashes an unambiguous binary framing: a fixed domain/version,
    /// then byte-sorted directory and file records with explicit lengths.
    /// Directory records include empty directories. It is not a filesystem snapshot.
    public static func digest(path rawPath: String) throws -> FloeLinuxBridgeDigest {
        let snapshot = try FloeLinuxSafeTreeWalker.scan(rawPath)
        let absolute = rawPath.hasPrefix("/") ? rawPath : FileManager.default.currentDirectoryPath + "/" + rawPath
        let subject = FloeLinuxStateLayout.normalizeLexical(absolute)
        if !snapshot.isDirectory {
            guard let file = snapshot.items.first else { throw FloeLinuxHostError.internalError("digest file missing") }
            return FloeLinuxBridgeDigest(subject: subject, isDirectoryTree: false, entries: 1,
                totalBytes: file.bytes, sha256: file.digest.map { String(format: "%02x", $0) }.joined())
        }
        var manifest = Data("FLOE-BRIDGE-TREE\0\u{2}".utf8)
        let entries = snapshot.items.sorted { $0.relative.utf8.lexicographicallyPrecedes($1.relative.utf8) }
        for item in entries {
            let path = Data(item.relative.utf8)
            manifest.append(item.isDirectory ? 0x44 : 0x46)
            var length = UInt32(path.count).bigEndian
            withUnsafeBytes(of: &length) { manifest.append(contentsOf: $0) }
            manifest.append(path)
            if !item.isDirectory {
                var bytes = UInt64(item.bytes).bigEndian
                withUnsafeBytes(of: &bytes) { manifest.append(contentsOf: $0) }
                manifest.append(item.digest)
            }
            guard manifest.count <= 64 * 1_024 * 1_024 else { throw FloeLinuxHostError.usage("digest manifest exceeds byte limit") }
        }
        return FloeLinuxBridgeDigest(subject: subject, isDirectoryTree: true,
            entries: snapshot.fileCount, totalBytes: snapshot.totalBytes,
            sha256: FloeDigest.sha256Hex(manifest), manifestVersion: 2,
            directories: snapshot.items.filter(\.isDirectory).count)
    }
}
