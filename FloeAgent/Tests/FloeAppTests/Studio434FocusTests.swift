// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — A06 studio.edit result-card change focus regressions.
//
// Drives StudioChangeFocus.make with the exact state JSON shapes emitted by
// StudioCoordinator.state (EDAProject, CanvasSnapshot, {"project": MediaProject},
// DiagramDocument, MusicDocument and the CAD snapshot dictionary), then checks
// live resolution against mutated documents so deleted objects never mis-locate.
//
// Target membership (Main-owned): add `- path: Tests/FloeAppTests/Studio434FocusTests.swift`
// to the explicit FloeAppTests source list in `FloeAgent/project.yml`.

#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeCanvasCore
import FloeElectronicsCore
import FloeElectronicsUI
import FloeWorkbench
import FloeDiagramCore
import FloeMusicCore
@testable import FloeApp

@Suite("A06 studio.edit change focus", .serialized)
@MainActor struct Studio434FocusTests {
    private let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()

    private func mediaEnvelope(_ project: MediaProject, catalogMarker: String = "v1") throws -> Data {
        let projectObject = try JSONSerialization.jsonObject(with: encoder.encode(project))
        return try JSONSerialization.data(withJSONObject: [
            "project": projectObject,
            "catalog": [["id": catalogMarker, "sourceState": "sourcePresent"]],
            "localToolIDs": ["video.trim"],
            "hostToolIDs": [],
            "providerToolIDs": []
        ], options: [.sortedKeys])
    }

    private func preparedVideo(id: UUID) throws -> (MediaProject, MediaPreparedTrack, MediaPreparedClip) {
        var project = MediaProject(id: id, kind: .video, name: "QA Video",
                                   canvas: .init(width: 1920, height: 1080, frameRate: 30),
                                   ownerKind: "files", ownerID: id)
        project = try MediaPreparedUpgrade.upgrade(project)
        let start = try MediaRationalTime.seconds(0)
        let duration = try MediaRationalTime.seconds(4)
        let clip = MediaPreparedClip(assetID: nil,
                                     timelineRange: try MediaTimeRange(start: start, duration: duration),
                                     sourceRange: try MediaTimeRange(start: start, duration: duration))
        var track = MediaPreparedTrack(kind: .visual, name: "Video 1", clips: [clip])
        project.prepared?.trackGraph.tracks = [track]
        track = project.prepared!.trackGraph.tracks[0]
        return (project, track, track.clips[0])
    }

    // MARK: - Electronics / PCB

