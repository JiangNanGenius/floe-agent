// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeSkills
import FloeElectronicsCore
import FloeElectronicsUI
import FloeCAD
import FloeCore
import FloeModels
import FloeTools
import FloeAgentRuntime
@testable import FloeApp

@Suite("Electronics remote library tool contract")
struct ElectronicsRemoteToolContractTests {
    @Test func pinnedMirrorIsScopedAndRejectsTampering() async throws {
        typealias Transport = ElectronicsLibraryMirrorTransport
        let url = URL(string: Transport.latestReceiptURLString)!
        let asset = try ElectronicsRemoteTarget.releaseAsset(tag: Transport.snapshotTag, name: "catalog.json").canonicalURL
        let routes = Transport.downloadRoutes(for: asset)
        #expect(routes.first?.host == "www.floe-agent.com")
        #expect(routes.dropFirst().first == asset)
        #expect(Transport.downloadRoutes(for: url) == [url])
        let other = try ElectronicsRemoteTarget.releaseAsset(tag: "data-v1-0123456789abcdef0123", name: "catalog.json")
        #expect(Transport.downloadRoutes(for: other.canonicalURL).first == other.canonicalURL)
        await #expect(throws: Transport.Failure.self) {
            _ = try await Transport.receipt(url) { route in
                if route == url { throw URLError(.timedOut) }
                #expect(route.host == "www.floe-agent.com")
                return Data("invalid".utf8)
            }
        }
        await #expect(throws: URLError.self) {
            _ = try await Transport.receipt(url) { route in
                #expect(route == url)
                throw URLError(.serverCertificateUntrusted)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FLOE_TEST_PCB_MIRROR"] == "1"))
    func liveMirrorWithoutGitHub() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var network = ElectronicsRemoteTool.network(policy: .bundled, cacheRoot: root,
                                                     archiveReader: ElectronicsRemoteTool.readArchiveEntry)
        network.canonicalBytes = { url, maximum in
            try await ElectronicsLibraryMirrorTransport.receipt(url) { route in
                if route == url { throw URLError(.cannotFindHost) }
                return try await ElectronicsRemoteHTTPDownloader().data(route, maximumBytes: maximum, redirectHosts: [])
            }
        }
        let service = ElectronicsRemoteService(storeRoot: root, network: network)
        let receipt = try await service.refresh()
        #expect(receipt.tag == ElectronicsLibraryMirrorTransport.snapshotTag)
        #expect(receipt.modelCount > 0)
        let page = try await service.searchParts(libraryID: "espressif", query: .init(text: "ESP32", limit: 5))
        #expect(!page.parts.isEmpty)
        let combined = try await service.searchParts(libraryID: "all", query: .init(
            text: "ESP32-C3-WROOM-02U", kind: "footprint", status: "converted"))
        let row = try #require(combined.parts.first { $0.sourceID == "espressif" && $0.name == "ESP32-C3-WROOM-02U" })
        let store = try EDALibraryStore(root: root.appendingPathComponent("TestLibrary"))
        let library = await EDLibraryController(store: store)
        _ = try await library.prepare()
        let result = try await ElectronicsRemoteInstallSupport.install(service: service, library: library,
            libraryID: "espressif", partID: row.id, progress: .init { _, _ in })
        let snapshot = try await library.snapshot(result.reference)
        let reference = try #require(snapshot.part.footprint?.modelReferences?.first)
        #expect(reference.modelID == "model:espressif:3dmodels/espressif.3dshapes/ESP32-C3-WROOM-02U.STEP")
        var board = EDAProject(title: "QA model selection")
        let boardID = try #require(board.boards.first?.id)
        #expect(ElectronicsReferencedModels.referenced(in: board).isEmpty)
        for x in [10.0, 60.0] {
            _ = try EDALibraryProject.place(snapshot, into: &board, boardID: boardID, position: .init(x, 10))
        }
        #expect(ElectronicsReferencedModels.referenced(in: board) == [reference])
        let resolver = ElectronicsReferencedModels(root: { root })
        try await resolver.prepare(reference)
        let cached = await ElectronicsRemoteStore(root: root).cachedModel(reference: reference)
        #expect(cached != nil)
        let loader = AppElectronicsBoard3DModelLoader(referencedModels: resolver, cacheRootProvider: { root })
        let mesh = try await loader.loadModel(reference, cancellation: EDBoard3DModelCancellation())
        #expect(mesh.triangleCount > 0 && !mesh.parts.isEmpty)
        #expect(mesh.parts.count <= CADImportedModelMeshLoader.maximumMeshes)
        #expect(mesh.parts.reduce(0) { $0 + $1.indices.count / 3 } == mesh.triangleCount)
        for part in mesh.parts {
            #expect(part.positions.count == part.normals.count)
            #expect(part.indices.allSatisfy { Int($0) < part.positions.count })
        }
        let colors = Set(mesh.parts.compactMap(\.sourceRGBA))
        #expect(colors.contains(0xd3af38ff)) // Gold contacts on this pinned ESP32 model.
        #expect(colors.contains(0x707070ff)) // Face-level grey.
        print("PCB verified mesh", mesh.parts.count, mesh.triangleCount, mesh.bufferBytes,
              "source colors", colors.sorted().map { String($0, radix: 16) })
    }

