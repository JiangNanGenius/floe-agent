// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloePrintCore

private func boxMesh(width: Float, depth: Float, height: Float, offset: SIMD3<Float> = .zero) throws -> PrintMesh {
    let x = offset.x, y = offset.y, z = offset.z
    let v: [[Float]] = [[x,y,z],[x+width,y,z],[x+width,y+depth,z],[x,y+depth,z],
                        [x,y,z+height],[x+width,y,z+height],[x+width,y+depth,z+height],[x,y+depth,z+height]]
    let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
    return try PrintMesh(positions: faces.flatMap { $0.flatMap { v[$0] } })
}

private func boundsOf(_ mesh: PrintMesh) -> (low: SIMD3<Double>, high: SIMD3<Double>) {
    var low = SIMD3<Double>(repeating: .infinity), high = -low
    for i in stride(from: 0, to: mesh.positions.count, by: 3) {
        for axis in 0..<3 {
            low[axis] = min(low[axis], Double(mesh.positions[i + axis]))
            high[axis] = max(high[axis], Double(mesh.positions[i + axis]))
        }
    }
    return (low, high)
}

@Test func crossPlatePackingSeparatesToolsReusesPlatesAndLocatesOverflow() throws {
    var machine = PrintMachineConfiguration()
    machine.bedWidth = 100; machine.bedDepth = 100; machine.buildHeight = 50
    let a = PrintLayoutObject(id: UUID(), name: "A", toolID: 0, mesh: try boxMesh(width: 60, depth: 60, height: 10, offset: SIMD3(5, 7, -3)))
    let b = PrintLayoutObject(id: UUID(), name: "B", toolID: 0, mesh: try boxMesh(width: 60, depth: 60, height: 10))
    let c = PrintLayoutObject(id: UUID(), name: "C", toolID: 1, mesh: try boxMesh(width: 40, depth: 40, height: 12))
    let d = PrintLayoutObject(id: UUID(), name: "D", toolID: 0, mesh: try boxMesh(width: 38, depth: 38, height: 5))

    // Tool 0 needs two plates and tool 1 needs one: two plates cannot hold all three bins.
    do {
        _ = try PrintCrossPlateLayout.plan(objects: [a, b, c, d], on: machine, existingPlates: 2, allowNewPlates: false)
        Issue.record("Expected noSpace across tool groups")
    } catch let failure as PrintLayoutFailure {
        #expect(failure.reason == .noSpace && failure.objectIDs == [c.id])
    }
    let plan = try PrintCrossPlateLayout.plan(objects: [a, b, c, d], on: machine, existingPlates: 3, allowNewPlates: false)
    #expect(plan.plates.count == 3)
    #expect(plan.plates.map(\.toolID) == [0, 0, 1])
    #expect(plan.plates[0].objectIDs == [a.id, d.id])
    #expect(plan.plates[1].objectIDs == [b.id])
    #expect(plan.plates[2].objectIDs == [c.id])

    // Orientation, scale and Z height are preserved; only translation changes.
    let placedA = try #require(plan.meshes[a.id])
    let boundsA = boundsOf(placedA)
    #expect(abs((boundsA.high.z - boundsA.low.z) - 10) < 1e-5)
    #expect(abs(boundsA.low.z) < 1e-5)
    let boundsD = boundsOf(try #require(plan.meshes[d.id]))
    #expect(boundsD.low.x - boundsA.high.x >= 2 - 1e-5)
    for mesh in plan.meshes.values { _ = try PrintInput(mesh: mesh, preset: .genericMarlinPLA, machine: machine) }

    // Existing single-plate limit reports every unplaced object instead of a generic failure.
    let fullA = PrintLayoutObject(id: UUID(), name: "Full A", toolID: 0, mesh: try boxMesh(width: 100, depth: 100, height: 5))
    let fullB = PrintLayoutObject(id: UUID(), name: "Full B", toolID: 0, mesh: try boxMesh(width: 100, depth: 100, height: 5))
    do {
        _ = try PrintCrossPlateLayout.plan(objects: [fullA, fullB], on: machine, existingPlates: 1, allowNewPlates: false)
        Issue.record("Expected noSpace")
    } catch let failure as PrintLayoutFailure {
        #expect(failure.reason == .noSpace && failure.objectIDs == [fullB.id])
    }
    let grown = try PrintCrossPlateLayout.plan(objects: [fullA, fullB], on: machine, existingPlates: 1, allowNewPlates: true)
    #expect(grown.plates.count == 2)

    let tall = PrintLayoutObject(id: UUID(), name: "Tall", toolID: 0, mesh: try boxMesh(width: 5, depth: 5, height: 80))
    do {
        _ = try PrintCrossPlateLayout.plan(objects: [a, tall], on: machine, existingPlates: 2)
        Issue.record("Expected tooLarge")
    } catch let failure as PrintLayoutFailure {
        #expect(failure.reason == .tooLarge && failure.objectIDs == [tall.id])
    }
}

@Test func sliceMetricsMeasureActualGCodeAndCTBBytes() throws {
    let gcode = Data("G90\nM83\nG1 Z0.2 F600\nG1 X10 Y0 E1\nG1 Z0.4\nG1 X0 E1\n".utf8)
    let fdm = try PrintSliceMetrics.measure(data: gcode, format: .gcode)
    #expect(fdm.layerCount == 2 && fdm.filamentMM == 2 && fdm.extrusionMoves == 2)
    #expect(!fdm.hasUnknownFeed && abs((fdm.estimatedSeconds ?? 0) - 2.04) < 1e-6)

    let missingFeed = Data("G90\nM83\nG1 X10 Y0 Z0.2 E1\n".utf8)
    let unknown = try PrintSliceMetrics.measure(data: missingFeed, preset: .genericMarlinPLA)
    #expect(unknown.hasUnknownFeed && unknown.estimatedSeconds == nil)

    // Minimal valid CTB v3 header with two regular layers and one bottom layer.
    var ctb = Data(count: 112 + 3 * 36 + 3)
    func put32(_ offset: Int, _ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { ctb.replaceSubrange(offset..<offset+4, with: $0) }
    }
    func putFloat(_ offset: Int, _ value: Float) { put32(offset, value.bitPattern) }
    put32(0, 0x12fd0086); put32(4, 3)
    putFloat(8, 120); putFloat(12, 68); putFloat(0x20, 0.05)
    putFloat(0x24, 2.5); putFloat(0x28, 25)
    put32(0x30, 1); put32(0x40, 112); put32(0x44, 3)
    put32(0x34, 960); put32(0x38, 544)
    for i in 0..<3 {
        let o = 112 + i * 36
        putFloat(o, Float(i + 1) * 0.05); putFloat(o + 4, 2.5)
        put32(o + 12, UInt32(112 + 3 * 36 + i)); put32(o + 16, 1)
        ctb[112 + 3 * 36 + i] = 0
    }
    let resin = try PrintSliceMetrics.measure(data: ctb, format: .ctbV3)
    #expect(resin.layerCount == 3 && resin.filamentMM == nil)
    #expect(abs((resin.estimatedSeconds ?? 0) - 30) < 1e-6)
}

@Test func geometryValidatorSeparatesBlockingErrorsFromAdvisoryWarnings() throws {
    let plate = UUID(), goodID = UUID(), floatID = UUID(), outsideID = UUID()
    let good = try PrintMeshCheck.inspect(boxMesh(width: 10, depth: 10, height: 10))
    let floating = try PrintMeshCheck.inspect(boxMesh(width: 10, depth: 10, height: 10, offset: SIMD3(20, 0, 5)))
    let outside = try PrintMeshCheck.inspect(boxMesh(width: 250, depth: 10, height: 10))
    let open = try PrintMeshCheck.inspect(PrintMesh(positions: Array(boxMesh(width: 4, depth: 4, height: 4).positions.dropFirst(9))))
    let machine = PrintMachineConfiguration.generic(for: .genericMarlinPLA)

    let report = PrintGeometryValidator.evaluate(plateID: plate, objects: [
        .init(id: goodID, name: "Good", toolID: 0, check: good),
        .init(id: floatID, name: "Float", toolID: 0, check: floating),
        .init(id: outsideID, name: "Outside", toolID: 0, check: outside)
    ], machine: machine)
    #expect(!report.canSlice && report.errors.count == 1 && report.errors[0].objectIDs == [outsideID])
    #expect(report.warnings.contains { $0.kind == .floating && $0.objectIDs == [floatID] })
    #expect(report.triangleCount == 36)

    let mixed = PrintGeometryValidator.evaluate(plateID: plate, objects: [
        .init(id: goodID, name: "Good", toolID: 0, check: good),
        .init(id: floatID, name: "Open", toolID: 1, check: open)
    ], machine: machine)
    #expect(!mixed.canSlice && mixed.errors.contains { $0.kind == .mixedTools })
    #expect(mixed.warnings.contains { $0.kind == .openEdges && $0.count == 3 })

    let single = PrintGeometryValidator.evaluate(plateID: plate, objects: [
        .init(id: goodID, name: "Good", toolID: 0, check: good)
    ], machine: machine)
    #expect(single.canSlice && single.issues.isEmpty)
}

@Test func presetTemplatesAndSettingsOverridesValidateAndRoundTrip() throws {
    for preset in PrintPreset.allCases {
        let builtIns = PrintPresetTemplate.builtIns(for: preset)
        #expect(builtIns.count >= 4)
        for template in builtIns {
            let validated = try template.validated()
            #expect(validated.settings.preset == preset)
            #expect(validated.settings.processSettings[preset == .genericMarlinPLA ? "sliceHeight" : "slaSlice"] == nil)
            let decoded = try JSONDecoder().decode(PrintPresetTemplate.self, from: JSONEncoder().encode(template))
            #expect(decoded == template)
        }
    }
    var invalid = PrintPresetTemplate(name: "Bad", settings: PrintPresetTemplate.defaults(for: .genericMarlinPLA))
    invalid.settings.layerHeight = 0
    #expect(throws: PrintError.self) { try invalid.validated() }
}
