// SPDX-License-Identifier: MPL-2.0
import XCTest
import Foundation
import SceneKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import simd
@testable import FloeElectronicsUI
import FloeElectronicsCore

private actor CountingModelLoader: EDBoard3DModelLoading {
    var calls = 0
    var active = 0
    var maximumActive = 0
    let geometry: EDBoard3DModelGeometry
    let delay: Duration
    init(geometry: EDBoard3DModelGeometry, delay: Duration = .zero) {
        self.geometry = geometry; self.delay = delay
    }
    func loadModel(_ reference: EDAFootprintModelReference,
                   cancellation: EDBoard3DModelCancellation) async throws -> EDBoard3DModelGeometry {
        calls += 1; active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if delay > .zero { try? await Task.sleep(for: delay) }
        guard !cancellation.isCancelled else { throw EDBoard3DModelLoadError.cancelled }
        return geometry
    }
    func snapshot() -> (calls: Int, maximumActive: Int) { (calls, maximumActive) }
}

@MainActor
final class EDBoard3DModelSceneTests: XCTestCase {
    private func geometry(positions: Int = 4) -> EDBoard3DModelGeometry {
        let pos = (0..<positions).map { SIMD3<Float>(Float($0) * 0.1, 0, 0) }
        let part = EDBoard3DModelPart(name: "body", positions: pos, normals: Array(repeating: SIMD3<Float>(0, 0, 1), count: positions),
            indices: Array(0..<max(3, positions / 2 * 3)).map { UInt32($0 % max(1, positions)) })
        return .init(parts: [part], triangleCount: part.indices.count / 3, bufferBytes: part.cpuBytes)
    }
    private func bigGeometry() -> EDBoard3DModelGeometry {
        let vertices = 600_000
        let positions = Array(repeating: SIMD3<Float>(0, 0, 0), count: vertices)
        let normals = Array(repeating: SIMD3<Float>(0, 0, 1), count: vertices)
        let indices = Array(repeating: UInt32(0), count: vertices * 2)
        let part = EDBoard3DModelPart(name: "big", positions: positions, normals: normals, indices: indices)
        return .init(parts: [part], triangleCount: indices.count / 3, bufferBytes: part.cpuBytes)
    }
    private func project(references: [EDAFootprintModelReference], placements: Int) -> EDAProject {
        var project = EDAProject(title: "3D test")
        var definition = EDAFootprintDefinition(name: "Body")
        definition.modelReferences = references
        project.footprints = [definition]
        project.boards[0].footprints = (0..<placements).map { index in
            EDAFootprint(definitionID: definition.id, position: .init(Double(index) * 10, 0))
        }
        return project
    }
    private func reference(_ id: String, offset: [Double] = [0, 0, 0],
                           rotation: [Double] = [0, 0, 0], scale: [Double] = [1, 1, 1])
        -> EDAFootprintModelReference {
        .init(modelID: "model:test:" + id, sourceID: "test", sourcePath: id, fileName: id,
            format: "step", gitBlobSHA1: String(repeating: "a", count: 40),
            offsetMillimetres: offset, rotationDegrees: rotation, scale: scale)
    }

