// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(Android)
import Android
import CFloeAndroidWorkspaceCommit
#endif

public enum AssistantDraftFile {
    /// Publish a complete file exclusively. On receipt loss, accept only the
    /// exact previously staged bytes. Never replace an intervening user edit.
    public static func publish(_ body: String, to target: URL, maximumBytes: Int = 128 * 1024) throws -> String {
        guard target.isFileURL, !body.isEmpty, body.utf8.count <= min(maximumBytes, 512 * 1024) else {
            throw AssistantError.invalidDraft
        }
        let fileManager = FileManager.default
        let data = Data(body.utf8)
        if !fileManager.fileExists(atPath: target.path) {
            let temporary = target.deletingLastPathComponent().appendingPathComponent(".floe-\(UUID()).tmp")
            try data.write(to: temporary, options: .withoutOverwriting)
            defer { try? fileManager.removeItem(at: temporary) }
            try Task.checkCancellation()
            #if canImport(Android)
            // Android app domains deny hard links. Publish on the same pinned
            // directory without replacing a concurrently created user file.
            let directory = target.deletingLastPathComponent().path
            let fd = directory.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { throw AssistantError.sourceUnavailable }
            defer { _ = close(fd) }
            let status = temporary.lastPathComponent.withCString { stage in
                target.lastPathComponent.withCString { name in
                    floe_workspace_rename_no_replace(fd, stage, fd, name)
                }
            }
            guard status == 0 || errno == EEXIST else { throw AssistantError.sourceUnavailable }
            #else
            do {
                try fileManager.linkItem(at: temporary, to: target)
            } catch {
                guard fileManager.fileExists(atPath: target.path) else { throw error }
            }
            #endif
        }
        return try verifyPublished(body, at: target, maximumBytes: maximumBytes)
    }

    /// Receipt recovery cannot recreate a draft from an obsolete revision.
    public static func verifyPublished(_ body: String, at target: URL, maximumBytes: Int = 128 * 1024) throws -> String {
        guard target.isFileURL, !body.isEmpty, body.utf8.count <= min(maximumBytes, 512 * 1024) else {
            throw AssistantError.invalidDraft
        }
        let data = Data(body.utf8)
        let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == data.count,
              try Data(contentsOf: target) == data else { throw AssistantError.idConflict }
        return body
    }
}
