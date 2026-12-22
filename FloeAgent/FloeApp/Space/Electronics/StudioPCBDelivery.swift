// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeTools
import FloeElectronicsCore
import FloeElectronicsUI

nonisolated enum StudioPCBDeliveryError: Error, Equatable, LocalizedError {
    case unsavedChanges
    case sessionConflict
    case invalidDestination
    case incompleteProduction
    case emptyDraft
    case boardSelectionRequired

    var errorDescription: String? {
        switch self {
        case .unsavedChanges:
            IDELanguageRunText.t("请先保存或放弃编辑器中的修改，再检查与交付。",
                                 "Save or discard your edits in the editor before reviewing or exporting.")
        case .sessionConflict:
            IDELanguageRunText.t("工程已在别处更新，请先在编辑器中重新载入。",
                                 "The project changed elsewhere. Reload it in the editor first.")
        case .invalidDestination:
            IDELanguageRunText.t("交付目录不可用，请重试。",
                                 "The delivery folder is unavailable. Try again.")
        case .incompleteProduction:
            IDELanguageRunText.t("生产检查未通过，请先处理阻碍项。",
                                 "Production checks did not pass. Resolve the blockers first.")
        case .emptyDraft:
            IDELanguageRunText.t("当前没有可导出的可读成果。",
                                 "No readable results can be exported yet.")
        case .boardSelectionRequired:
            IDELanguageRunText.t("请先选择要检查与交付的 PCB 板。",
                                 "Choose the PCB board to review and deliver first.")
        }
    }
}

/// Read-only review and exact-revision production export for saved electronics
/// originals. Component replacement, geometry edits, copper refill and cache
/// overwrites are never performed here.
@MainActor enum StudioPCBDelivery {
    static let area = "pcb"
    private static let productionFormats: [EDAExportFormat] = [.gerber, .excellon, .gerberTechnical, .bom, .positions]
    private static let draftFormats: [EDAExportFormat] = [.bom, .positions, .boardSVG, .schematicSVG, .gerber, .excellon, .gerberTechnical]

    nonisolated struct ManifestEntry: Codable, Sendable {
        let format: String
        let name: String
        let bytes: Int
        let sha256: String
    }

    nonisolated struct SkippedFormat: Codable, Sendable {
        let format: String
        let reason: String
    }

    nonisolated struct Manifest: Codable, Sendable {
        var format = "org.floe.electronics.delivery"
        var version = 1
        let draft: Bool
        let projectID: UUID
        let revision: UInt64
        let sourceSHA256: String
        let boardID: UUID?
        let boardName: String?
        let variant: String
        let ercIssueCount: Int
        let ercErrorCount: Int
        let drcIssueCount: Int?
        let drcErrorCount: Int?
        let drcCompleteForSupportedChecks: Bool?
        let files: [ManifestEntry]
        let skipped: [SkippedFormat]
        let limitations: [String]
    }

    // MARK: - Fingerprint

