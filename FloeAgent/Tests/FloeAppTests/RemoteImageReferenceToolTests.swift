#if canImport(UIKit)
import CoreGraphics
import Foundation
import ImageIO
import Testing
import FloeCore
import FloeImages
import FloeModels
import FloeProviders
import FloeTools
@testable import FloeApp

@MainActor
struct RemoteImageReferenceToolTests {
    @Test func contractAndFailClosedInputs() throws {
        try ImageReferenceChecks.contract()
    }

    @Test func exactPublicEditingRoute() throws {
        try ImageReferenceChecks.routes()
    }

    @Test func editRoutingAndWorkspaceScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await ImageReferenceChecks.execute(in: root)
    }
}

// Use the real tool up to the paid request boundary. The fake provider only
// returns a synthetic artifact; all input processing and workspace copies run.
@MainActor
enum ImageReferenceChecks {
    struct Failure: Error { let line: Int }
    static func check(_ condition: Bool, line: Int = #line) throws {
        guard condition else { throw Failure(line: line) }
    }

    typealias Tool = RemoteImageGenerateTool
    static func decode(_ input: [String: Any]) throws -> Tool.Arguments {
        let data = try JSONSerialization.data(withJSONObject: input.merging(["prompt": " edit "]) { a, _ in a })
        return try JSONDecoder().decode(Tool.Arguments.self, from: data)
    }

    private static func editor() -> ModelProfile {
        ModelProfile(providerID: UUID(), remoteModelID: "img-x-pro", displayName: "编辑 Pro",
                     limits: .init(contextTokens: 4096, maxOutputTokens: 1),
                     capabilities: [.imageEditing], useSurfaces: [.imageGeneration])
    }

    static func routes() throws {
        let pro = editor()
        // "img-x" is generation-only and absent from the edit catalog.
        // The legacy generation matcher would pick "img-x-pro" by prefix.
        let catalog = [pro]
        for invalid in ["img-x", "x-pro", "imgxpro", "IMG-X-PRO", "编辑", "", "unknown"] {
            try check((try? Tool.publicRouteID(invalid, operation: .edit, models: catalog)) == nil)
        }
        for name in [pro.remoteModelID, pro.displayName] {
            try check(try Tool.publicRouteID(name, operation: .edit, models: catalog) == pro.id)
        }
        let other = editor()
        for pair in [[pro, other], [other, pro]] {
            for name in [pro.remoteModelID, pro.displayName] {
                try check((try? Tool.publicRouteID(name, operation: .edit, models: pair)) == nil)
            }
        }
        var alias = other
        alias.remoteModelID = "alternate"
        alias.displayName = pro.remoteModelID
        try check((try? Tool.publicRouteID(pro.remoteModelID, operation: .edit, models: [pro, alias])) == nil)
        try check(try Tool.publicRouteID("alternate", operation: .edit, models: [pro, alias]) == alias.id)
        var generator = pro
        generator.capabilities = [.imageGeneration]
        try check(try Tool.publicRouteID("img-x", operation: .generate, models: [generator]) == generator.id)
        let legacy = try decode(["modelID": pro.id.uuidString, "referenceImagePath": "a.png"])
        try check(legacy.model == nil && legacy.modelID == pro.id && legacy.operation == .edit)
        try check((try? decode(["modelName": pro.displayName, "referenceImagePath": "a.png"])) == nil)
    }

    static func contract() throws {
        let schema = try JSONSerialization.jsonObject(with: Data(Tool.parametersJSON.utf8)) as? [String: Any]
        let properties = schema?["properties"] as? [String: Any]
        for name in ["operation", "referenceImagePath", "referenceImagePaths"] {
            try check(properties?[name] != nil)
        }
        try check(Tool.riskLabels.isSuperset(of: [.readsFiles, .sendsDataToProvider, .writesFiles]))
        try check(Tool.toolDescription.contains("operation=edit") && Tool.toolDescription.utf8.count <= 1_024)
        try check(try decode([:]).operation == .generate)
        try check(try decode(["referenceImagePath": "参考图.png"]).operation == .edit)
        let paths = ["b.png", "a.png"]
        let edit = try decode(["operation": "edit", "referenceImagePaths": paths])
        try check(edit.operation == .edit && edit.referencePaths == paths)
        let invalid: [[String: Any]] = [
            ["operation": "edit"], ["operation": "variation"],
            ["operation": "generate", "referenceImagePath": "a.png"],
            ["referenceImagePath": "a.png", "referenceImagePaths": paths],
            ["referenceImagePaths": []], ["referenceImagePaths": Array(repeating: "a.png", count: 17)],
            ["referenceImagePath": NSNull()], ["referenceImagePaths": NSNull()],
            ["referenceImage": "a.png"], ["referenceImageAttachmentID": UUID().uuidString],
            ["referenceImagePaths": ["a.png", ""]], ["referenceImagePath": "  "],
            ["referenceImagePath": "https://example.invalid/a.png"], ["referenceImagePath": "data:image/png;base64,AA"],
            ["referenceImagePath": "/a.png"], ["referenceImagePath": "../a.png"],
            ["referenceImagePath": "a/../b.png"], ["referenceImagePath": "a\\b.png"]
        ]
        for input in invalid { try check((try? decode(input)) == nil) }
    }

