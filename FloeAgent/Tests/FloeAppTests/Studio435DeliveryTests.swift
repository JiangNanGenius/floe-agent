// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloePersistence
import FloeTools
import FloePrintCore
import PDFKit
@testable import FloeApp

@MainActor @Suite("Engineering handoff", .serialized)
struct Studio435DeliveryTests {
    @Test func repairScopeCannotCrossDesignBoundaries() throws {
        let id = UUID()
        var review = StudioDeliveryReview(request: .init(projectID: id, area: .print), revision: "version",
            findings: [.init("stale", .blocker, "print", nil, "", "", repair: "slice")])
        #expect(review.automatic == "slice")
        review.findings.append(.init("sync", .blocker, "print", id, "", ""))
        #expect(review.automatic == nil)
        let geometry = StudioDeliveryReview(request: .init(projectID: id, area: .cad), revision: "version",
            findings: [.init("gap", .blocker, "cad", nil, "", "", repair: "slice")])
        #expect(geometry.automatic == nil)
    }

    @Test(.timeLimit(.minutes(3))) func registeredTwoPlateRepairAndRetrieval() async throws {
        typealias Object = [String: Any]
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        // Preview fixtures register tools against their own in-memory stores.
        // Bind the registry back to the host that owns this saved task.
        registerStudioAgentTools(environment: app)
        let library = try await PersonalContentService.shared.library()
        let record = try await PersonalContentService.shared.create(kind: .printing, title: "Two inserts " + UUID().uuidString)
        let project = record.id
        let owner = try await app.studioCoordinator.assistant(for: record)
        let runID = UUID()
        try await app.runStore.saveRun(.init(id: runID, conversationID: owner, state: "executing", goal: "Export inserts", startedAt: Date()))
        let directory = try await library.resolve(project).url
        let session = try await PrintProjectSession.open(id: project, directory: directory.appendingPathComponent("Printing"))
        func cleanup() async {
            try? session.releaseSavedSession()
            try? await app.conversationStore.deleteConversation(id: owner)
            try? RunOutputCleanupQueue.removeOwnedSnapshots(for: .init(conversationID: owner, runIDs: [runID]))
            _ = try? await library.softDelete(library.resolve(project).record)
            if let root = try? StudioDeliveryBatch.root(project) { try? FileManager.default.removeItem(at: root) }
        }
        func invoke(_ name: String, _ params: Object = [:], granted: Bool = true) async throws -> Object {
            var context = ToolContext(runID: runID, toolCallID: UUID().uuidString, allowedToolNames: StudioCoordinator.names,
                                      cancellation: CancellationToken(), conversationID: owner)
            context.frozenEffectiveCatalogNames = StudioCoordinator.names
            context.executionToolName = name
            if granted { context.approvalGrantID = UUID() }
            var args: Object = ["projectID": project.uuidString]
            if name != "studio.deliveryStatus" { args["area"] = "print" }
            args.merge(params, uniquingKeysWith: { _, value in value })
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
            let data = try JSONSerialization.data(withJSONObject: args)
            try runner.validateArguments(data)
            let output = try await runner.execute(argumentsJSON: data, context: context)
            return try #require(JSONSerialization.jsonObject(with: Data(output.summary.utf8)) as? Object)
        }
        do {
            let empty = try await invoke("studio.review")
            let stale = try #require(empty["revision"] as? String)
            #expect(empty["blocked"] as? Bool == true)
            let stopped = try await invoke("studio.deliver", ["expectedRevision": stale])
            #expect(stopped["batchID"] == nil)
            try await session.apply([.init(action: .addCube, name: "Base", sizeMM: 7),
                                     .init(action: .addPlate, name: "Shim"),
                                     .init(action: .addCube, name: "Shim", sizeMM: 6)],
                                    expectedRevision: session.document.revision)
            do {
                _ = try await invoke("studio.repair", ["expectedRevision": stale])
                Issue.record("A stale review authorized a repair")
            } catch { #expect(error is PersonalContentError) }
            let initial = try await invoke("studio.review", granted: false)
            let version = try #require(initial["revision"] as? String)
            do {
                _ = try await invoke("studio.repair", ["expectedRevision": version], granted: false)
                Issue.record("A repair bypassed host approval")
            } catch { #expect(error.localizedDescription.contains("approval grant")) }
            let updated = try await invoke("studio.repair", ["expectedRevision": version])
            #expect(updated["blocked"] as? Bool == false)
            #expect((updated["repairs"] as? [String])?.count == 1)
            let final = try #require(updated["revision"] as? String)
            let receipt = try await invoke("studio.deliver", ["expectedRevision": final])
            let identity = try #require(receipt["batchID"] as? String)
            let batch = try StudioDeliveryBatch.load(project, id: #require(UUID(uuidString: identity)))
            #expect(receipt["zipAttached"] as? Bool == true)
            #expect(batch.members.filter { $0.name.hasSuffix(".gcode") }.count == 2)
            for item in batch.members {
                let file = try batch.verified(item)
                switch item.kind {
                case .archive: try await StudioDeliveryPackage.verify(file)
                case .report: #expect((PDFDocument(url: file)?.pageCount ?? 0) > 0)
                case .file where item.name == "Plates.json":
                    let summary = try JSONDecoder().decode(StudioPrintDelivery.Summary.self, from: Data(contentsOf: file))
                    #expect(Set(summary.plates.map(\.plateID)).count == 2)
                    #expect(summary.plates.allSatisfy { $0.status == "current" && ($0.filamentMM ?? 0) > 0 })
                case .file:
                    let metrics = try PrintSliceMetrics.measure(data: Data(contentsOf: file), format: .gcode)
                    #expect((metrics.filamentMM ?? 0) > 0)
                }
            }
            let status = try await invoke("studio.deliveryStatus", ["batchID": identity])
            #expect(status["sourceChanged"] as? Bool == false)
            let first = try #require(batch.members.first { $0.kind == .file })
            try Data("modified".utf8).write(to: batch.verified(first))
            #expect(throws: (any Error).self) { try batch.verified(first) }
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}
#endif
