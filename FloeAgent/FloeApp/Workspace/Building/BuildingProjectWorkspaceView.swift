// SPDX-License-Identifier: MPL-2.0
// FloeApp — the single building-project surface shared by every CAD entry.
//
// The project owns Save/Close/Reopen; this wrapper only presents it and ends
// the presentation after the project's own close. A full-screen cover has no
// interactive dismissal, so a mounted working copy cannot be orphaned by a
// swipe. The project's failure/recovery screens keep their own exit.

#if canImport(UIKit) && canImport(FloeBuildingEditor)
import SwiftUI
import FloeBuildingEditor
import FloeCAD

@MainActor
struct BuildingProjectWorkspaceView: View {
    let projectDirectory: URL
    let assetLibraryDirectory: URL
    let launch: BuildingEditorLaunch
    var importingNativeDocument: URL? = nil
    var spaceRecordID: UUID? = nil
    var opensAssistantOnLoad: Bool = false
    let onFinished: () -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @State private var finished = false
    @State private var preview: DeliveryPreview?
    @State private var presenterID = UUID()
    @State private var buildingMount: BuildingStudioMount?
    @State private var assistant: StudioAssistantDocument?
    @State private var assistantError: String?
    @State private var openedAssistantOnLoad = false
    @State private var mountedContext: BuildingEditorToolContext?
    @State private var showingFloorsAndQuantities = false

    private struct DeliveryPreview: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        BuildingEditorProjectHost(projectDirectory: projectDirectory,
                                  assetLibraryDirectory: assetLibraryDirectory,
                                  launch: launch,
                                  hostActions: BuildingEditorHostActions(
                                    requestAssistant: { context in
                                        openAssistant(context)
                                    },
                                    projectDidMount: { context in
                                        mountedContext = context
                                        guard opensAssistantOnLoad, !openedAssistantOnLoad else { return }
                                        openedAssistantOnLoad = true
                                        openAssistant(context)
                                    },
                                    beforeDeparture: { _ in
                                        showingFloorsAndQuantities = false
                                        mountedContext = nil
                                        if let mount = buildingMount {
                                            try await environment.studioCoordinator.retireBuildingAssistant(mount).value
                                            buildingMount = nil
                                        }
                                        return true
                                    },
                                    didClose: { finished = true },
                                    previewFile: { preview = DeliveryPreview(url: $0) },
                                    decodePlan: { data, name in
                                        try await CADDrawingModelBridge.decode(data: data, name: name, purpose: .buildingFloorplan)
                                    },
                                    renderPlan: { data, page in try await BuildingFloorPDF.render(data, page: page) },
                                    encodeDWG: { try await CADDrawingModelBridge.encodeDWG($0) },
                                    encodeIFC: { data in
                                        let host = CADBuildingLocalIFCHost()
                                        defer { host.close() }
                                        return try await host.run(input: data).ifc
                                    },
                                    publishCopy: { receipt, url in
                                        _ = try await PersonalContentService.shared.publishBuildingCopy(receipt, at: url)
                                    }),
                                  importingNativeDocument: importingNativeDocument,
                                  spaceRecordID: spaceRecordID)
            .interactiveDismissDisabled(true)
            .toolbar {
                if mountedContext != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showingFloorsAndQuantities = true } label: {
                            Label(IDELanguageRunText.t("楼层与数量", "Floors & quantities"), systemImage: "building.2.crop.circle")
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("building.floorsAndQuantities.open")
                    }
                }
            }
            .sheet(isPresented: $showingFloorsAndQuantities) {
                if let mountedContext { BuildingFloorQuantitySheet(context: mountedContext) }
            }
            .onChange(of: finished) { _, value in if value { onFinished() } }
            .onDisappear {
                showingFloorsAndQuantities = false
                mountedContext = nil
                if let mount = buildingMount {
                    let studio = environment.studioCoordinator
                    let stop = studio.retireBuildingAssistant(mount)
                    Task { do { try await stop.value } catch { studio.buildingProjects.remove(mount) } }
                }
            }
            .sheet(item: $assistant) { document in
                StudioAssistantView(document: document, onClose: { assistant = nil })
            }
            .alert(IDELanguageRunText.t("助手暂未打开", "Unable to open assistant"),
                   isPresented: Binding(get: { assistantError != nil }, set: { if !$0 { assistantError = nil } })) {
                Button(IDELanguageRunText.t("好", "OK"), role: .cancel) { assistantError = nil }
            } message: { Text(assistantError ?? "") }
            .sheet(item: $preview) { item in
                NavigationStack {
                    InlinePDFReader(url: item.url)
                        .navigationTitle(item.url.lastPathComponent)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("workspace.workspace_canvas_view.done") { preview = nil }
                            }
                        }
                }
            }
    }

    /// One native assistant path for both the toolbar and "ask AI on open".
    /// The mount is created only from the project's real tool context.
    private func openAssistant(_ context: BuildingEditorToolContext) {
        do {
            let mount = try environment.studioCoordinator.buildingProjects.attach(
                context, directory: projectDirectory, presenterID: presenterID)
            buildingMount = mount
            assistant = .building(mount)
        } catch { assistantError = error.localizedDescription }
    }

}
#endif

