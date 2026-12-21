// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeWorkspace

/// Keep bridge envelopes below 64 KiB. A transfer belongs to one installed
/// project and task. No partial bytes ever reach the project directory.
struct PairedDraftBuffer {
    static let chunk = 30 * 1024
    static let maximum = 512 * 1024
    let project: UUID
    let job: UUID
    let digest: String
    let size: Int
    private(set) var bytes = Data()

    init(project: UUID, job: UUID, digest: String, size: Int) throws {
        guard size > 0, size <= Self.maximum, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw AssistantError.invalidDraft }
        self.project = project
        self.job = job
        self.digest = digest
        self.size = size
    }

    mutating func append(_ part: Data, offset: Int) throws {
        guard offset == bytes.count, !part.isEmpty, part.count <= Self.chunk,
              part.count <= size - offset else { throw AssistantError.invalidDraft }
        bytes.append(part)
    }

    func publish(in fs: WorkspaceFileService) throws -> String {
        guard bytes.count == size, FloeDigest.sha256Hex(bytes) == digest,
              let body = String(data: bytes, encoding: .utf8), !body.contains("\0") else {
            throw AssistantError.invalidDraft
        }
        let name = "Floe-quotation-" + job.uuidString + ".md"
        let target = try fs.guardResolver.resolve(name)
        guard target.path == fs.guardResolver.rootURL.appendingPathComponent(name).path else {
            throw AssistantError.idConflict
        }
        try fs.guardResolver.assertWritable(target)
        _ = try AssistantDraftFile.publish(body, to: target, maximumBytes: Self.maximum)
        return name
    }
}
