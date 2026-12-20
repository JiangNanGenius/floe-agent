// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloePrintCore
import FloeCAD

@MainActor enum StudioPrintDelivery {
    static func session(_ record: PersonalContentRecord, _ directory: URL) async throws -> PrintProjectSession? {
        if record.kind == .printing { return try await PrintProjectSession.open(id: record.id, directory: directory.appendingPathComponent("Printing")) }
        guard record.kind == .cad3D else { throw PersonalContentError.invalidProject }
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        return try await CADPrintAttachment.inspect(document: document, id: record.id,
            directory: directory.appendingPathComponent("Printing"))
    }

    static func fingerprint(_ record: PersonalContentRecord, _ directory: URL) async throws -> String {
        let model = record.kind == .cad3D
            ? try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: "cad") : ""
        guard let session = try await session(record, directory) else { return model + "-empty" }
        guard !session.isEditing, !session.isBusy, !session.hasUnsavedSettings else { throw PersonalFileActionError.busy }
        return model + StudioToolOutput.hash(try StudioToolOutput.data(session.document)) + String(session.cadSourceNeedsUpdate)
    }

    static func inspect(_ record: PersonalContentRecord, _ directory: URL) async throws -> [StudioDeliveryFinding] {
        guard let session = try await session(record, directory) else {
            return [.init("noLayout", .blocker, "print", nil, "请在 CAD 中准备打印排版。", "Prepare a print layout in CAD.")]
        }
        var issues: [StudioDeliveryFinding] = []
        if session.cadSourceNeedsUpdate {
            issues.append(.init("sync", .blocker, "print", nil, "模型已改变，请确认更新打印几何。", "Confirm the updated geometry in Print."))
        }
        let review = await session.buildReview()
        if review.totals.populatedCount == 0 {
            issues.append(.init("empty", .blocker, "print", nil, "请先放入打印对象。", "Add a printable object."))
        }
        for row in review.rows where !row.objects.isEmpty {
            let name = row.plate.name
            for issue in row.validity.issues {
                issues.append(.init(issue.kind.rawValue, issue.severity == .error ? .blocker : .warning, "print",
                                    issue.objectIDs.first ?? row.id, "\(name) · \(issue.title { zh, _ in zh })", "\(name) · \(issue.title { _, en in en })"))
            }
            if row.resultState != .current || row.metrics == nil {
                issues.append(.init("slice.\(row.resultState.rawValue)", .blocker, "print", row.id,
                    "\(name) 需要重新切片。", "Slice \(name) again.",
                    repair: row.validity.canSlice && !session.cadSourceNeedsUpdate ? "slice" : nil))
            }
        }
        return issues
    }

    nonisolated struct Summary: Codable, Sendable {
        struct Entry: Codable, Sendable {
            let plateID: UUID
            let name: String
            let file: String
            let status: String
            let objects: Int
            let filamentMM: Double?
            let seconds: Double?
        }
        let draft: Bool
        let projectID: UUID
        let revision: UInt64
        let plates: [Entry]
    }

    static func export(_ record: PersonalContentRecord, _ directory: URL, _ destination: URL, draft: Bool) async throws -> [URL] {
        guard let session = try await session(record, directory) else { return [] }
        let review = await session.buildReview()
        var files: [URL] = []
        var exported: [Summary.Entry] = []
        for (index, row) in review.rows.enumerated() where !row.objects.isEmpty {
            guard let url = row.resultURL, row.metrics != nil, draft || row.resultState == .current else {
                if draft { continue }
                throw PersonalContentError.changedDocument
            }
            let ext = url.pathExtension.lowercased()
            guard ["ctb", "gcode"].contains(ext) else { throw PersonalContentError.invalidProject }
            let output = destination.appendingPathComponent((draft ? "Draft-" : "") + "Plate-\(index + 1).\(ext)")
            try await personalPreviewOffMain {
                let source = try PersonalPreviewFile(root: directory, url: url, maximumBytes: 128 * 1_024 * 1_024)
                let digest = try source.copy(to: output) { try Task.checkCancellation() }
                guard url.lastPathComponent.hasPrefix(digest + ".") else { throw PersonalContentError.changedDocument }
            }
            files.append(output)
            exported.append(.init(plateID: row.id, name: row.plate.name, file: output.lastPathComponent,
                status: row.resultState.rawValue, objects: row.objects.count, filamentMM: row.metrics?.filamentMM,
                seconds: row.metrics?.estimatedSeconds))
        }
        if !exported.isEmpty {
            let url = destination.appendingPathComponent(draft ? "Draft-Plates.json" : "Plates.json")
            let summary = Summary(draft: draft, projectID: record.id, revision: session.document.revision, plates: exported)
            let data = try StudioToolOutput.data(summary)
            try data.write(to: url, options: .withoutOverwriting)
            guard try Data(contentsOf: url) == data else { throw PersonalContentError.changedDocument }
            files.append(url)
        }
        return files
    }
}
#endif
