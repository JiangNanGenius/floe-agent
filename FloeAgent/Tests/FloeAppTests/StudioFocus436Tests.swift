// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — Focus 436 structured delivery findings and direct editor location.
//
// Target membership (Main-owned): add `- path: Tests/FloeAppTests/StudioFocus436Tests.swift`
// to the explicit FloeAppTests source list in `FloeAgent/project.yml`.

#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeCAD
import FloeManufacturingCore
import FloeElectronicsCore
import FloeElectronicsUI
@testable import FloeApp

@MainActor @Suite("Focus 436 delivery targets and direct editor location", .serialized)
struct StudioFocus436Tests {
    private func scratch(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioFocus436-" + label + "-" + UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - Codable compatibility

    @Test("Legacy findings and change focuses decode without structured targets or hints")
    func legacyCodableCompatibility() throws {
        let id = UUID(), objectID = UUID(), boardID = UUID()
        let legacyFinding = Data("""
        {"code":"drc_trackWidth","severity":"blocker","area":"pcb",
         "objectID":"\(objectID.uuidString)","zh":"走线过窄","en":"Track too narrow"}
        """.utf8)
        let finding = try JSONDecoder().decode(StudioDeliveryFinding.self, from: legacyFinding)
        #expect(finding.target == nil && finding.repair == nil)
        let fallback = try #require(finding.resolvedTarget(boardID: boardID))
        #expect(fallback.kind == .component && fallback.id == objectID && fallback.containerID == boardID)

        let legacyFocus = Data("""
        {"projectID":"\(id.uuidString)","surface":"electronics","changedCount":1,
         "targets":[{"id":"\(objectID.uuidString)","role":"component","change":"changed"}]}
        """.utf8)
        let focus = try JSONDecoder().decode(StudioChangeFocus.self, from: legacyFocus)
        #expect(focus.hint == nil && focus.primaryTarget?.role == .component)
        #expect(focus.summaryText(chinese: true) != focus.summaryText(chinese: false))

        let targeted = StudioDeliveryFinding("cam.depthExceedsFlute", .blocker, "cam", nil, "超刃长", "Exceeds flute",
            target: StudioDeliveryTarget(kind: .operation, projectID: id, key: "face-1",
                                         linkedIDs: [objectID], linkedKeys: ["GND"], label: "Face",
                                         surface: "manufacturing", revision: "3"))
        let roundTrip = try JSONDecoder().decode(StudioDeliveryFinding.self,
                                                 from: JSONEncoder().encode(targeted))
        #expect(roundTrip == targeted)
        #expect(roundTrip.target?.key == "face-1")
        #expect(roundTrip.target?.linkedKeys == ["GND"])
    }

    // MARK: - StudioChangeFocus.delivery mapping and guards

    @Test("delivery maps CAD, print, CAM and PCB targets and refuses cross-project, area or board mismatches")
    func deliveryMappingAndGuards() throws {
        let id = UUID(), otherProject = UUID(), boardA = UUID(), boardB = UUID()
        let plateID = UUID(), objectID = UUID(), sketchID = UUID(), entityID = UUID(), trackID = UUID(), viaID = UUID()

        func review(_ area: StudioDeliveryArea, boardID: UUID? = nil) -> StudioDeliveryReview {
            StudioDeliveryReview(request: .init(projectID: id, area: area, boardID: boardID),
                                 revision: "token-1", findings: [])
        }

        let part = StudioDeliveryFinding("geometry.openSurface", .blocker, "cad", entityID, "开放曲面", "Open surface",
            target: .init(kind: .part, projectID: id, id: entityID, label: "Shell", surface: "cad3D"))
        let partFocus = try #require(StudioChangeFocus.delivery(issue: part, review: review(.cad)))
        #expect(partFocus.surface == .cad3D && partFocus.primaryTarget?.role == .cadBody)
        #expect(partFocus.summaryText(chinese: true) == "开放曲面")
        #expect(partFocus.summaryText(chinese: false) == "Open surface")

        let entity = StudioDeliveryFinding("sketch.degenerate", .blocker, "cad", entityID, "零长度直线", "Zero-length line",
            target: .init(kind: .sketchEntity, projectID: id, id: entityID, containerID: sketchID, label: "Base", surface: "cad2D"))
        let entityFocus = try #require(StudioChangeFocus.delivery(issue: entity, review: review(.cad)))
        #expect(entityFocus.surface == .cad2D && entityFocus.primaryTarget?.role == .cadSketchEntity)
        #expect(entityFocus.primaryTarget?.containerID == sketchID)

        let printObject = StudioDeliveryFinding("outsideBed", .blocker, "print", objectID, "超出构建空间", "Outside build volume",
            target: .init(kind: .printObject, projectID: id, id: objectID, containerID: plateID,
                          linkedIDs: [objectID], label: "Plate 2 · Bracket", surface: "printing"))
        let printFocus = try #require(StudioChangeFocus.delivery(issue: printObject, review: review(.print)))
        #expect(printFocus.surface == .printing && printFocus.primaryTarget?.role == .printObject)
        #expect(printFocus.primaryTarget?.containerID == plateID)

        let projectPrint = StudioDeliveryFinding("unsavedSettings", .blocker, "print", nil, "设置未保存", "Unsaved settings")
        let projectPrintFocus = try #require(StudioChangeFocus.delivery(issue: projectPrint, review: review(.print)))
        #expect(projectPrintFocus.surface == .printing && projectPrintFocus.targets.isEmpty)
        #expect(projectPrintFocus.hasChanges && projectPrintFocus.hint?.code == "unsavedSettings")

        let operation = StudioDeliveryFinding("cam.depthExceedsFlute", .blocker, "cam", nil, "超刃长", "Exceeds flute",
            target: .init(kind: .operation, projectID: id, key: "drill-1", label: "Drill", surface: "manufacturing"))
        let camFocus = try #require(StudioChangeFocus.delivery(issue: operation, review: review(.cam)))
        let repeatCamFocus = try #require(StudioChangeFocus.delivery(issue: operation, review: review(.cam)))
        #expect(camFocus.surface == .manufacturing && camFocus.primaryTarget?.role == .camOperation)
        #expect(camFocus.primaryTarget?.key == "drill-1")
        #expect(camFocus.primaryTarget?.id == repeatCamFocus.primaryTarget?.id)

        let track = StudioDeliveryFinding("drc_trackWidth", .blocker, "pcb", trackID, "线宽不足", "Track too narrow",
            target: .init(kind: .track, projectID: id, id: trackID, key: "GND", containerID: boardA,
                          linkedIDs: [trackID, viaID], surface: "electronics"))
        let trackFocus = try #require(StudioChangeFocus.delivery(issue: track, review: review(.pcb, boardID: boardA)))
        #expect(trackFocus.surface == .electronics && trackFocus.primaryTarget?.role == .track)
        #expect(trackFocus.primaryTarget?.containerID == boardA)

        let net = StudioDeliveryFinding("unconnectedNet", .blocker, "pcb", nil, "网络未连通", "Net unconnected",
            target: .init(kind: .net, projectID: id, key: "GND", containerID: boardA,
                          linkedIDs: [trackID, viaID], linkedKeys: ["GND"], surface: "electronics"))
        let netFocus = try #require(StudioChangeFocus.delivery(issue: net, review: review(.pcb, boardID: boardA)))
        #expect(netFocus.primaryTarget?.role == .net && netFocus.primaryTarget?.key == "GND")

        // Fail-closed guards.
        let foreign = StudioDeliveryFinding("geometry.openSurface", .blocker, "cad", entityID, "开放曲面", "Open surface",
            target: .init(kind: .part, projectID: otherProject, id: entityID))
        #expect(StudioChangeFocus.delivery(issue: foreign, review: review(.cad)) == nil)
        #expect(StudioChangeFocus.delivery(issue: track, review: review(.cad)) == nil)
        #expect(StudioChangeFocus.delivery(issue: track, review: review(.pcb, boardID: boardB)) == nil)

        let orphanObject = StudioDeliveryFinding("outsideBed", .blocker, "print", objectID, "超出", "Outside",
            target: .init(kind: .printObject, projectID: id, id: objectID, containerID: nil))
        let orphanFocus = try #require(StudioChangeFocus.delivery(issue: orphanObject, review: review(.print)))
        #expect(orphanFocus.targets.isEmpty && orphanFocus.documentChanged)
    }

    // MARK: - Print live location and recheck

    @Test("Print delivery targets locate the exact plate/object and clear after re-slicing; deleted plates never fall back")
    func printLocationAndRecheck() async throws {
        let id = UUID()
        let root = try scratch("print")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Printing", isDirectory: true)
        try await PrintProjectDisk(root: directory).create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: directory)
        defer { try? session.releaseSavedSession() }

        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10),
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        let objectB = try #require(session.document.objects?.first(where: { $0.plateID == plateB }))
        let record = PersonalContentRecord(id: id, kind: .printing, title: "Two plates",
                                           createdAt: Date(), modifiedAt: Date(), folders: [], relativePath: "Two plates")

