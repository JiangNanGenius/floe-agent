// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import Vision
import FloeToolboxUtilities
@testable import FloeMacToolbox

@Suite(.serialized) @MainActor struct EverydayWorkflowTests {
    private func settle(_ busy: () -> Bool) async throws {
        for _ in 0..<500 {
            if !busy() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    @Test func latestOnlyAndRetry() async throws {
        let model = MacTextUtilityModel()
        model.input = "[" + String(repeating: "true,", count: 150_000) + "false]"
        model.start(.formatJSON)
        #expect(model.busy)
        let bad = "{\n  \"名称\": }\n"
        model.input = bad
        model.start(.compactJSON)
        try await settle { model.busy }
        #expect(model.input == bad && model.output.isEmpty && model.failed)
        #expect(model.position?.line == 2 && model.position?.column != nil)
        model.input = #"{"b":2,"a":1}"#
        model.start(.sortJSON)
        try await settle { model.busy }
        #expect(model.output == #"{"a":1,"b":2}"# && !model.failed)
        model.start(.formatJSON)
        model.invalidate()
        await Task.yield()
        #expect(!model.busy && model.output.isEmpty && model.lastAction == nil)
        model.input = String(repeating: "a", count: 1_048_577)
        model.start(.urlEncode)
        try await settle { model.busy }
        #expect(model.output.isEmpty && model.failed)
    }

    @Test func conversionAndUndo() async throws {
        let text = "中文 + 42\n验收"
        for action in [MacTextAction.base64Encode, .urlEncode] {
            let model = MacTextUtilityModel()
            model.input = text
            model.start(action)
            try await settle { model.busy }
            let encoded = model.output
            let next = try #require(model.useOutput())
            #expect(model.input == encoded && model.output.isEmpty && model.canUndo)
            model.start(next)
            try await settle { model.busy }
            #expect(model.output == text)
            #expect(model.undo() == action)
            #expect(model.input == text && model.output.isEmpty && !model.canUndo)
        }
    }

    @Test func qrReadbackAndInvalidation() async throws {
        let model = MacQRModel(importImage: { nil })
        let generator = model.generator
        let text = "中文 + 42\n报价"
        #expect(generator.scale == 8 && generator.correction == .medium)
        for (i, level) in ToolboxQR.Correction.allCases.enumerated() {
            generator.correction = level
            generator.scale = [4, 8, 12, 16][i]
            model.input = text
            generator.start()
            try await settle { generator.busy }
            let data = try #require(model.png)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: file) }
            try data.write(to: file, options: .withoutOverwriting)
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            try VNImageRequestHandler(url: file).perform([request])
            #expect(request.results?.first?.payloadStringValue == text)
            generator.scale = 8
            #expect(model.png == nil)
        }
        generator.start()
        model.input = "changed"
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.png == nil && !generator.busy)
        model.input = String(repeating: "中", count: 342)
        generator.start()
        try await settle { generator.busy }
        #expect(model.png == nil && model.generationFailed)
    }
}
