// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeHeavyEditorSupport
import FloeModels
import FloePersistence
import FloeSecurity
import FloeTools
@testable import FloeApp

/// These three editors register domain protocols rather than studio.edit.
/// Exercise the bound runners without dispatching a model or launching Linux.
@MainActor @Suite("IDE specialist assistant round trips", .serialized)
struct Studio19SpecialistTests {
    private typealias Object = [String: Any]

    @MainActor private struct Session {
        let id: UUID
        let conversation: UUID
        let allowed: Set<String>
        let context: ToolContext
        let lease: WorkspaceCenter.TaskRootLease

        static func start(_ record: PersonalContentRecord, conversation: UUID) async throws -> Self {
            let app = FloeAgentApp.liveEnvironment
            let tools: Set<String>
            var paths = [TypedMutationContract.nativeStudioLibraryStoreKey: try PersonalContentLibrary.applicationRoot().path]
            switch record.kind {
            case .geography: tools = ["gis.describe", "gis.invoke", "gis.query"]
            case .latex:
                paths.merge(app.latexComposition.typedServiceStorePaths) { _, value in value }
                tools = ["latex.inspect", "latex.edit"]
            case .biology:
                paths.merge(app.biologyComposition.typedServiceStorePaths) { _, value in value }
                tools = ["biology.read", "biology.update"]
            default: throw PersonalContentError.invalidProject
            }
            let workspace = try await SQLiteWorkspaceStore(database: app.database)
                .ensureWorkspace(conversationID: conversation, title: record.title)
            let root = try await app.workspaceCenter.acquireTaskRoot(workspace, conversationID: conversation)
            do {
                let pin = try await TaskExecutionBindingStore(database: app.database).bindInitial(.init(
                    conversationID: conversation, target: .init(environmentID: "studio-test-" + conversation.uuidString,
                        backend: .linuxVM, operatingSystem: "linux", architecture: "arm64")))
                let run = UUID()
                let context = ToolContext(runID: run, allowedToolNames: tools, workspaceRootURL: root.url,
                    serviceStorePaths: paths, cancellation: CancellationToken(), environmentID: pin.target.environmentID,
                    executionBindingGeneration: pin.generation, conversationID: conversation,
                    environment: ToolEnvironment(id: pin.target.environmentID, writableLayerURL: root.url, layerURLs: [], variables: [:]),
                    clientSessionID: "studio.specialist." + run.uuidString, frozenEffectiveCatalogNames: tools)
                try await app.runStore.saveRun(.init(id: run, conversationID: conversation, state: "executing",
                    goal: "Review the saved work", startedAt: Date(), executionBinding: pin))
                return Self(id: record.id, conversation: conversation, allowed: tools, context: context, lease: root)
            } catch {
                root.release()
                throw error
            }
        }

        func finish() async {
            _ = await RuntimeAuthorityStore.shared.revoke(runID: context.runID)
            try? await FloeAgentApp.liveEnvironment.runStore.updateRunState(id: context.runID, state: "completed", endedAt: Date())
            lease.release()
        }

        func call(_ name: String, _ fields: Object = [:]) async throws -> Object {
            try #require(allowed.contains(name))
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
            var arguments = fields
            arguments["projectID"] = id.uuidString
            let data = try JSONSerialization.data(withJSONObject: arguments, options: .sortedKeys)
            try runner.validateArguments(data)
            let call = try ToolCall(id: UUID().uuidString, toolName: name, argumentsJSON: data, scope: .local)
            var current = context
            current.toolCallID = call.id
            current.toolIdempotencyKey = call.idempotencyKey
            current.executionToolName = name
            if runner.descriptor.isSideEffecting {
                let app = FloeAgentApp.liveEnvironment
                let action = ProposedAction(toolCall: call, riskLabels: Set(runner.descriptor.riskLabels.map(\.rawValue)),
                    userGoal: "Review the saved work", hostAndPathScope: .local)
                let digest = RuntimeAuthorityDigest.payloadDigest(data)
                let validation = current
                let grant = try await app.conversationCenter.recordNativeWorkbenchApproval(
                    action, context: current, descriptor: runner.descriptor, projectID: id, requestID: call.id,
                    payloadDigest: digest, allowedToolNames: allowed) {
                        guard try await app.studioCoordinator.access.get().canAccess(
                            conversationID: conversation, projectID: id, editing: true)
                        else { throw PersonalContentError.changedDocument }
                        if name == "latex.edit" {
                            _ = try await app.latexComposition.authorizeOriginal(id, context: validation, editing: true)
                        }
                    }
                current.approvalGrantID = grant.id
                let target = RuntimeAuthorityDigest.canonicalTarget(for: call, descriptor: runner.descriptor,
                    workspaceRootURL: current.workspaceRootURL, serviceStorePaths: current.serviceStorePaths)
                let binding = current.runtimeAuthorityBinding(toolName: name, operation: "apply", canonicalTarget: target,
                    baseRevision: RuntimeAuthorityDigest.baseRevision(in: data), payloadDigest: digest)
                current.runtimeAuthority = await RuntimeAuthorityStore.shared.issue(.init(
                    runID: binding.runID, taskID: binding.taskID, environmentBinding: binding.environmentBinding,
                    canonicalTarget: binding.canonicalTarget, toolName: binding.toolName, operation: binding.operation,
                    operationID: binding.operationID, idempotencyKey: binding.idempotencyKey,
                    baseRevision: binding.baseRevision, payloadDigest: binding.payloadDigest, approvalGrantID: grant.id))
            }
            // The saved execution pin is synthetic. Invoke the registered native
            // handler directly, as in the LaTeX host integration suite.
            let output = try await runner.run(data, current)
            try #require(output.exitStatus == 0)
            let response = Data((output.capturedOutput ?? output.summary).utf8)
            return try #require(JSONSerialization.jsonObject(with: response) as? Object)
        }
    }