    private func tool() -> ElectronicsRemoteTool {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("electronics-tool-test")
        return ElectronicsRemoteTool(policyStore: GitHubTransportMirrorPolicyStore(persistenceURL: nil),
            cacheRootProvider: { root },
            manifestDownload: { throw GitHubTransportManifestFailure.unavailable })
    }

    @Test("The dedicated tool accepts only documented actions and exact IDs")
    func rejectsArbitraryAuthority() throws {
        let tool = tool()
        try tool.validate(.init(action: "downloadModel", inputJSON: #"{"modelID":"model:lib-a:Resistor.step"}"#))
        try tool.validate(.init(action: "search", inputJSON: #"{"kind":"parts","libraryID":"lib-a","text":"Demo"}"#))
        for input in [
            #"{"kind":"parts","text":"Demo"}"#,
            #"{"kind":"models","url":"https://evil.invalid/x.step"}"#,
            #"{"kind":"libraries","libraryID":"lib-a"}"#,
            #"{"modelID":"https://evil.invalid/x.step"}"#,
            #"{"modelID":"model:lib-a:Resistor.step","url":"https://evil.invalid/x.step"}"#,
            #"{"libraryID":"lib-a","full2D":true}"#
        ] {
            let action = input.contains("modelID") ? "downloadModel" : input.contains("full2D") ? "download" : "search"
            #expect(throws: (any Error).self) {
                try tool.validate(.init(action: action, inputJSON: input))
            }
        }
        #expect(throws: (any Error).self) {
            try tool.validate(.init(action: "runShell", inputJSON: "{}"))
        }
        #expect(ElectronicsRemoteTool.name == "electronics.library")
        #expect(ElectronicsRemoteTool.riskLabels.contains(.networkAccess))
        #expect(ElectronicsRemoteTool.riskLabels.contains(.writesFiles))
    }

    @MainActor @Test("Actual runtime dispatch preserves bounded electronics JSON without raising ordinary tool limits")
    func runtimeDispatchKeepsCompleteBoundedCatalogueJSON() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "models": [["id": "model:lib-a:Resistor.step", "description": String(repeating: "model-data", count: 1_000)]],
            "nextOffset": 50
        ], options: [.sortedKeys])
        let json = String(decoding: body, as: UTF8.self)
        #expect(body.count > 4_096 && body.count < 98_304)
        let arguments = try JSONSerialization.data(withJSONObject: [
            "action": "search", "inputJSON": #"{"kind":"models","limit":50}"#
        ])
        // Use the real tool descriptor and validator; only its transport/result
        // producer is injected. Owner's existing tests cover that producer.
        var runner = AnyAgentTool(tool())
        try runner.validateArguments(arguments)
        #expect(runner.descriptor.name == ElectronicsRemoteTool.name)
        runner.run = { _, _ in
            ToolExecutionOutput(summary: json, fullOutputSHA256: FloeDigest.sha256Hex(body),
                exitStatus: 0, maximumSummaryCharacters: 98_304)
        }
        let registry = ToolRunnerRegistry()
        registry.register(runner)
        let executor = CatalogToolExecutor(runners: registry)
        #expect(executor.allDescriptors.map(\.name) == [ElectronicsRemoteTool.name])
        let call = try ToolCall(id: "catalogue-json", toolName: ElectronicsRemoteTool.name,
            argumentsJSON: arguments, scope: .local)
        let context = ToolContext(runID: UUID(), toolCallID: call.id,
            cancellation: CancellationToken(), conversationID: UUID())
        let result = try await executor.execute(call, context: context)
        #expect(result.status == .ok)
        #expect(result.maximumSummaryCharacters == 98_304)
        #expect(result.outputSummary == json)
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(result.outputSummary.utf8)) as? [String: Any])
        #expect(decoded["nextOffset"] as? Int == 50)
        #expect(result.outputDigest == FloeDigest.sha256Hex(body))

        // The exact-name exception must not change the ordinary 4K ceiling.
        runner.descriptor.name = "fixture.ordinary"
        registry.register(runner)
        let ordinaryCall = try ToolCall(id: "ordinary-json", toolName: runner.descriptor.name,
            argumentsJSON: arguments, scope: .local)
        let ordinaryContext = ToolContext(runID: context.runID, toolCallID: ordinaryCall.id,
            cancellation: CancellationToken(), conversationID: context.conversationID)
        let ordinary = try await executor.execute(ordinaryCall, context: ordinaryContext)
        #expect(ordinary.maximumSummaryCharacters == 4_096)
        #expect(ordinary.outputSummary == String(json.prefix(4_096)))
    }
}
#endif