    @Test("PCB diff resolves moved footprint, added track, refilled zone and deleted via")
    func pcbStructuredDiffAndLiveFocus() throws {
        let id = UUID()
        var beforeProject = EDAProject(id: id, title: "Board")
        let component = EDAComponent(symbolID: UUID(), reference: "R1", value: "10k")
        beforeProject.components = [component]
        var board = EDABoard(name: "Main")
        let footprint = EDAFootprint(definitionID: UUID(), componentID: component.id,
                                     reference: "R1", position: .init(10, 10))
        let oldVia = EDAVia(netID: "GND", position: .init(20, 20))
        let zone = EDAZone(netID: "GND", outline: [.init(0, 0), .init(40, 0), .init(40, 40), .init(0, 40)])
        board.footprints = [footprint]
        board.vias = [oldVia]
        board.zones = [zone]
        beforeProject.boards = [board]
        beforeProject.revision = 1

        var afterProject = beforeProject
        afterProject.revision = 2
        afterProject.boards[0].footprints[0].position = .init(30, 40)
        afterProject.boards[0].vias = []
        let addedTrack = EDATrack(netID: "GND", width: 0.3, points: [.init(30, 40), .init(50, 40)])
        afterProject.boards[0].tracks = [addedTrack]
        afterProject.boards[0].zones[0].fillRevision = 2
        afterProject.boards[0].zones[0].fillState = .filled

        let focus = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(beforeProject), after: encoder.encode(afterProject)))
        #expect(focus.surface == .electronics)
        #expect(focus.addedCount == 1)
        #expect(focus.deletedCount == 1)
        #expect(focus.changedCount == 2)
        #expect(focus.deletedTargets.map(\.id) == [oldVia.id])
        #expect(!focus.targets.contains(where: { $0.id == oldVia.id }))
        #expect(focus.primaryTarget?.id == footprint.id, "PCB footprint takes priority over track/zone")

        let moved = try #require(focus.targets.first(where: { $0.id == footprint.id }))
        #expect(moved.role == .footprint)
        #expect(moved.containerID == board.id)
        #expect(moved.center?.x == 30 && moved.center?.y == 40)

        guard case .focus(let request) = ElectronicsEditorSurface.resolveStudioFocus(
            focus, projectID: id, in: afterProject) else {
            return #expect(Bool(false), "Expected a live PCB focus request")
        }
        #expect(request.context == .board(boardID: board.id))
        #expect(request.objectIDs == [footprint.id])
        #expect(request.fitBounds?.isValid == true)
        #expect(request.fitBounds!.min.x <= 30 && request.fitBounds!.max.x >= 30)
    }

    @Test("Logical component rebind and pad edit resolve to placed board instance, never library IDs")
    func pcbLogicalComponentAndPadIndirection() throws {
        let id = UUID(), symbolID = UUID(), definitionID = UUID(), padID = UUID()
        var beforeProject = EDAProject(id: id, title: "Bind")
        let component = EDAComponent(symbolID: symbolID, footprintID: nil, reference: "U1")
        beforeProject.components = [component]
        var definition = EDAFootprintDefinition(id: definitionID, name: "QFN-1", pads: [
            .init(id: padID, number: "1", position: .init(1, 1), size: .init(0.5, 0.5))
        ])
        beforeProject.footprints = [definition]
        let board = EDABoard(name: "PCB")
        beforeProject.boards = [board]
        beforeProject.revision = 1

        var placed = beforeProject
        placed.revision = 2
        placed.components[0].footprintID = definitionID
        let instance = EDAFootprint(definitionID: definitionID, componentID: component.id,
                                    reference: "U1", position: .init(12, 8))
        placed.boards[0].footprints = [instance]

        let rebound = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(beforeProject), after: encoder.encode(placed)))
        guard case .focus(let rebindRequest) = ElectronicsEditorSurface.resolveStudioFocus(
            rebound, projectID: id, in: placed) else {
            return #expect(Bool(false), "Component bind must focus its placed footprint")
        }
        #expect(rebindRequest.context == .board(boardID: board.id))
        #expect(rebindRequest.objectIDs == [instance.id])

        // Editing only a pad inside the footprint definition changes no placed instance bytes.
        definition.pads[0].size = .init(0.9, 0.9)
        var resized = placed
        resized.revision = 3
        resized.footprints = [definition]
        let padFocus = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(placed), after: encoder.encode(resized)))
        #expect(padFocus.targets.contains(where: { $0.role == .pad && $0.id == padID }))
        guard case .focus(let padRequest) = ElectronicsEditorSurface.resolveStudioFocus(
            padFocus, projectID: id, in: resized) else {
            return #expect(Bool(false), "Pad edit must resolve through its definition to the board instance")
        }
        #expect(padRequest.context == .board(boardID: board.id))
        #expect(padRequest.objectIDs == [instance.id])
    }

    @Test("Deleted electronics target never falls back; re-placed same component still resolves")
    func pcbDeletedAndReplacedInstanceSafety() throws {
        let id = UUID(), componentID = UUID()
        var beforeProject = EDAProject(id: id, title: "Delete")
        let first = EDAFootprint(definitionID: UUID(), componentID: componentID,
                                 reference: "R1", position: .init(5, 5))
        let stranger = EDAFootprint(definitionID: UUID(), componentID: UUID(),
                                    reference: "R2", position: .init(60, 60))
        beforeProject.boards[0].footprints = [first, stranger]
        beforeProject.revision = 1

        var deleted = beforeProject
        deleted.revision = 2
        deleted.boards[0].footprints = [stranger]
        let deletedFocus = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(beforeProject), after: encoder.encode(deleted)))
        #expect(deletedFocus.targets.isEmpty)
        #expect(deletedFocus.deletedTargets.map(\.id) == [first.id])
        #expect(ElectronicsEditorSurface.resolveStudioFocus(
            deletedFocus, projectID: id, in: deleted) == .deleted)

        // Move first, then a later sync re-instances the same logical component under a new UUID.
        var moved = beforeProject
        moved.revision = 2
        moved.boards[0].footprints[0].position = .init(15, 15)
        let moveFocus = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(beforeProject), after: encoder.encode(moved)))
        var reinstanced = deleted
        let replacement = EDAFootprint(definitionID: first.definitionID, componentID: componentID,
                                       reference: "R1", position: .init(15, 15))
        reinstanced.boards[0].footprints = [stranger, replacement]
        guard case .focus(let request) = ElectronicsEditorSurface.resolveStudioFocus(
            moveFocus, projectID: id, in: reinstanced) else {
            return #expect(Bool(false), "Same logical component on the same board should still be located")
        }
        #expect(request.objectIDs == [replacement.id])
        #expect(!request.objectIDs.contains(stranger.id))

        var removedComponent = reinstanced
        removedComponent.boards[0].footprints = [stranger]
        removedComponent.components = []
        #expect(ElectronicsEditorSurface.resolveStudioFocus(
            moveFocus, projectID: id, in: removedComponent) == .deleted)
    }

    // MARK: - Canvas

    @Test("Canvas ignores viewport/page-selection noise and locates edited node or connection endpoints")
    func canvasDiffAndLiveResolution() throws {
        let id = UUID()
        let pageID = UUID()
        let first = CanvasNodeSnapshot(id: UUID(), title: "Intro", content: .text("Hello"),
                                       frame: .init(center: .init(x: 100, y: 100), size: .init(width: 200, height: 100)))
        let second = CanvasNodeSnapshot(id: UUID(), title: "End", content: .text("World"),
                                        frame: .init(center: .init(x: 500, y: 100), size: .init(width: 200, height: 100)))
        let page = CanvasPageSnapshot(id: pageID, name: "Page 1", nodes: [first, second])
        let beforeSnapshot = CanvasSnapshot(id: id, name: "Canvas", pages: [page], revision: 3)

        var noisy = beforeSnapshot
        noisy.revision = 4
        noisy.updatedAt = Date().addingTimeInterval(30)
        noisy.viewports[pageID] = CanvasViewport(center: .init(x: 900, y: 900), scale: 2)
        #expect(try StudioChangeFocus.make(projectID: id, before: encoder.encode(beforeSnapshot),
                                       after: encoder.encode(noisy)) == nil)

        var edited = beforeSnapshot
        edited.revision = 4
        edited.pages[0].nodes[0].content = .text("Hello changed")
        edited.pages[0].nodes[0].frame.center = .init(x: 240, y: 180)
        let edge = CanvasConnectionSnapshot(sourceNodeID: first.id, destinationNodeID: second.id)
        edited.pages[0].connections = [edge]
        let focus = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(beforeSnapshot), after: encoder.encode(edited)))
        #expect(focus.surface == .canvas)
        #expect(focus.changedCount == 1 && focus.addedCount == 1, "Page chrome must not double-count child edits")
        #expect(focus.primaryTarget?.id == first.id)
        guard case .locate(let plan) = StudioCanvasFocus.resolve(focus: focus, projectID: id, in: edited) else {
            return #expect(Bool(false), "Expected canvas locate plan")
        }
        #expect(plan.pageID == pageID)
        #expect(plan.nodeIDs.contains(first.id))
        #expect(plan.frame?.center.x == 240 && plan.frame?.center.y == 180)

        var deleted = edited
        deleted.revision = 5
        deleted.pages[0].nodes.removeAll { $0.id == first.id }
        deleted.pages[0].connections = []
        let deleteFocus = try #require(StudioChangeFocus.make(
            projectID: id, before: encoder.encode(edited), after: encoder.encode(deleted)))
        #expect(deleteFocus.targets.isEmpty)
        #expect(Set(deleteFocus.deletedTargets.map(\.id)) == Set([first.id, edge.id]))
        #expect(StudioCanvasFocus.resolve(focus: focus, projectID: id, in: deleted) == .deleted)
    }

    // MARK: - Video / Image

    @Test("Video envelope ignores catalog noise and locates trimmed/added clips while excluding deleted clip")
    func videoEnvelopeDiffAndLiveResolution() throws {
        let id = UUID()
        let (baseProject, track, originalClip) = try preparedVideo(id: id)
        var noisy = baseProject
        noisy.preparedJournal = nil
        noisy.updatedAt = Date().addingTimeInterval(10)
        #expect(StudioChangeFocus.make(projectID: id, before: try mediaEnvelope(baseProject, catalogMarker: "a"),
                                       after: try mediaEnvelope(noisy, catalogMarker: "b")) == nil)

        var edited = baseProject
        edited.revision = baseProject.revision + 1
        edited.prepared?.revision += 1
        let newStart = try MediaRationalTime.seconds(2.5)
        edited.prepared?.trackGraph.tracks[0].clips[0].timelineRange = try MediaTimeRange(
            start: newStart, duration: try MediaRationalTime.seconds(2))
        let caption = MediaPreparedClip(
            timelineRange: try MediaTimeRange(start: newStart, duration: try MediaRationalTime.seconds(1.5)),
            sourceRange: try MediaTimeRange(start: try MediaRationalTime.seconds(0), duration: try MediaRationalTime.seconds(1.5)),
            captionText: "你好")
        let captionTrack = MediaPreparedTrack(kind: .caption, name: "Captions", clips: [caption])
        edited.prepared?.trackGraph.tracks.append(captionTrack)

        let focus = try #require(StudioChangeFocus.make(
            projectID: id, before: try mediaEnvelope(baseProject), after: try mediaEnvelope(edited)))
        #expect(focus.surface == .video)
        #expect(focus.addedCount == 2, "Caption track + caption clip")
        #expect(focus.changedCount == 1, "Parent track revision bump must not double-count the trimmed clip")
        let clipTarget = try #require(focus.targets.first(where: { $0.id == originalClip.id }))
        #expect(clipTarget.role == .videoClip)
        #expect(clipTarget.containerID == track.id)
        #expect(clipTarget.startSeconds == 2.5)
        guard let prepared = edited.prepared else { return #expect(Bool(false)) }
        #expect(StudioMediaFocus.resolve(focus: focus, projectID: id, in: prepared)
                == .clip(trackID: track.id, clipID: originalClip.id, startSeconds: 2.5))

        var deleted = edited
        deleted.revision += 1
        deleted.prepared?.revision += 1
        deleted.prepared?.trackGraph.tracks[0].clips = []
        let deleteFocus = try #require(StudioChangeFocus.make(
            projectID: id, before: try mediaEnvelope(edited), after: try mediaEnvelope(deleted)))
        #expect(deleteFocus.targets.contains(where: { $0.id == originalClip.id }) == false)
        #expect(deleteFocus.deletedTargets.map(\.id) == [originalClip.id])
        #expect(StudioMediaFocus.resolve(focus: focus, projectID: id, in: deleted.prepared!) == .deleted)
    }

    @Test("Image layer edits resolve by prepared layer identity")
    func imageLayerDiff() throws {
        let id = UUID()
        var base = MediaProject(id: id, kind: .image, name: "Image", ownerKind: "files", ownerID: id)
        base.imageLayers = [ImageLayer(kind: .fill, name: "Background", fillColorHex: "#FFFFFF")]
        base = try MediaPreparedUpgrade.upgrade(base)
        let layerID = try #require(base.prepared?.layers.first?.id)
        var edited = base
        edited.prepared?.layers[0].name = "Sky"
        edited.prepared?.layers[0].opacity = 0.5
        let focus = try #require(StudioChangeFocus.make(
            projectID: id, before: try mediaEnvelope(base), after: try mediaEnvelope(edited)))
        #expect(focus.surface == .image)
        #expect(focus.primaryTarget?.role == .imageLayer)
        #expect(StudioMediaFocus.resolve(focus: focus, projectID: id, in: edited.prepared!)
                == .layer(layerID: layerID))
    }

    // MARK: - Diagram, Music, CAD

    @Test("Diagram and Music diffs preserve wrapped IDs and reject deleted targets")
    func diagramAndMusicDiff() throws {
        let diagramID = UUID(), pageID = UUID(), elementID = UUID()
        var diagramBefore = DiagramDocument(id: diagramID, revision: 1, title: "Map")
        diagramBefore.pages = [DiagramPage(id: pageID, elements: [
            DiagramElement(id: elementID, title: "Root")
        ])]
        var diagramAfter = diagramBefore
        diagramAfter.revision = 2
        diagramAfter.pages[0].elements[0].title = "Root updated"
        let diagramFocus = try #require(StudioChangeFocus.make(
            projectID: diagramID, before: encoder.encode(diagramBefore), after: encoder.encode(diagramAfter)))
        #expect(StudioDiagramFocus.resolve(focus: diagramFocus, projectID: diagramID, in: diagramAfter)
                == .element(pageID: pageID, elementID: elementID))
        var diagramDeleted = diagramAfter
        diagramDeleted.pages[0].elements = []
        #expect(StudioDiagramFocus.resolve(focus: diagramFocus, projectID: diagramID, in: diagramDeleted) == .deleted)

        let musicID = UUID()
        let trackID = MusicTrackID()
        let clipID = MusicClipID()
        let clip = try MusicClip(id: clipID, name: "Theme", trackID: trackID, offset: MusicSampleTime(48000),
                                 body: .midi(MusicMIDIClipPayload(durationTicks: 960)))
        let track = try MusicTrack(id: trackID, name: "Piano", kind: .midi, clips: [clip])
        let musicBefore = try MusicDocument(id: MusicProjectID(rawValue: musicID.uuidString.lowercased()),
                                            name: "Song", revision: 1, tracks: [])
        let musicAfter = try MusicDocument(id: MusicProjectID(rawValue: musicID.uuidString.lowercased()),
                                           name: "Song", revision: 2, tracks: [track])
        let musicFocus = try #require(StudioChangeFocus.make(
            projectID: musicID, before: encoder.encode(musicBefore), after: encoder.encode(musicAfter)))
        #expect(musicFocus.surface == .music)
        #expect(musicFocus.primaryTarget?.role == .musicClip)
        #expect(musicFocus.primaryTarget?.key == clipID.rawValue)
        #expect(StudioMusicFocus.resolve(focus: musicFocus, projectID: musicID, in: musicAfter)
                == .clip(trackID: trackID, clipID: clipID, sampleOffset: 48000))
        #expect(StudioMusicFocus.resolve(focus: musicFocus, projectID: musicID, in: musicBefore) == .deleted)
    }

    @Test("CAD diff ignores UI selection/platform noise and sliding sketch pages")
    func cadNoiseAndBodyDiff() throws {
        let id = UUID(), bodyID = UUID(), sketchA = UUID(), sketchL = UUID()
        func cadState(revision: Int, bodyName: String, volume: Double, sketches: [UUID], complete: Bool,
                      selection: [String] = []) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "bodies": [["id": bodyID.uuidString, "name": bodyName, "hidden": false,
                            "volumeMM3": volume, "brep": true]],
                "sketchCount": 20, "featureCount": 3, "selection": selection,
                "platform": "simulator", "canUndo": true, "mode": "object",
                "nativeCAD": [
                    "savedRevision": revision, "changeCount": 0, "contentSHA256": "abc",
                    "sketchesComplete": complete,
                    "sketches": sketches.map { ["id": $0.uuidString, "name": "Sketch"] }
                ]
            ], options: [.sortedKeys])
        }
        let before = try cadState(revision: 1, bodyName: "Part", volume: 100,
                                  sketches: [sketchA], complete: false, selection: [])
        let uiOnly = try cadState(revision: 1, bodyName: "Part", volume: 100,
                                  sketches: [sketchA], complete: false, selection: [UUID().uuidString])
        #expect(StudioChangeFocus.make(projectID: id, before: before, after: uiOnly) == nil)

        let after = try cadState(revision: 2, bodyName: "Bracket", volume: 140,
                                 sketches: [sketchL], complete: false)
        let focus = try #require(StudioChangeFocus.make(projectID: id, before: before, after: after))
        #expect(focus.surface == .cad3D)
        #expect(focus.primaryTarget?.id == bodyID)
        #expect(focus.primaryTarget?.role == .cadBody)
        #expect(focus.deletedCount == 0, "A sketch pushed off an incomplete page is not a deletion")
    }

    // MARK: - Guards, Codable and bilingual copy

    @Test("Cross-project, identical, malformed and oversized inputs fail closed; Codable and copy stay aligned")
    func guardsCodableAndLocalization() throws {
        let id = UUID()
        var beforeProject = EDAProject(id: id, title: "A")
        beforeProject.revision = 1
        let bytes = try encoder.encode(beforeProject)
        #expect(StudioChangeFocus.make(projectID: UUID(), before: bytes, after: bytes) == nil)
        #expect(StudioChangeFocus.make(projectID: id, before: bytes, after: bytes) == nil)
        #expect(StudioChangeFocus.make(projectID: id, before: Data("{".utf8), after: bytes) == nil)
        #expect(StudioChangeFocus.make(projectID: id, before: Data(repeating: 0x20, count: 33 * 1_024 * 1_024),
                                       after: bytes) == nil)

        var afterProject = beforeProject
        afterProject.revision = 2
        let added = EDAFootprint(definitionID: UUID(), reference: "C1", position: .init(4, 4))
        afterProject.boards[0].footprints = [added]
        let focus = try #require(StudioChangeFocus.make(
            projectID: id, before: bytes, after: encoder.encode(afterProject)))
        let roundTrip = try JSONDecoder().decode(StudioChangeFocus.self, from: encoder.encode(focus))
        #expect(roundTrip == focus)
        #expect(focus.summaryText(chinese: true).contains("C1"))
        #expect(focus.summaryText(chinese: false).contains("C1"))
        #expect(focus.summaryText(chinese: true) != focus.summaryText(chinese: false))
        for text in [focus.summaryText(chinese: true), focus.summaryText(chinese: false)] {
            #expect(!text.lowercased().contains("test"))
            #expect(!text.contains("测试"))
            #expect(!text.contains("studio.edit"))
        }

        // Forward/backward receipt tolerance: missing counts and arrays decode as empty.
        let minimal = Data(#"{"projectID":"\#(id.uuidString)","surface":"canvas"}"#.utf8)
        let decoded = try JSONDecoder().decode(StudioChangeFocus.self, from: minimal)
        #expect(decoded.projectID == id && decoded.surface == .canvas)
        #expect(decoded.targets.isEmpty && decoded.deletedTargets.isEmpty)
        #expect(!decoded.hasChanges)
    }
}
#endif