#if canImport(UIKit) && canImport(PDFKit)
import CoreGraphics
import FloeCore
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Render only the selected one-based page. No document or page object escapes the gate.
nonisolated enum BuildingFloorPDF {
    static let maximumPages = 500
    static let maximumPixels = 8_000_000
    static let maximumBytes = 4 * 1024 * 1024

    enum Failure: LocalizedError, Equatable {
        case invalid, encrypted, tooLarge, tooManyPages, invalidPage, geometry, encoding

        var errorDescription: String? {
            switch self {
            case .invalid:
                BuildingQuantityText.t("无法读取 PDF，请选择有效的 PDF 文件。", "Can’t read this PDF. Choose a valid PDF file.")
            case .encrypted:
                BuildingQuantityText.t("无法使用加密的 PDF，请选择未加密的副本。", "Choose an unencrypted copy of the PDF.")
            case .tooLarge:
                BuildingQuantityText.t("请选择不超过 32 MiB 的 PDF。", "Choose a PDF no larger than 32 MiB.")
            case .tooManyPages:
                BuildingQuantityText.t("PDF 超过 500 页，请先提取需要的页面。", "This PDF exceeds 500 pages. Extract the pages you need first.")
            case .invalidPage:
                BuildingQuantityText.t("页码超出范围，请重新选页。", "Page number out of range. Choose another page.")
            case .geometry:
                BuildingQuantityText.t("页面尺寸或旋转角度不受支持，请重新选页。", "Unsupported page size or rotation. Choose another page.")
            case .encoding:
                BuildingQuantityText.t("无法生成底图，请选择其他页面。", "Can’t create a floor plan image. Choose another page.")
            }
        }
    }

    nonisolated static func render(_ source: Data, page: Int) async throws -> (image: Data, pages: Int) {
        try Task.checkCancellation()
        guard !source.isEmpty else { throw Failure.invalid }
        guard source.count <= 32 * 1024 * 1024 else { throw Failure.tooLarge }
        guard page > 0 else { throw Failure.invalidPage }
        let worker = Task.detached(priority: .userInitiated) {
            try FloeCore.PDFKitGate.run {
                try Task.checkCancellation()
                do {
                    return try withPDFExceptionGuard {
                        try autoreleasepool { try renderPage(source, page: page) }
                    }
                } catch let failure as Failure { throw failure }
                catch is CancellationError { throw CancellationError() }
                catch { throw Failure.invalid }
            }
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: { worker.cancel() }
    }

    private static func renderPage(_ source: Data, page: Int) throws -> (image: Data, pages: Int) {
        guard let document = PDFDocument(data: source) else { throw Failure.invalid }
        guard !document.isEncrypted, !document.isLocked else { throw Failure.encrypted }
        let count = document.pageCount
        guard count > 0 else { throw Failure.invalid }
        guard count <= maximumPages else { throw Failure.tooManyPages }
        guard page <= count else { throw Failure.invalidPage }
        guard let selected = document.page(at: page - 1), let ref = selected.pageRef else { throw Failure.invalid }
        let crop = ref.getBoxRect(.cropBox), media = ref.getBoxRect(.mediaBox)
        for box in [crop, media] {
            guard [box.minX, box.minY, box.maxX, box.maxY].allSatisfy({ $0.isFinite }),
                  box.width > 0, box.height > 0, box.width <= 200_000, box.height <= 200_000 else {
                throw Failure.geometry
            }
        }
        let visible = crop.intersection(media)
        guard !visible.isNull, !visible.isEmpty, ref.rotationAngle % 90 == 0 else { throw Failure.geometry }
        let sideways = ref.rotationAngle % 180 != 0
        let w = sideways ? visible.height : visible.width
        let h = sideways ? visible.width : visible.height
        let scale = min(3072 / max(w, h), sqrt(CGFloat(maximumPixels) / (w * h)))
        guard scale.isFinite, w * scale >= 1, h * scale >= 1 else { throw Failure.geometry }
        let width = Int(w * scale), height = Int(h * scale)
        guard width <= 3072, height <= 3072, width * height <= maximumPixels,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Failure.geometry }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        // Quartz fits down but does not enlarge a small box. Transform at the
        // rotated page's own point size, then apply the raster scale explicitly.
        let points = CGRect(x: 0, y: 0, width: w, height: h)
        let matrix = ref.getDrawingTransform(.cropBox, rect: points, rotate: 0, preserveAspectRatio: true)
        guard [matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty].allSatisfy({ $0.isFinite }) else {
            throw Failure.geometry
        }
        try Task.checkCancellation()
        let fit = min(rect.width / w, rect.height / h)
        context.translateBy(x: (rect.width - w * fit) / 2, y: (rect.height - h * fit) / 2)
        context.scaleBy(x: fit, y: fit)
        context.concatenate(matrix)
        context.clip(to: visible)
        context.interpolationQuality = .high
        context.drawPDFPage(ref)
        try Task.checkCancellation()
        guard let image = context.makeImage() else { throw Failure.encoding }
        return (try encode(image), count)
    }

    // Downsample the same rendered bitmap, never parse or draw the source again.
    static func encode(_ image: CGImage) throws -> Data {
        var edge = min(3072, max(image.width, image.height))
        while edge > 0 {
            try Task.checkCancellation()
            let result: Data? = try autoreleasepool {
                let bytes = NSMutableData()
                guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw Failure.encoding }
                let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.94,
                                                 kCGImageDestinationImageMaxPixelSize: edge]
                CGImageDestinationAddImage(output, image, options as CFDictionary)
                guard CGImageDestinationFinalize(output), bytes.length > 0 else { throw Failure.encoding }
                return bytes.length <= maximumBytes ? bytes as Data : nil
            }
            if let result { return result }
            edge = edge * 3 / 4
        }
        throw Failure.encoding
    }
}
#endif