        let findings = try await StudioPrintDelivery.inspect(record, root)
        let unsliced = try #require(findings.first { $0.code == "slice.unsliced" && $0.target?.id == plateB })
        #expect(unsliced.repair == "slice")
        let review = StudioDeliveryReview(request: .init(projectID: id, area: .print),
                                          revision: "v1", findings: findings)
        let focus = try #require(StudioChangeFocus.delivery(issue: unsliced, review: review))

        guard case .plate(let resolvedPlate, _, _) = StudioPrintFocus.resolve(focus: focus, projectID: id, in: session.document) else {
            return #expect(Bool(false), "Expected plate resolution")
        }
        #expect(resolvedPlate == plateB)
        #expect(StudioPrintFocus.resolve(focus: focus, projectID: UUID(), in: session.document) == .mismatch)

        // Object-level focus highlights and selects only the failing object on Plate B.
        let objectIssue = StudioDeliveryFinding("outsideBed", .blocker, "print", objectB.id, "超出构建空间", "Outside build volume",
            target: .init(kind: .printObject, projectID: id, id: objectB.id, containerID: plateB,
                          linkedIDs: [objectB.id], surface: "printing"))
        let objectFocus = try #require(StudioChangeFocus.delivery(issue: objectIssue, review: review))
        guard case .plate(let objectPlate, let highlighted, let selected) =
                StudioPrintFocus.resolve(focus: objectFocus, projectID: id, in: session.document) else {
            return #expect(Bool(false), "Expected print object resolution")
        }
        #expect(objectPlate == plateB && highlighted == [objectB.id] && selected == objectB.id)
        await session.locate(plateID: objectPlate, objectIDs: highlighted, selected: selected)
        #expect(session.document.plateID == plateB && session.selectedObjectID == objectB.id)
        #expect(session.reviewHighlightObjectIDs == [objectB.id])