    private static func png(width: Int) throws -> Data {
        guard let canvas = CGContext(data: nil, width: width, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = canvas.makeImage() else { throw Failure(line: #line) }
        return try ImageFileEncoder.encode(image, as: .png)
    }

    static func execute(in root: URL) async throws {
        let folder = "Attachments/\(UUID().uuidString)"
        let a = "\(folder)/参考图.png", b = "b.png"
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        try png(width: 4).write(to: root.appendingPathComponent(a))
        try png(width: 6).write(to: root.appendingPathComponent(b))
        try Data("invalid".utf8).write(to: root.appendingPathComponent("bad.png"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.png").path, withDestinationPath: b)
        let output = try png(width: 8)
        let providerFile = root.appendingPathComponent("result.png")
        try output.write(to: providerFile)
        let pro = editor()
        let route = pro.id
        let attachment = AttachmentRef(kind: .image, displayName: "result.png", uti: "public.png",
            byteCount: output.count, sha256: FloeDigest.sha256Hex(output), storage: .applicationSupport,
            relativePath: "result.png")
        final class Calls {
            var native = 0
            var operations: [RemoteImageOperation] = []
            var requests: [[Int]] = []
        }
        let calls = Calls()
        let tool = Tool(generate: { args, data, _ in
            calls.requests.append(data.map { bytes in
                guard let image = CGImageSourceCreateWithData(bytes as CFData, nil) else { return -1 }
                return CGImageSourceCreateImageAtIndex(image, 0, nil)?.width ?? -1
            })
            try check(args.modelID == route && args.model == nil && args.prompt == "edit" && args.operation == .edit)
            return ([attachment], ImageGenerationBatchReport(metadata: ["requestedCount": "1", "completedCount": "1"]))
        }, resolveURL: { _ in providerFile }, resolvePublicModel: { name, operation in
            calls.operations.append(operation)
            return try Tool.publicRouteID(name, operation: operation, models: [pro])
        }, nativeGeneration: { _, _ in
            calls.native += 1
            return ToolExecutionOutput(summary: "native", fullOutputSHA256: FloeDigest.sha256Hex(Data("native".utf8)), exitStatus: 0)
        })
        let context = ToolContext(runID: UUID(), workspaceRootURL: root, cancellation: CancellationToken())
        var restricted = context
        restricted.allowedWorkspacePaths = [folder, "GeneratedImages", "link.png"]
        let single = try await Tool.prepareReferences(decode(["operation": "edit", "referenceImagePath": a]),
            context: restricted)
        try check(single.count == 1 && !single[0].isEmpty)
        var noOutput = context
        noOutput.allowedWorkspacePaths = [folder]
        var temporary = context
        temporary.temporaryReadOnly = true
        var cancelled = context
        cancelled.cancellation = CancellationToken()
        cancelled.cancellation.cancel()
        let denied: [([String: Any], ToolContext)] = [
            (["referenceImagePath": b], restricted), (["referenceImagePath": "link.png"], restricted),
            (["referenceImagePaths": [a, "bad.png"]], context), (["referenceImagePath": "missing.png"], context),
            (["referenceImagePath": a], noOutput), (["referenceImagePath": a], temporary),
            (["referenceImagePath": a], cancelled),
            (["referenceImagePath": a, "model": "unsupported"], context),
            (["referenceImagePath": a, "model": "img-x"], context),
            (["referenceImagePath": a, "model": pro.remoteModelID, "modelID": route.uuidString], context)
        ]
        for (input, ctx) in denied {
            let args = try decode(input)
            let result = try? await tool.execute(args, context: ctx)
            try check(result == nil)
        }
        try check(calls.native == 0 && calls.requests.isEmpty && calls.operations == [.edit, .edit])
        let result = try await tool.execute(decode(["referenceImagePaths": [b, a], "model": pro.displayName]), context: context)
        try check(calls.native == 0 && calls.operations == [.edit, .edit, .edit] && calls.requests == [[6, 4]])
        try check(result.exitStatus == 0 && result.artifacts.map(\.id) == [attachment.id])
        let copy = root.appendingPathComponent("GeneratedImages/\(attachment.id.uuidString).png")
        try check(try Data(contentsOf: copy) == output)
        let textOnly = try await tool.execute(decode([:]), context: context)
        try check(textOnly.summary == "native" && calls.native == 1 && calls.requests.count == 1)
    }
}
#endif
