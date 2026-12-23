// SPDX-License-Identifier: MPL-2.0
import Foundation
import SwiftUI
import FloeToolboxUtilities

@MainActor public final class ToolboxQRGenerator: ObservableObject {
    // The text field can write the same value again when editing ends.
    // Compare the payload bytes, including canonically equivalent Unicode.
    @Published public var input = "" {
        didSet { if !input.utf8.elementsEqual(oldValue.utf8) { invalidate() } }
    }
    @Published public var correction: ToolboxQR.Correction = .medium { didSet { if correction != oldValue { invalidate() } } }
    @Published public var scale = 8 { didSet { if scale != oldValue { invalidate() } } }
    @Published public private(set) var png: Data?
    @Published public private(set) var failed = false
    @Published public private(set) var busy = false
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private actor Renderer {
        func render(_ input: String, _ level: ToolboxQR.Correction, _ scale: Int) throws -> Data {
            try Task.checkCancellation()
            return try ToolboxQR.png(text: input, correction: level, scale: scale)
        }
    }
    private let renderer = Renderer()
    public init() {}

    private func invalidate() {
        generation = UUID()
        task?.cancel()
        task = nil
        png = nil
        failed = false
        busy = false
    }

    public func cancel() {
        if busy { invalidate() }
    }

    public func start() {
        invalidate()
        let token = generation, text = input, level = correction, size = scale, renderer = renderer
        busy = true
        task = Task { [weak self] in
            let image = try? await renderer.render(text, level, size)
            guard let self, token == self.generation, !Task.isCancelled else { return }
            self.png = image
            self.failed = image == nil
            self.busy = false
            self.task = nil
        }
    }

    public func generate() {
        invalidate()
        png = try? ToolboxQR.png(text: input, correction: correction, scale: scale)
        failed = png == nil
    }
}

public struct ToolboxQRSettings: View {
    @ObservedObject private var model: ToolboxQRGenerator
    @Environment(\.locale) private var locale
    public init(_ model: ToolboxQRGenerator) { self.model = model }

    public var body: some View {
        DisclosureGroup(workbenchText("生成选项", "Options", locale)) {
            Picker(workbenchText("纠错等级", "Error correction", locale), selection: $model.correction) {
                ForEach(ToolboxQR.Correction.allCases, id: \.self) { level in
                    Text(verbatim: level.rawValue).tag(level)
                }
            }.pickerStyle(.segmented).accessibilityIdentifier("toolbox.qr.correction")
            Picker(workbenchText("图片倍率", "Image scale", locale), selection: $model.scale) {
                ForEach([4, 8, 12, 16], id: \.self) { size in
                    Text(verbatim: "\(size)×").tag(size)
                }
            }.pickerStyle(.segmented).accessibilityIdentifier("toolbox.qr.scale")
        }
    }
}