    static func fingerprint(record: PersonalContentRecord, directory: URL) async throws -> String {
        try validate(record: record, directory: directory)
        try checkLiveSession(id: record.id, directory: directory, expectedProject: nil)
        let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        let embedded = ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: record.id)
        try checkLiveSession(id: record.id, directory: directory, expectedProject: saved.project)
        try saved.validate()
        return try await personalPreviewOffMain {
            var data = Data("floe.pcb.delivery.v1\n".utf8)
            data.append(Data(record.id.uuidString.lowercased().utf8))
            data.append(0x0A)
            data.append(Data(saved.digest.utf8))
            data.append(0x0A)
            switch embedded {
            case .absent:
                data.append(Data("embedded:absent".utf8))
            case .verified(let assets):
                data.append(Data("embedded:verified".utf8))
                for asset in assets.sorted(by: { $0.sha256 < $1.sha256 }) {
                    data.append(0x0A)
                    data.append(Data(asset.sha256.utf8))
                }
            case .invalid:
                data.append(Data("embedded:invalid".utf8))
            }
            return previewHash(data)
        }
    }

    // MARK: - Inspect

    static func inspect(record: PersonalContentRecord, directory: URL, boardID: UUID?, variant: String?) async throws -> [StudioDeliveryFinding] {
        let token = try await fingerprint(record: record, directory: directory)
        let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        let embedded = ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: record.id)
        let findings = try await evaluate(saved: saved, directory: directory, boardID: boardID,
                                          variant: variant, embedded: embedded)
        try checkLiveSession(id: record.id, directory: directory, expectedProject: saved.project)
        try saved.validate()
        guard try await fingerprint(record: record, directory: directory) == token else {
            throw PersonalContentError.changedDocument
        }
        return findings
    }

    // MARK: - Restore verified embedded models

    static func restoreModels(record: PersonalContentRecord, directory: URL) async throws -> Int {
        try validate(record: record, directory: directory)
        let token = try await fingerprint(record: record, directory: directory)
        let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        let embedded = ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: record.id)
        guard case .verified(let assets) = embedded, !assets.isEmpty else { return 0 }
        let restored = try await ElectronicsProjectSnapshot.restoreMissingModels(project: saved.project, embedded: assets) {
            try saved.validate()
        }
        try checkLiveSession(id: record.id, directory: directory, expectedProject: saved.project)
        try saved.validate()
        guard try await fingerprint(record: record, directory: directory) == token else {
            throw PersonalContentError.changedDocument
        }
        if restored > 0, let session = try ElectronicsProjectSession.existing(id: record.id, directory: directory) {
            session.noteEmbeddedModelsRestored()
        }
        return restored
    }

    // MARK: - Export

    static func export(record: PersonalContentRecord, directory: URL, boardID: UUID?, variant: String?,
                       destination: URL, draft: Bool) async throws -> [URL] {
        try validate(record: record, directory: directory)
        try validateDestination(destination, projectDirectory: directory)
        let token = try await fingerprint(record: record, directory: directory)
        let saved = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: record.id, directory: directory) }
        let embedded = ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: record.id)
        let findings = try await evaluate(saved: saved, directory: directory, boardID: boardID,
                                          variant: variant, embedded: embedded)
        let project = saved.project
        // Never fall back to another board when an explicit target was deleted,
        // and never guess a target in a multi-board project, even for drafts.
        if let boardID {
            guard project.boards.contains(where: { $0.id == boardID }) else {
                throw StudioPCBDeliveryError.boardSelectionRequired
            }
        } else if project.boards.count > 1 {
            throw StudioPCBDeliveryError.boardSelectionRequired
        }
        guard draft || !findings.contains(where: { $0.severity == .blocker }) else {
            throw StudioPCBDeliveryError.incompleteProduction
        }
        let exportBoardID = boardID ?? project.boards.first?.id
        let resolvedVariant = variant ?? (project.variants.contains("Default") ? "Default" : project.variants.first ?? "Default")
        guard project.variants.contains(resolvedVariant) else {
            throw StudioPCBDeliveryError.incompleteProduction
        }
        let erc = try await personalPreviewOffMain { try EDAERC.check(project, cancelled: { Task.isCancelled }) }
        let drc: EDADRCReport?
        if let exportBoardID {
            drc = try await personalPreviewOffMain { try EDADRC.check(project, boardID: exportBoardID, cancelled: { Task.isCancelled }) }
        } else {
            drc = nil
        }

        var files: [URL] = []
        var entries: [ManifestEntry] = []
        var skipped: [SkippedFormat] = []
        var names = Set<String>()
        let formats = draft ? draftFormats : productionFormats

        for format in formats {
            try Task.checkCancellation()
            try checkLiveSession(id: record.id, directory: directory, expectedProject: project)
            do {
                let bundle = try await personalPreviewOffMain {
                    try EDAExchange.export(project, format: format, boardID: exportBoardID,
                                           variant: resolvedVariant, cancelled: { Task.isCancelled })
                }
                for file in bundle.files {
                    let name = try checkedName(file.name, draft: draft, seen: &names)
                    let url = try await writeVerified(file.data, sha256: file.sha256, name: name, destination: destination)
                    files.append(url)
                    entries.append(.init(format: format.rawValue, name: name, bytes: file.data.count, sha256: file.sha256))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard draft else { throw error }
                skipped.append(.init(format: format.rawValue, reason: conciseReason(error)))
            }
        }

        if draft {
            let ercData = try StudioToolOutput.data(erc)
            let ercName = try checkedName("ERC.json", draft: true, seen: &names)
            let ercURL = try await writeVerified(ercData, sha256: previewHash(ercData), name: ercName, destination: destination)
            files.append(ercURL)
            entries.append(.init(format: "erc", name: ercName, bytes: ercData.count, sha256: previewHash(ercData)))
            if let drc {
                let drcData = try StudioToolOutput.data(drc)
                let drcName = try checkedName("DRC.json", draft: true, seen: &names)
                let drcURL = try await writeVerified(drcData, sha256: previewHash(drcData), name: drcName, destination: destination)
                files.append(drcURL)
                entries.append(.init(format: "drc", name: drcName, bytes: drcData.count, sha256: previewHash(drcData)))
            }
        }

        let limitations = draft
            ? ["Draft outputs are for review only and are not released for fabrication.", "Skipped formats list checks that must pass before formal delivery."]
            : ["Verify stackup, impedance, panelization and factory process requirements with the fabricator before production."]
        let manifest = Manifest(draft: draft, projectID: record.id, revision: project.revision,
            sourceSHA256: saved.digest, boardID: exportBoardID,
            boardName: exportBoardID.flatMap { id in project.boards.first { $0.id == id }?.name },
            variant: resolvedVariant, ercIssueCount: erc.issues.count,
            ercErrorCount: erc.issues.filter { $0.severity == .error }.count,
            drcIssueCount: drc?.issues.count, drcErrorCount: drc?.issues.filter { $0.severity == .error }.count,
            drcCompleteForSupportedChecks: drc?.isCompleteForSupportedChecks,
            files: entries, skipped: skipped, limitations: limitations)
        let manifestData = try StudioToolOutput.data(manifest)
        let manifestName = draft ? "Draft-Manifest.json" : "PCBProduction.json"
        let manifestURL = try await writeVerified(manifestData, sha256: previewHash(manifestData),
                                                  name: manifestName, destination: destination)
        files.append(manifestURL)

        try checkLiveSession(id: record.id, directory: directory, expectedProject: project)
        try saved.validate()
        guard try await fingerprint(record: record, directory: directory) == token else {
            throw PersonalContentError.changedDocument
        }
        if draft, entries.isEmpty { throw StudioPCBDeliveryError.emptyDraft }
        return files
    }

    // MARK: - Evaluation

    private static func evaluate(saved: ElectronicsSavedSnapshot, directory: URL,
                                 boardID: UUID?, variant: String?,
                                 embedded: ElectronicsProjectSnapshot.EmbeddedOriginalContent) async throws -> [StudioDeliveryFinding] {
        try Task.checkCancellation()
        try saved.validate()
        let project = saved.project
        var findings: [StudioDeliveryFinding] = []
        if case .invalid = embedded {
            findings.append(.init("embeddedOriginalInvalid", .blocker, area, nil,
                "工程保留的原始文件校验失败，无法从中恢复三维模型。",
                "The retained original failed verification; embedded 3D models cannot be restored.",
                target: StudioDeliveryTarget(kind: .project, projectID: project.id, containerKey: variant, surface: "electronics")))
        }
        if let boardID, !project.boards.contains(where: { $0.id == boardID }) {
            findings.append(.init("boardMissing", .blocker, area, boardID,
                "所选 PCB 板已不存在，请重新选择。", "The selected PCB board no longer exists. Choose a board again.",
                target: StudioDeliveryTarget(kind: .project, projectID: project.id, containerKey: variant, surface: "electronics")))
            return findings
        }
        if boardID == nil, project.boards.count > 1 {
            findings.append(.init("boardSelectionRequired", .blocker, area, nil,
                "此工程有多块 PCB 板，请先选择要检查与交付的板卡。",
                "This project has multiple PCB boards. Choose the board to review and deliver first.",
                target: StudioDeliveryTarget(kind: .project, projectID: project.id, containerKey: variant, surface: "electronics")))
            return findings
        }
        let resolvedVariant = variant ?? (project.variants.contains("Default") ? "Default" : project.variants.first ?? "Default")
        guard project.variants.contains(resolvedVariant) else {
            findings.append(.init("variantMissing", .blocker, area, nil,
                "所选装配变体已不存在，请重新选择。", "The selected assembly variant no longer exists. Choose a variant again.",
                target: StudioDeliveryTarget(kind: .project, projectID: project.id, containerKey: variant, surface: "electronics")))
            return findings
        }
        let resolvedBoardID = boardID ?? project.boards.first?.id
        let root = try ElectronicsProjectSnapshot.cacheRoot()
        let modelItems = await ElectronicsProjectSnapshot.inspectModelCaches(project: project, embedded: embedded.assets, root: root)
        let assetReport = await ElectronicsProjectSnapshot.inspect(project: project, embedded: embedded.assets)
        try saved.validate()
        let report = try await personalPreviewOffMain {
            try EDAProductionReview.review(project: project, boardID: resolvedBoardID, variant: resolvedVariant,
                                           assetReport: assetReport, cancelled: { Task.isCancelled })
        }
        try saved.validate()
        let ercReport = try? await personalPreviewOffMain { try EDAERC.check(project, cancelled: { Task.isCancelled }) }
        let drcReport: EDADRCReport? = try await personalPreviewOffMain {
            guard let resolvedBoardID else { return nil }
            return try? EDADRC.check(project, boardID: resolvedBoardID, cancelled: { Task.isCancelled })
        }
        try saved.validate()
        for blocker in report.blockers {
            findings.append(finding(blocker, severity: .blocker, in: project,
                                    boardID: resolvedBoardID, variant: resolvedVariant,
                                    erc: ercReport, drc: drcReport))
        }
        for warning in report.warnings where warning.path != "footprint.modelReferences" {
            findings.append(finding(warning, severity: .warning, in: project,
                                    boardID: resolvedBoardID, variant: resolvedVariant,
                                    erc: ercReport, drc: drcReport))
        }
        for item in modelItems {
            let name = item.reference.fileName
            let componentID = item.componentIDs.first
            let footprintID = item.footprintIDs.first
            let objectID = componentID ?? footprintID
            let placed = footprintID.flatMap { id in
                project.boards.lazy.compactMap { b in b.footprints.first { $0.id == id }.map { (b.id, $0) } }.first
            }
            let prefix = item.labels.isEmpty ? "" : item.labels.prefix(4).joined(separator: ", ") + " · "
            let modelTarget = StudioDeliveryTarget(
                kind: componentID != nil ? .component : (placed != nil ? .footprint : .project),
                projectID: project.id, id: objectID, containerID: placed?.0 ?? resolvedBoardID,
                containerKey: componentID?.uuidString ?? resolvedVariant,
                linkedIDs: item.footprintIDs, label: item.labels.first ?? name, surface: "electronics")
            switch item.state {
            case .cached:
                continue
            case .restorable:
                findings.append(.init("model_cache_missing", .warning, area, objectID,
                    prefix + "三维模型 \(name) 未缓存，可从工程内嵌数据恢复。",
                    prefix + "3D model \(name) is not cached and can be restored from the project.",
                    repair: "restoreModel", target: modelTarget))
            case .missingRemote:
                findings.append(.init("model_missing_offline", .warning, area, objectID,
                    prefix + "三维模型 \(name) 未离线缓存，且工程未内嵌模型数据。",
                    prefix + "3D model \(name) is not cached offline and is not embedded in the project.",
                    target: modelTarget))
            case .unpinned:
                findings.append(.init("model_reference_unpinned", .warning, area, objectID,
                    prefix + "三维模型 \(name) 缺少固定版本或哈希，无法验证离线内容。",
                    prefix + "3D model \(name) has no pinned revision or hash; offline content cannot be verified.",
                    target: modelTarget))
            case .occupiedCache:
                findings.append(.init("model_cache_conflict", .warning, area, objectID,
                    prefix + "三维模型 \(name) 的缓存位置已有其他文件，未覆盖。",
                    prefix + "Another file already occupies the cache location for 3D model \(name); it was not overwritten.",
                    target: modelTarget))
            case .ambiguousEmbedded:
                findings.append(.init("model_embedded_ambiguous", .blocker, area, objectID,
                    prefix + "三维模型 \(name) 在工程内嵌数据中匹配不唯一，无法安全恢复。",
                    prefix + "3D model \(name) matches multiple embedded payloads and cannot be restored safely.",
                    target: modelTarget))
            }
        }
        var seen = Set<String>()
        return findings.filter { seen.insert($0.id).inserted }
    }

    private static func finding(_ item: EDAProductionFinding, severity: StudioDeliveryFinding.Severity,
                                in project: EDAProject, boardID: UUID?, variant: String,
                                erc: EDAERCReport?, drc: EDADRCReport?) -> StudioDeliveryFinding {
        let target = deliveryTarget(for: item, in: project, boardID: boardID, variant: variant, erc: erc, drc: drc)
        let ref = item.reference ?? ""
        let prefix = ref.isEmpty ? "" : ref + " · "
        let zh = prefix.isEmpty || item.messageZH.hasPrefix(ref) ? item.messageZH : prefix + item.messageZH
        let en = prefix.isEmpty || item.messageEN.hasPrefix(ref) ? item.messageEN : prefix + item.messageEN
        return .init(item.code, severity, area, item.objectID, zh, en, target: target)
    }

    /// Resolves the exact board/sheet object and, for ERC/DRC findings, enriches
    /// the target with its net identity and every involved copper/pin object.
    private static func deliveryTarget(for item: EDAProductionFinding, in project: EDAProject,
                                       boardID: UUID?, variant: String,
                                       erc: EDAERCReport?, drc: EDADRCReport?) -> StudioDeliveryTarget {
        let revision = String(project.revision)
        var kind: StudioDeliveryTarget.Kind = .project
        var id = item.objectID
        var containerID = boardID
        var componentID: UUID?
        var label = item.reference
        var linkedIDs: [UUID] = []
        var linkedKeys: [String] = []
        var netKey: String?

        if let ercIssue = erc?.issues.first(where: { issue in
            guard issue.code == item.code else { return false }
            guard let objectID = item.objectID else { return true }
            return issue.objectIDs.contains(objectID)
        }) {
            netKey = ercIssue.netID
            linkedKeys = ercIssue.netID.map { [$0] } ?? []
            let placements = Dictionary(project.sheets.flatMap(\.symbols).map { ($0.id, $0.componentID) },
                                        uniquingKeysWith: { first, _ in first })
            linkedIDs = ercIssue.objectIDs.map { placements[$0] ?? $0 }
            if let pin = ercIssue.details["pin"], !pin.isEmpty {
                label = [label, pin].compactMap { $0 }.joined(separator: ".")
            }
        } else if let drcIssue = drc?.issues.first(where: { issue in
            guard "drc_" + issue.rule.rawValue == item.code else { return false }
            guard let objectID = item.objectID else { return true }
            return issue.objects.contains { $0.objectID == objectID }
        }) {
            netKey = drcIssue.netIDs.first
            linkedKeys = drcIssue.netIDs
            linkedIDs = drcIssue.objects.map(\.objectID)
        }

        if let objectID = item.objectID {
            if project.components.contains(where: { $0.id == objectID }) {
                kind = .component; componentID = objectID
                if let fp = project.boards.flatMap(\.footprints).first(where: { $0.componentID == objectID }) {
                    containerID = project.boards.first { $0.footprints.contains(where: { $0.id == fp.id }) }?.id ?? boardID
                }
            } else if let board = project.boards.first(where: { $0.id == objectID }) {
                kind = .board; id = board.id; containerID = board.id
                label = label ?? board.name
            } else if let sheet = project.sheets.first(where: { $0.id == objectID }) {
                kind = .sheet; id = sheet.id; containerID = sheet.id
                label = label ?? sheet.name
            } else if let board = project.boards.first(where: { b in b.footprints.contains { $0.id == objectID } }),
                      let fp = board.footprints.first(where: { $0.id == objectID }) {
                kind = .footprint; containerID = board.id; componentID = fp.componentID
                label = label ?? (fp.reference.isEmpty ? fp.value : fp.reference)
            } else if let board = project.boards.first(where: { b in b.tracks.contains { $0.id == objectID } }),
                      let track = board.tracks.first(where: { $0.id == objectID }) {
                kind = .track; containerID = board.id
                netKey = netKey ?? track.netID
                label = label ?? track.netID
            } else if let board = project.boards.first(where: { b in b.vias.contains { $0.id == objectID } }),
                      let via = board.vias.first(where: { $0.id == objectID }) {
                kind = .via; containerID = board.id
                netKey = netKey ?? via.netID
                label = label ?? via.netID
            } else if let board = project.boards.first(where: { b in b.zones.contains { $0.id == objectID } }),
                      let zone = board.zones.first(where: { $0.id == objectID }) {
                kind = .zone; containerID = board.id
                netKey = netKey ?? zone.netID
                label = label ?? zone.netID
            } else if let board = project.boards.first(where: { b in b.keepouts.contains { $0.id == objectID } }) {
                kind = .keepout; containerID = board.id
            } else if let board = project.boards.first(where: { b in b.holes.contains { $0.id == objectID } }) {
                kind = .hole; containerID = board.id
            } else if let sheet = project.sheets.first(where: { s in s.symbols.contains { $0.id == objectID } }),
                      let symbol = sheet.symbols.first(where: { $0.id == objectID }) {
                kind = .symbol; containerID = sheet.id; componentID = symbol.componentID
                label = label ?? project.components.first { $0.id == symbol.componentID }?.reference
            } else if item.code == "subsheet_pin_missing" || item.code == "subsheet_label_missing",
                      let sheet = project.sheets.first(where: { page in
                          page.labels.contains { $0.id == objectID } ||
                          page.children.contains { link in link.ports.contains { $0.id == objectID } }
                      }) {
                kind = .sheet; id = sheet.id; containerID = sheet.id
                label = sheet.name
                linkedIDs = [objectID]
            } else if let sheet = project.sheets.first(where: { s in s.wires.contains { $0.id == objectID } }) {
                kind = .track; containerID = sheet.id
            } else if let def = project.footprints.first(where: { $0.id == objectID }) {
                let placed = project.boards.lazy.compactMap { b in b.footprints.first { $0.definitionID == def.id }.map { (b.id, $0) } }.first
                kind = placed != nil ? .footprint : .component
                id = placed?.1.id ?? project.components.first { $0.footprintID == def.id }?.id ?? objectID
                containerID = placed?.0 ?? boardID
                componentID = placed?.1.componentID ?? project.components.first { $0.footprintID == def.id }?.id
                label = label ?? def.name
            } else if let padHit = project.footprints.lazy.compactMap({ def -> (EDAFootprintDefinition, EDAPad)? in
                def.pads.first(where: { $0.id == objectID }).map { (def, $0) }
            }).first {
                let placed = project.boards.lazy.compactMap { b in b.footprints.first { $0.definitionID == padHit.0.id }.map { (b.id, $0) } }.first
                kind = .pad; id = padHit.1.id; containerID = placed?.0 ?? boardID
                componentID = placed?.1.componentID ?? project.components.first { $0.footprintID == padHit.0.id }?.id
                linkedIDs = linkedIDs.isEmpty ? (placed.map { [$0.1.id] } ?? []) : linkedIDs
                label = label ?? placed.map { $0.1.reference + "." + padHit.1.number }
            } else if project.symbols.contains(where: { $0.id == objectID }) {
                kind = .symbol; componentID = project.components.first { $0.symbolID == objectID }?.id
            }
        } else if item.path.hasPrefix("eda.erc.") || item.path.hasPrefix("eda.drc."),
                  let net = netKey, !net.isEmpty {
            kind = .net
        }
        return StudioDeliveryTarget(kind: kind, projectID: project.id, id: id, key: netKey,
                                    containerID: containerID, containerKey: componentID?.uuidString ?? variant,
                                    linkedIDs: linkedIDs, linkedKeys: linkedKeys, label: label,
                                    surface: "electronics", revision: revision)
    }

    // MARK: - Fences and file verification

    private static func validate(record: PersonalContentRecord, directory: URL) throws {
        guard record.kind == .electronics, record.deletedAt == nil, directory.isFileURL else {
            throw PersonalContentError.invalidProject
        }
        let root = directory.standardizedFileURL
        guard root.resolvingSymlinksInPath().path == root.path else { throw PersonalContentError.changedDocument }
    }

    private static func checkLiveSession(id: UUID, directory: URL, expectedProject: EDAProject?) throws {
        guard let session = try ElectronicsProjectSession.existing(id: id, directory: directory) else { return }
        let workbench = session.workbench
        guard !workbench.isClosed else { return }
        guard !workbench.busy, !workbench.isChecking, !workbench.isRouting,
              !workbench.isFilling, !workbench.isExporting else {
            throw PersonalFileActionError.busy
        }
        guard !workbench.conflictWithOriginal else { throw StudioPCBDeliveryError.sessionConflict }
        guard !workbench.isDirty else { throw StudioPCBDeliveryError.unsavedChanges }
        if let expectedProject, workbench.project != expectedProject {
            throw PersonalContentError.changedDocument
        }
    }

    private static func validateDestination(_ destination: URL, projectDirectory: URL) throws {
        guard destination.isFileURL else { throw StudioPCBDeliveryError.invalidDestination }
        let target = destination.standardizedFileURL
        let project = projectDirectory.standardizedFileURL
        guard target.resolvingSymlinksInPath().path == target.path,
              target.path != "/", target.path != NSHomeDirectory(),
              target.path != project.path, !target.path.hasPrefix(project.path + "/"),
              !project.path.hasPrefix(target.path + "/") else {
            throw StudioPCBDeliveryError.invalidDestination
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: target.path), entries.isEmpty else {
            throw StudioPCBDeliveryError.invalidDestination
        }
    }

    private nonisolated static func checkedName(_ raw: String, draft: Bool, seen: inout Set<String>) throws -> String {
        guard !raw.isEmpty, raw != ".", raw != "..", raw == (raw as NSString).lastPathComponent,
              !raw.contains("/"), !raw.contains("\\"), !raw.contains("\0"),
              raw.utf8.count <= 240 else { throw StudioPCBDeliveryError.invalidDestination }
        let name = (draft ? "Draft-" : "") + raw
        guard seen.insert(name.lowercased()).inserted else { throw StudioPCBDeliveryError.invalidDestination }
        return name
    }

    private nonisolated static func writeVerified(_ data: Data, sha256: String, name: String,
                                                  destination: URL) async throws -> URL {
        try Task.checkCancellation()
        let url = destination.appendingPathComponent(name)
        return try await personalPreviewOffMain {
            try data.write(to: url, options: .withoutOverwriting)
            let file = try PersonalPreviewFile(root: destination, url: url, maximumBytes: max(1, data.count))
            guard file.identity.size == Int64(data.count) else { throw PersonalContentError.changedDocument }
            try file.verifyHash(sha256)
            return url
        }
    }

    private nonisolated static func conciseReason(_ error: any Error) -> String {
        if let failure = error as? EDAManufacturingFailure {
            return Array(Set(failure.issues.map(\.code))).sorted().joined(separator: ", ")
        }
        return String(String(describing: error).prefix(200))
    }
}
#endif
