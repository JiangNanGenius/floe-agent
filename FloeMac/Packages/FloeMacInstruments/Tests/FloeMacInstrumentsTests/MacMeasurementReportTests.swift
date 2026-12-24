// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreGraphics
import Testing
import FloeToolboxUtilities
@testable import FloeMacInstruments

@MainActor @Suite struct MacMeasurementReportTests {
    @Test func annotatedImageAndReportUseCurrentScale() async throws {
        let root = try MacToolboxTestRoot.makeDirectory("measurement-csv")
        defer { MacToolboxTestRoot.remove(root) }
        let data = try SyntheticImage.png(width: 400, height: 300)
        let source = root.appendingPathComponent("input.png")
        try data.write(to: source, options: .withoutOverwriting)
        let model = MacPhotoMeasureModel(unit: .centimeter)
        await model.load(data: try Data(contentsOf: source))
        model.addReferencePoint(pixel: .init(10,10))
        model.addReferencePoint(pixel: .init(110,10))
        model.referenceValueText = "10"
        model.applyCalibration()
        model.addVertex(pixel: .init(30,150))
        model.addVertex(pixel: .init(80,150))
        var previous: Data?
        for size in [10,20] {
            model.referenceValueText = String(size)
            model.applyCalibration()
            let expected = Double(size) / 2
            let label = model.unit.format(expected / 100)
            let labels = model.screenPrimitives.compactMap { item -> String? in
                if case let .label(_, value) = item { return value }
                return nil
            }
            #expect(labels.contains(label))
            let png = try model.annotatedPNGData()
            let file = root.appendingPathComponent("\(size).png")
            try png.write(to: file, options: .withoutOverwriting)
            #expect(try MacPhotoDecoder.decode(Data(contentsOf: file)).pixels == PhotoPoint(400,300))
            #expect(previous != png)
            previous = png
            let csv = root.appendingPathComponent("\(size).csv")
            model.clearExportError()
            model.exportMeasurementTable(to: csv)
            for _ in 0..<400 where model.lastExportError == nil { try await Task.sleep(for: .milliseconds(5)) }
            let result = try String(contentsOf: csv, encoding: .utf8)
            #expect(result.contains("Total,1,\(expected),cm,50.0"))
        }
        model.clearExportError()
        model.exportMeasurementTable(to: source)
        for _ in 0..<400 where model.lastExportError == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.lastExportError != nil)
        #expect(try Data(contentsOf: source) == data)
    }
}