    private enum Expected {
        case map(layer: String)
        case paper(main: String, text: String)
        case note
    }

    private func edit(_ session: Session, kind: PersonalContentKind, marker: String) async throws -> Expected {
        switch kind {
        case .geography:
            let index = try await session.call("gis.describe")
            let before = try #require(index["baseRevision"] as? Int)
            let created = try await session.call("gis.invoke", ["baseRevision": before, "command": "layer.create",
                "arguments": ["name": marker, "crs": "EPSG:4326"]])
            let layer = try #require((created["result"] as? Object)?["layerID"] as? String)
            let revision = try #require(created["baseRevision"] as? Int)
            try #require(revision > before)
            let point: Object = ["layer": layer, "geometry": "Point", "coordinates": [151.21, -33.87],
                                 "properties": ["name": marker, "value": 58] as Object]
            let added = try await session.call("gis.invoke", ["baseRevision": revision, "command": "feature.add", "arguments": point])
            let updated = try #require(added["baseRevision"] as? Int)
            try #require(updated > revision)
            return .map(layer: layer)
        case .latex:
            let page = try await session.call("latex.inspect", ["action": "file"])
            let before = try #require(page["revision"] as? Int)
            let main = try #require(page["path"] as? String)
            var text = try #require(page["text"] as? String)
            try #require(page["nextOffset"] == nil || page["nextOffset"] is NSNull)
            let end = try #require(text.range(of: "\\end{document}", options: .backwards))
            text.insert(contentsOf: "\\input{review.tex}\n", at: end.lowerBound)
            let operations = [["operation": "write", "path": main, "text": text],
                              ["operation": "write", "path": "review.tex", "text": "\\section{Review}\n" + marker]]
            let receipt = try await session.call("latex.edit", ["expectedRevision": before,
                "mutationID": UUID().uuidString, "operations": operations])
            try #require(receipt["revision"] as? Int == before + 1)
            return .paper(main: main, text: text)
        case .biology:
            let page = try await session.call("biology.read")
            let before = try #require(page["revision"] as? Int)
            try #require((page["assets"] as? [Object])?.isEmpty == true)
            _ = try await session.call("biology.update", ["operation": "project.notes", "expectedRevision": before,
                "parameters": ["text": marker]])
            let after = try await session.call("biology.read")
            try #require(after["revision"] as? Int == before + 1)
            return .note
        default: throw PersonalContentError.invalidProject
        }
    }

    private func check(_ session: Session, expected: Expected, marker: String) async throws {
        switch expected {
        case .map(let layer):
            let index = try await session.call("gis.describe")
            let revision = try #require(index["baseRevision"] as? Int)
            let args: Object = ["layer": layer, "field": "value", "operator": "greater", "value": 50]
            let rows = try await session.call("gis.query", ["baseRevision": revision, "command": "query.attributes",
                                                            "arguments": args])
            let results = try #require(rows["result"] as? [Object])
            #expect(results.count == 1)
            #expect(results.first?["value"] as? Int == 58)
            let location = try await PersonalContentService.shared.library().resolve(session.id)
            let saved = try GISProjectOriginal.read(id: session.id, directory: location.url)
            #expect(saved.state["layers"].array.first?["data"]["features"].array.first?["properties"]["name"].string == marker)
        case .paper(let main, let text):
            let page = try await session.call("latex.inspect", ["action": "file"])
            let child = try await session.call("latex.inspect", ["action": "file", "path": "review.tex"])
            #expect(page["path"] as? String == main)
            #expect(page["text"] as? String == text)
            #expect(child["text"] as? String == "\\section{Review}\n" + marker)
            #expect(child["revision"] as? Int == page["revision"] as? Int)
        case .note:
            let page = try await session.call("biology.read")
            #expect((page["id"] as? String).flatMap(UUID.init(uuidString:)) == session.id)
            #expect(page["notes"] as? String == marker)
            #expect((page["referenceIndex"] as? Object)?["notesPreview"] as? String == marker)
            #expect((page["assets"] as? [Object])?.isEmpty == true)
        }
    }