        // Re-slicing resolves the stale/unsliced condition on both plates.
        try await session.regenerateForDelivery([plateA, plateB])
        let after = try await StudioPrintDelivery.inspect(record, root)
        #expect(!after.contains { $0.code.hasPrefix("slice.") && $0.severity == .blocker })

        // Deleting Plate B must report deleted rather than jumping back to Plate A.
        try await session.apply([.init(action: .removePlate, plateID: plateB)], expectedRevision: session.document.revision)
        #expect(StudioPrintFocus.resolve(focus: focus, projectID: id, in: session.document) == .deleted)
        #expect(StudioPrintFocus.resolve(focus: objectFocus, projectID: id, in: session.document) == .deleted)
    }

    // MARK: - CAM operation location

    @Test("CAM focus resolves string operation IDs and refuses deleted or foreign operations")
    func camOperationResolution() throws {
        let id = UUID()
        var study = ManufacturingStudy(name: "Block",
            source: .init(documentID: "cad:\(id.uuidString.lowercased())", revision: 1, contentSHA256: "abc"),
            profile: [])
        let mill = ManufacturingCAM.Tool.researchExample(id: "mill-4")
        var face = ManufacturingCAM.Operation(id: "face-1", name: "面铣", strategy: "face", toolID: mill.id)
        face.depthMM = 50
        study.cam = ManufacturingCAM(tools: [mill], operations: [face])

        let issue = StudioDeliveryFinding("cam.depthExceedsFlute", .blocker, "cam", nil, "面铣 · 超刃长", "Face · Exceeds flute",
            target: .init(kind: .operation, projectID: id, key: "face-1", label: "面铣", surface: "manufacturing"))
        let review = StudioDeliveryReview(request: .init(projectID: id, area: .cam), revision: "cam-1", findings: [issue])
        let focus = try #require(StudioChangeFocus.delivery(issue: issue, review: review))

        #expect(StudioCAMFocus.resolve(focus: focus, projectID: id, in: study)
                == .operation(id: "face-1", name: "面铣", enabled: true))
        #expect(StudioCAMFocus.resolve(focus: focus, projectID: UUID(), in: study) == .mismatch)

        var removed = study
        removed.cam?.operations = []
        #expect(StudioCAMFocus.resolve(focus: focus, projectID: id, in: removed) == .deleted)
    }

    // MARK: - CAD end-to-end inspection targets and live resolution

    @Test("CAD inspection emits sketch-entity targets that resolve live and report deleted entities honestly")
    func cadInspectionAndLiveResolution() async throws {
        let root = try scratch("cad")
        let service = PersonalContentService(root: root)
        let record = try await service.create(kind: .cad2D, title: "Bracket sketch")
        let directory = try await service.library().resolve(record.id).url
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        defer {
            document.close()
            try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: directory)
            try? FileManager.default.removeItem(at: root)
        }

        let createData = try JSONSerialization.data(withJSONObject: [
            "op": "sketch.create",
            "args": ["name": "Profile", "origin": [0, 0, 0], "xAxis": [1, 0, 0], "yAxis": [0, 1, 0]],
        ])
        let created = await document.executeJSONAsync(createData)
        #expect(created.isOK)
        let createdObject = try #require(try JSONSerialization.jsonObject(with: created.payload) as? [String: Any])
        let sketchID = try #require(createdObject["sketchID"] as? String)

        // A zero-length line is rejected or flagged; use a tiny valid line first to inspect entity targeting.
        let addData = try JSONSerialization.data(withJSONObject: [
            "op": "sketch.addEntities",
            "args": ["sketchID": sketchID, "entities": [["kind": "line", "a": [0, 0], "b": [10, 0]]]],
        ])
        let added = await document.executeJSONAsync(addData)
        #expect(added.isOK)
        let addedObject = try #require(try JSONSerialization.jsonObject(with: added.payload) as? [String: Any])
        let entityIDs = try #require(addedObject["entityIDs"] as? [String])
        let entityID = try #require(entityIDs.first.flatMap { UUID(uuidString: $0) })
        let saved = await document.save()
        #expect(saved.succeeded)

        let sketchUUID = try #require(UUID(uuidString: sketchID))
        let entityIssue = StudioDeliveryFinding("sketch.degenerate", .blocker, "cad", entityID, "零长度直线", "Zero-length line",
            target: .init(kind: .sketchEntity, projectID: record.id, id: entityID, containerID: sketchUUID,
                          label: "Profile", surface: "cad2D"))
        let review = StudioDeliveryReview(request: .init(projectID: record.id, area: .cad),
                                          revision: "cad-1", findings: [entityIssue])
        let focus = try #require(StudioChangeFocus.delivery(issue: entityIssue, review: review))
        guard case .sketch(let resolvedSketch, let name, let resolvedEntity) =
                StudioCADFocus.resolve(focus: focus, projectID: record.id, in: document) else {
            return #expect(Bool(false), "Expected live CAD sketch entity resolution")
        }
        #expect(resolvedSketch == sketchUUID && name == "Profile" && resolvedEntity == entityID)
        #expect(StudioCADFocus.resolve(focus: focus, projectID: UUID(), in: document) == .mismatch)

        let missingBody = StudioDeliveryFinding("geometry.emptyMesh", .blocker, "cad", UUID(), "无网格", "No mesh",
            target: .init(kind: .part, projectID: record.id, id: UUID(), label: "Ghost", surface: "cad3D"))
        let missingFocus = try #require(StudioChangeFocus.delivery(issue: missingBody, review: review))
        #expect(StudioCADFocus.resolve(focus: missingFocus, projectID: record.id, in: document) == .deleted)
    }

    // MARK: - PCB exact object, net and cross-board protection

    @Test("PCB focus locates exact tracks/nets, keeps board scope strict, and still finds schematic-only components")
    func pcbExactObjectAndNetLocation() throws {
        var project = EDAProject(title: "Focus436 PCB")
        let symbol = EDASymbolDefinition(name: "R", referencePrefix: "R", pins: [
            .init(number: "1", position: .init(-5, 0), type: .passive),
            .init(number: "2", position: .init(5, 0), type: .passive),
        ])
        let footprint = EDAFootprintDefinition(name: "R0603", pads: [
            .init(number: "1", position: .init(-1, 0), size: .init(1, 1)),
            .init(number: "2", position: .init(1, 0), size: .init(1, 1)),
        ])
        project.symbols = [symbol]
        project.footprints = [footprint]
        let component = EDAComponent(symbolID: symbol.id, footprintID: footprint.id, reference: "R1", value: "10k")
        project.components = [component]
        project.sheets[0].symbols = [.init(componentID: component.id, position: .init(20, 20))]
        var board = EDABoard(name: "Main", outline: [.init(0, 0), .init(40, 0), .init(40, 30), .init(0, 30)])
        board.footprints = [.init(definitionID: footprint.id, componentID: component.id,
                                  reference: "R1", value: "10k", position: .init(10, 10))]
        let track = EDATrack(netID: "GND", width: 0.1, points: [.init(5, 15), .init(25, 15)])
        let via = EDAVia(netID: "GND", position: .init(25, 15))
        board.tracks = [track]
        board.vias = [via]
        project.boards = [board]

        func resolved(_ target: StudioDeliveryTarget, reviewBoard: UUID? = nil) -> StudioElectronicsFocusResolution {
            let issue = StudioDeliveryFinding("drc_trackWidth", .blocker, "pcb", target.id, "问题", "Issue", target: target)
            let review = StudioDeliveryReview(
                request: .init(projectID: project.id, area: .pcb, boardID: reviewBoard ?? board.id),
                revision: "1", findings: [issue])
            let focus = StudioChangeFocus.delivery(issue: issue, review: review)
            guard let focus else { return .mismatch }
            return ElectronicsEditorSurface.resolveStudioFocus(focus, projectID: project.id, in: project)
        }

        guard case .focus(let trackRequest) = resolved(.init(kind: .track, projectID: project.id, id: track.id,
                                                              key: "GND", containerID: board.id)) else {
            return #expect(Bool(false), "Track must resolve on its board")
        }
        #expect(trackRequest.context == .board(boardID: board.id))
        #expect(trackRequest.objectIDs == [track.id])

        guard case .focus(let netRequest) = resolved(.init(kind: .net, projectID: project.id, key: "GND",
                                                            containerID: board.id, linkedIDs: [track.id, via.id])) else {
            return #expect(Bool(false), "Net must resolve its copper on the board")
        }
        #expect(netRequest.context == .board(boardID: board.id))
        #expect(netRequest.objectIDs.contains(track.id) && netRequest.objectIDs.contains(via.id))

        // A track whose recorded board was deleted must never redirect to another board.
        let stranger = EDABoard(name: "Stranger")
        var twoBoards = project
        twoBoards.boards.append(stranger)
        let staleBoardFocus = StudioChangeFocus(projectID: project.id, surface: .electronics, changedCount: 1,
            targets: [.init(id: track.id, role: .track, change: .changed, containerID: UUID())])
        #expect(ElectronicsEditorSurface.resolveStudioFocus(staleBoardFocus, projectID: project.id, in: twoBoards) == .deleted)

        let misplaced = StudioChangeFocus(projectID: project.id, surface: .electronics, changedCount: 1,
            targets: [.init(id: board.footprints[0].id, role: .footprint, change: .changed, containerID: stranger.id)])
        #expect(ElectronicsEditorSurface.resolveStudioFocus(misplaced, projectID: project.id, in: twoBoards) == .deleted)

        // A schematic-only component carrying its PCB board container still resolves to its sheet.
        let extra = EDAComponent(symbolID: symbol.id, reference: "R9", value: "1k")
        twoBoards.components.append(extra)
        let placement = EDASymbolPlacement(componentID: extra.id, position: .init(60, 20))
        twoBoards.sheets[0].symbols.append(placement)
        project = twoBoards
        guard case .focus(let sheetRequest) = resolved(.init(kind: .component, projectID: project.id, id: extra.id,
                                                              containerID: board.id, containerKey: extra.id.uuidString)) else {
            return #expect(Bool(false), "Schematic-only component must resolve to its sheet")
        }
        #expect(sheetRequest.context == .schematic(sheetID: twoBoards.sheets[0].id))
        #expect(sheetRequest.objectIDs == [placement.id])
    }
}
#endif