    func testBoardSurfaceUsesActualLayersBackUVMaskAndCurrentFill() async throws {
        var project = EDAProject(title: "Surfaces")
        let definition = EDAFootprintDefinition(name: "Asymmetric", pads: [
            .init(number: "1", position: .init(2, 0), size: .init(2, 1), angle: 90, shape: .rectangle,
                  layers: ["F.Cu", "F.Mask"])
        ], graphics: [.line(.init(0, 2), .init(0, 4), width: 0.3)],
           graphicLayers: [.init(layerID: "F.SilkS", kind: .silkscreen)])
        project.footprints = [definition]
        var board = EDABoard(outline: [.init(-5, -5), .init(15, -5), .init(15, 5), .init(-5, 5)])
        board.footprints = [.init(definitionID: definition.id, position: .init(9, 1), angle: 90, side: "B.Cu")]
        board.tracks = [.init(netID: "a", width: 0.5, points: [.init(-3, 3), .init(3, 3)])]
        board.graphics = [.line(.init(-3, 3), .init(-1, 3), width: 0.25),
                          .line(.init(-3, 1), .init(-1, 1), width: 0.25)]
        board.graphicLayers = [.init(layerID: "F.Mask", kind: .mask), .init(layerID: "F.Fab", kind: .fabrication)]
        var zone = EDAZone(netID: "b", outline: [.init(-3, -4), .init(2, -4), .init(-3, 0)])
        zone.filledPolygons = [zone.outline]
        zone.fillRevision = project.revision
        board.zones = [zone]
        let bounds = CGRect(x: -5, y: -5, width: 20, height: 10)
        let faces = await EDBoardSurface(board: board, revision: project.revision, definitions: [definition.id: definition], bounds: bounds).textures()
        let front = try XCTUnwrap(faces.front), back = try XCTUnwrap(faces.back)
        // Device RGB is encoded RGBA, row zero corresponds to maximum board Y.
        func red(_ image: CGImage, _ x: CGFloat, _ y: CGFloat) throws -> UInt8 {
            let col = Int((x - bounds.minX) * CGFloat(image.width) / bounds.width)
            let row = Int((bounds.maxY - y) * CGFloat(image.height) / bounds.height)
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            return bytes[row * image.bytesPerRow + col * 4]
        }
        let green = try red(front, 4, 0)
        XCTAssertEqual(try red(front, -2, 1), green, "Fabrication graphics are not silk")
        XCTAssertGreaterThan(try red(front, 1, 3), green, "Masked trace")
        XCTAssertGreaterThan(try red(front, -2, 3), 200, "Exposed copper")
        XCTAssertGreaterThan(try red(front, -2, -3), green, "Current copper fill")
        XCTAssertEqual(try red(front, 9, -1), green, "No reverse-side bleed")
        // The bottom footprint flips local X and rotates 90 degrees. Its pad
        // lands at (9,-1) and the mesh's reverse U maps that to texture X=1.
        XCTAssertGreaterThan(try red(back, 1.75, -1), 200)
        XCTAssertEqual(try red(back, 1, -1.75), green)
        XCTAssertGreaterThan(try red(back, 4, 1), 230, "Mirrored local silkscreen")
        XCTAssertEqual(try red(back, 12, 3), green)
        project.revision += 1
        let stale = await EDBoardSurface(board: board, revision: project.revision, definitions: [definition.id: definition], bounds: bounds).textures()
        XCTAssertEqual(try red(XCTUnwrap(stale.front), -2, -3), green)
    }