    @Test(arguments: [PersonalContentKind.geography, .latex, .biology])
    func specialistFileReopen(_ kind: PersonalContentKind) async throws {
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        if kind == .biology { _ = try await app.biologyComposition.host() }
        if kind == .latex { _ = try await app.latexComposition.host() }
        let center = WorkspaceCenter(environment: app, publishesSharedState: false)
        let service = PersonalContentService.shared
        let library = try await service.library()
        let host = UUID(), now = Date()
        let marker = "Review-" + String(host.uuidString.prefix(8))
        var projects: [UUID] = []
        var conversations = [host]
        var sessions: [Session] = []
        var workspaceRoot: URL?
        func cleanup() async {
            center.closeCurrentWorkspace()
            for session in sessions { await session.finish() }
            for id in projects {
                if let current = try? await library.resolve(id) {
                    try? await PersonalLibraryFileActions.deleteFromFiles(.work(current.record), usingTrash: false, environment: app)
                }
            }
            for id in conversations { try? await app.conversationStore.deleteConversation(id: id) }
            if let workspaceRoot { try? FileManager.default.removeItem(at: workspaceRoot) }
        }
        do {
            try await app.conversationStore.saveConversation(.init(id: host, title: marker, createdAt: now, updatedAt: now))
            _ = try await SQLiteWorkspaceStore(database: app.database).ensureWorkspace(conversationID: host, title: marker)
            try await app.conversationStore.setArchived(id: host, archived: true)
            try await center.openTaskWorkspace(conversationID: host)
            let scope = try WorkspaceFileActionScope(center: center)
            workspaceRoot = scope.root
            let original = try await service.create(kind: kind, title: marker + "-original")
            projects.append(original.id)
            let path = try await WorkspaceProfessionalProject.create(original, name: kind.rawValue, parent: "Work",
                                                                      scope: scope, center: center)
            let file = scope.root.appendingPathComponent(path)
            let initial = try Data(contentsOf: file)
            let project = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
            try #require(project.record.id == original.id)
            let bound = try await app.studioCoordinator.assistant(for: project.record)
            conversations.append(bound)
            let writer = try await Session.start(project.record, conversation: bound)
            sessions.append(writer)
            let expected = try await edit(writer, kind: kind, marker: marker)
            try await check(writer, expected: expected, marker: marker)
            try await project.save(center: center)
            let saved = try Data(contentsOf: file)
            try #require(saved != initial)
            await writer.finish()
            sessions.removeLast()

            try center.move(from: "Work", to: "Archive")
            let moved = "Archive/" + file.lastPathComponent
            let renamed = "Archive/Reopened." + file.pathExtension
            try center.move(from: moved, to: renamed)
            center.closeCurrentWorkspace()
            try await center.openTaskWorkspace(conversationID: host)
            let next = try WorkspaceFileActionScope(center: center)
            let reopened = try await WorkspaceProfessionalProject.open(renamed, center: center, scope: next)
            try #require(reopened.record.id == original.id)
            let same = try await app.studioCoordinator.assistant(for: reopened.record)
            try #require(same == bound)
            let reader = try await Session.start(reopened.record, conversation: same)
            sessions.append(reader)
            try await check(reader, expected: expected, marker: marker)
            await reader.finish()
            sessions.removeLast()

            let destination = "Independent." + file.pathExtension
            try center.copy(from: renamed, to: destination)
            let copy = try await WorkspaceProfessionalProject.open(destination, center: center, scope: next)
            try #require(copy.record.id != original.id)
            projects.append(copy.record.id)
            try #require(copy.record.kind == kind)
            let independent = try await app.studioCoordinator.assistant(for: copy.record)
            try #require(independent != bound)
            conversations.append(independent)
            let authority = try app.studioCoordinator.access.get()
            #expect(try await !authority.canAccess(conversationID: independent, projectID: original.id, editing: true))
            #expect(try await !authority.canAccess(conversationID: bound, projectID: copy.record.id, editing: true))
            try await service.verify(copy.record)
            let imported = try await Session.start(copy.record, conversation: independent)
            sessions.append(imported)
            try await check(imported, expected: expected, marker: marker)
            #expect(try Data(contentsOf: next.root.appendingPathComponent(destination)) == saved)
            #expect(try Data(contentsOf: next.root.appendingPathComponent(renamed)) == saved)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
#endif
