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
        guard !session.isEditing, !session.isBusy else { throw PersonalFileActionError.busy }
        // Unsaved draft settings participate in the review token instead of
        // being mistaken for a busy worker; inspection reports them explicitly.
        let draft = session.hasUnsavedSettings ? try StudioToolOutput.data(session.draftSettings) : Data()
        return model + StudioToolOutput.hash(try StudioToolOutput.data(session.document) + draft) + String(session.cadSourceNeedsUpdate)
    }

    static func inspect(_ record: PersonalContentRecord, _ directory: URL) async throws -> [StudioDeliveryFinding] {
        guard let session = try await session(record, directory) else {
            return [.init("noLayout", .blocker, "print", nil, "请在 CAD 中准备打印排版。", "Prepare a print layout in CAD.",
                          target: StudioDeliveryTarget(kind: .project, projectID: record.id, surface: "printing"))]
        }
        var issues: [StudioDeliveryFinding] = []
        let revision = String(session.document.revision)
        if session.hasUnsavedSettings {
            issues.append(.init("unsavedSettings", .blocker, "print", nil,
                "打印设置有未保存的修改，请先保存或放弃后再检查与切片。",
                "Print settings have unsaved changes. Save or discard them before reviewing or slicing.",
                target: StudioDeliveryTarget(kind: .project, projectID: record.id,
                                              label: session.currentPlate?.name, surface: "printing", revision: revision)))
        }
        if session.cadSourceNeedsUpdate {
            issues.append(.init("sync", .blocker, "print", session.populatedPlates.first?.id,
                "CAD 模型已改变，请在打印工作台确认更新打印几何。",
                "The CAD model changed. Confirm the updated geometry in the Print workbench.",
                target: StudioDeliveryTarget(kind: .project, projectID: record.id,
                                              id: session.populatedPlates.first?.id,
                                              label: session.currentPlate?.name, surface: "printing", revision: revision)))
        }
        let review = await session.buildReview()
        if review.totals.populatedCount == 0 {
            issues.append(.init("empty", .blocker, "print", session.plates.first?.id, "请先放入打印对象。", "Add a printable object.",
                target: StudioDeliveryTarget(kind: .project, projectID: record.id,
                                              id: session.plates.first?.id, surface: "printing", revision: revision)))
        }
        for row in review.rows where !row.objects.isEmpty {
            let name = row.plate.name
            let canSlice = row.validity.canSlice && !session.cadSourceNeedsUpdate && !session.hasUnsavedSettings
            for issue in row.validity.issues {
                let primary = issue.objectIDs.first
                let target: StudioDeliveryTarget
                if let primary, issue.objectIDs.count == 1 {
                    let objectName = row.objects.first(where: { $0.id == primary })?.name
                    target = StudioDeliveryTarget(kind: .printObject, projectID: record.id, id: primary,
                        containerID: row.id, linkedIDs: issue.objectIDs,
                        label: objectName.map { "\(name) · \($0)" } ?? name,
                        surface: "printing", revision: revision)
                } else {
                    target = StudioDeliveryTarget(kind: .plate, projectID: record.id, id: row.id,
                        containerID: row.id, linkedIDs: issue.objectIDs, label: name,
                        surface: "printing", revision: revision)
                }
                issues.append(.init(issue.kind.rawValue, issue.severity == .error ? .blocker : .warning, "print",
                                    primary ?? row.id, "\(name) · \(issue.title { zh, _ in zh })", "\(name) · \(issue.title { _, en in en })",
                                    target: target))
            }
            if row.resultState != .current || row.metrics == nil {
                let code: String
                let zh: String
                let en: String
                if row.resultState == .damaged {
                    code = "slice.damaged"
                    zh = "\(name) 的切片文件缺失或损坏，请重新切片。"
                    en = "\(name)'s slice file is missing or damaged. Slice again."
                } else if row.resultState == .unsliced {
                    code = "slice.unsliced"
                    zh = "\(name) 尚未切片，请生成打印刀路。"
                    en = "\(name) is not sliced yet. Generate its toolpath."
                } else {
                    code = "slice.\(row.resultState.rawValue)"
                    zh = "\(name) 的模型或设置已更改，需要重新切片。"
                    en = "\(name)'s model or settings changed. Slice again."
                }
                issues.append(.init(code, .blocker, "print", row.id, zh, en,
                    repair: canSlice ? "slice" : nil,
                    target: StudioDeliveryTarget(kind: .plate, projectID: record.id, id: row.id,
                        containerID: row.id, label: name, surface: "printing", revision: revision)))
            } else if let metrics = row.metrics {
                if metrics.layerCount <= 0 {
                    issues.append(.init("slice.emptyResult", .blocker, "print", row.id,
                        "\(name) 的切片结果为空，请在打印工作台检查模型与层高。",
                        "\(name)'s slice produced no layers. Check the model and layer height in Print.",
                        target: StudioDeliveryTarget(kind: .plate, projectID: record.id, id: row.id,
                            containerID: row.id, label: name, surface: "printing", revision: revision)))
                } else if metrics.hasUnknownFeed {
                    issues.append(.init("slice.unknownFeed", .warning, "print", row.id,
                        "\(name) 的部分指令缺少进给速度，预计时间不完整。",
                        "\(name) has commands without feed rates; the time estimate is incomplete.",
                        target: StudioDeliveryTarget(kind: .plate, projectID: record.id, id: row.id,
                            containerID: row.id, label: name, surface: "printing", revision: revision)))
                }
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