    func testBoundedSurfacesAttachWithoutModelLoaderAndReleaseOnInvalidBoard() async throws {
        var project = EDAProject(title: "Large")
        project.boards[0].outline = [.zero, .init(2000, 0), .init(2000, 500), .init(0, 500)]
        project.boards[0].vias = [
            .init(netID: "a", position: .init(10, 10)),
            .init(netID: "b", position: .init(15, 15), endLayer: "In1.Cu"),
            .init(netID: "c", position: .init(20, 20), maskLayers: [])
        ]
        XCTAssertEqual(project.boards[0].vias.map(\.hasSurfaceThroughHole), [true, false, false])
        let renderer = EDBoard3DRenderer()
        await renderer.load(project: project, boardID: nil, loader: nil)
        let root = renderer.scene.rootNode
        let name = "electronics.3d.board"
        let shape = try XCTUnwrap(root.childNode(withName: name, recursively: true)?.geometry as? SCNShape)
        XCTAssertEqual(shape.materials.count, 3)
        for material in shape.materials.prefix(2) {
            let contents = try XCTUnwrap(material.diffuse.contents)
            XCTAssertEqual(CFGetTypeID(contents as CFTypeRef), CGImage.typeID)
            guard CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return }
            let image = contents as! CGImage
            XCTAssertEqual(image.width, 1536)
            XCTAssertEqual(image.height, 384)
        }
        project.boards = []
        await renderer.load(project: project, boardID: nil, loader: nil)
        XCTAssertNil(root.childNode(withName: name, recursively: true))
    }

    func testMatrixUsesBoardCenteredThicknessAndBottomOffsetOnce() {
        let topReference = reference("top.step", offset: [1, 2, 3], rotation: [0, 90, 0])
        let topFootprint = EDAFootprint(definitionID: UUID(), position: .init(10, 20))
        let top = EDBoard3DRenderer.modelMatrix(reference: topReference, footprint: topFootprint, boardThickness: 1.6)
            * SIMD4<Float>(2, 0, 0, 1)
        XCTAssertEqual(top.x, 11, accuracy: 0.0001)
        XCTAssertEqual(top.y, 22, accuracy: 0.0001)
        XCTAssertEqual(top.z, 5.8, accuracy: 0.0001)

        let bottomReference = reference("bottom.step", offset: [0, 0, 1])
        var bottomFootprint = EDAFootprint(definitionID: UUID(), position: .zero)
        bottomFootprint.side = "B.Cu"
        let bottom = EDBoard3DRenderer.modelMatrix(reference: bottomReference, footprint: bottomFootprint, boardThickness: 1.6)
            * SIMD4<Float>(0, 2, 0, 1)
        XCTAssertEqual(bottom.x, 0, accuracy: 0.0001)
        XCTAssertEqual(bottom.y, 2, accuracy: 0.0001)
        // Board is centered at +/-0.8; the authored bottom offset is negated
        // exactly once by the native bottom-side Y flip: -1 - 0.8 = -1.8.
        XCTAssertEqual(bottom.z, -1.8, accuracy: 0.0001)
    }

    func testDuplicateSourceUsesOneLoaderCallAndOneSharedSceneKitGeometry() async {
        let loader = CountingModelLoader(geometry: geometry())
        var project = EDAProject(title: "Dedup")
        var definition = EDAFootprintDefinition(name: "Same body")
        definition.modelReferences = [reference("shared.step")]
        project.footprints = [definition]
        project.boards[0].footprints = [
            EDAFootprint(definitionID: definition.id, position: .zero),
            EDAFootprint(definitionID: definition.id, position: .init(5, 0))
        ]
        let renderer = EDBoard3DRenderer()
        await renderer.load(project: project, boardID: project.boards[0].id, loader: loader)
        await renderer.waitUntilIdle()
        let calls = await loader.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(renderer.renderedModelCount, 2)
        XCTAssertEqual(renderer.uniqueSceneGeometryCount, 1)
        let nodes = renderer.scene.rootNode.childNodes(passingTest: { node, _ in
            node.name?.hasPrefix("electronics.3d.model.") == true
        })
        XCTAssertEqual(nodes.count, 2)
        let first = nodes[0].childNodes.first?.geometry
        let second = nodes[1].childNodes.first?.geometry
        XCTAssertNotNil(first); XCTAssertNotNil(second)
        XCTAssertEqual(ObjectIdentifier(first!), ObjectIdentifier(second!))
        XCTAssertEqual(renderer.state, .ready)
        renderer.stop()
        XCTAssertEqual(renderer.renderedModelCount, 0)
        XCTAssertEqual(renderer.scene.rootNode.childNodes(passingTest: { node, _ in node.name?.hasPrefix("electronics.3d.model.") == true }).count, 0)
    }

    func testSharedMaterialRetainsSourceColorAndTransparency() async throws {
        let original = geometry()
        let part = try XCTUnwrap(original.parts.first)
        let colored = EDBoard3DModelPart(name: "Contact", positions: part.positions, normals: part.normals,
                                          indices: part.indices, sourceRGBA: 0xd3af3880)
        let loader = CountingModelLoader(geometry: .init(parts: [colored], triangleCount: original.triangleCount,
                                                         bufferBytes: original.bufferBytes))
        let design = project(references: [reference("colors.step")], placements: 2)
        let renderer = EDBoard3DRenderer()
        await renderer.load(project: design, boardID: nil, loader: loader)
        await renderer.waitUntilIdle()
        let contacts = renderer.scene.rootNode.childNodes(passingTest: { node, _ in
            node.name == "electronics.3d.mesh.Contact"
        })
        XCTAssertEqual(contacts.count, 2)
        let material = try XCTUnwrap(contacts.first?.geometry?.firstMaterial)
        XCTAssertTrue(material === contacts.last?.geometry?.firstMaterial)
        XCTAssertEqual(material.transparency, 128.0 / 255, accuracy: 0.001)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
#if canImport(UIKit)
        let color = try XCTUnwrap(material.diffuse.contents as? UIColor)
        XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
#elseif canImport(AppKit)
        let color = try XCTUnwrap((material.diffuse.contents as? NSColor)?.usingColorSpace(.sRGB))
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
#endif
        XCTAssertEqual(red, 211.0 / 255, accuracy: 0.001)
        XCTAssertEqual(green, 175.0 / 255, accuracy: 0.001)
        XCTAssertEqual(blue, 56.0 / 255, accuracy: 0.001)
        renderer.stop()
    }

    func testAggregateBudgetRefusesSecondModelAndReportsPartialState() async {
        let loader = CountingModelLoader(geometry: bigGeometry())
        var project = EDAProject(title: "Budget")
        let first = EDAFootprintDefinition(name: "One")
        var firstWithRef = first; firstWithRef.modelReferences = [reference("one.step")]
        let second = EDAFootprintDefinition(name: "Two")
        var secondWithRef = second; secondWithRef.modelReferences = [reference("two.step")]
        project.footprints = [firstWithRef, secondWithRef]
        project.boards[0].footprints = [
            EDAFootprint(definitionID: first.id, position: .zero),
            EDAFootprint(definitionID: second.id, position: .init(10, 0))
        ]
        let renderer = EDBoard3DRenderer()
        await renderer.load(project: project, boardID: project.boards[0].id, loader: loader)
        await renderer.waitUntilIdle()
        XCTAssertEqual(renderer.renderedModelCount, 1)
        XCTAssertEqual(renderer.skippedModelCount, 1)
        XCTAssertLessThanOrEqual(renderer.retainedBytes, EDBoard3DRenderer.maximumAggregateBytes)
        XCTAssertTrue(renderer.status.contains("1"))
        XCTAssertNotNil(renderer.failureDetail)
        renderer.stop()
    }

    func testRapidReloadAndStopNeverOverlapModelParses() async {
        let loader = CountingModelLoader(geometry: geometry(positions: 4), delay: .milliseconds(120))
        let projectFixture = project(references: [reference("one.step")], placements: 1)
        let other = project(references: [reference("two.step")], placements: 1)
        let renderer = EDBoard3DRenderer()
        let first = Task { await renderer.load(project: projectFixture, boardID: projectFixture.boards[0].id, loader: loader) }
        try? await Task.sleep(for: .milliseconds(20))
        let second = Task { await renderer.load(project: other, boardID: other.boards[0].id, loader: loader) }
        await first.value
        await second.value
        await renderer.waitUntilIdle()
        let overlap = await loader.maximumActive
        XCTAssertEqual(overlap, 1)
        renderer.stop()
        await renderer.stopAndJoin()
        await renderer.load(project: projectFixture, boardID: projectFixture.boards[0].id, loader: loader)
        await renderer.waitUntilIdle()
        let finalOverlap = await loader.maximumActive
        XCTAssertEqual(finalOverlap, 1)
        XCTAssertEqual(renderer.renderedModelCount, 1)
    }
}
