// SPDX-License-Identifier: MPL-2.0
#if FLOE_MAC_HOST_SMOKE
import Darwin
import Foundation
import FloeCore
import FloeModels
import FloePersistence
import FloeProviders
import FloeSync
import FloeSyncCore
import FloeTools

enum MacTaskImageToolSmoke {
    /// A single request through the production OpenAI-compatible adapter to the explicitly supplied local fixture.
    @MainActor static func verify(endpoint: URL, directory: URL) async throws -> [String: Bool] {
        guard endpoint.scheme == "http", endpoint.host == "127.0.0.1", endpoint.port != nil else {
            throw CocoaError(.fileReadNoPermission)
        }
        let suite = "floe.fixture.task-image." + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        defer { prefs.removePersistentDomain(forName: suite) }
        let root = directory.appendingPathComponent(suite)
        let project = root.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let service = MacImageGeneration(directory: root.appendingPathComponent("Workbench"), namespace: suite,
                                         useKeychain: false, preferences: prefs, admitWork: { {} })
        let task = UUID()
        var checks = ["unconfiguredHidden": service.taskTools(conversationID: task) == nil]
        try service.save(.init(presetID: .openAI, endpoint: endpoint.absoluteString, modelID: "gpt-image-fixture"),
                         apiKey: "floe-image-fixture")
        guard let access = service.taskTools(conversationID: task), let route = access.routes.first else { throw CocoaError(.fileReadUnknown) }
        let catalog = MacTaskImageModelsTool(access: access)
        let tool = MacTaskImageGenerateTool(access: access, rootURL: project)
        let data = try JSONSerialization.data(withJSONObject: ["prompt": "Synthetic task image", "model": "gpt-image-fixture"])
        var context = ToolContext(runID: UUID(), toolCallID: UUID().uuidString, toolIdempotencyKey: "image-call-1",
            approvalGrantID: UUID(), scope: .local, allowedToolNames: [MacTaskImageModelsTool.name, MacTaskImageGenerateTool.name],
            workspaceRootURL: project, cancellation: .init(), conversationID: task)
        context.runtimeAuthority = authority(context: context, payload: data)
        let metadata = try await catalog.run(argumentsJSON: Data("{}".utf8), context: context)
        guard let decoded = try JSONSerialization.jsonObject(with: Data(metadata.summary.utf8)) as? [String: Any],
              let models = decoded["models"] as? [[String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        checks["modelSelectionAndContract"] = models.first?["model"] as? String == "gpt-image-fixture"
            && models.first?["modelID"] as? String == route.model.id.uuidString && models.first?["parameters"] != nil
        var denied = context
        denied.approvalGrantID = nil
        do { _ = try await tool.run(argumentsJSON: data, context: denied); checks["requiresApproval"] = false }
        catch { checks["requiresApproval"] = true }
        denied = context; denied.conversationID = UUID()
        do { _ = try await tool.run(argumentsJSON: data, context: denied); checks["otherConversationDenied"] = false }
        catch { checks["otherConversationDenied"] = true }
        do {
            _ = try await tool.run(argumentsJSON: Data(#"{"prompt":"different"}"#.utf8), context: context)
            checks["payloadBoundToApproval"] = false
        } catch { checks["payloadBoundToApproval"] = true }
        let result = try await tool.run(argumentsJSON: data, context: context)
        guard let artifact = result.artifacts.first, result.exitStatus != 1 else {
            throw FloeError.validationFailed(result.summary)
        }
        let bytes = try Data(contentsOf: project.appendingPathComponent(artifact.relativePath))
        let verifiedFormat = try MacImageGeneration.taskImageFormat(bytes)
        checks["taskFileAndDigest"] = artifact.relativePath.hasPrefix("GeneratedImages/" + task.uuidString + "/")
            && verifiedFormat.mimeType == artifact.mimeType && FloeDigest.sha256Hex(bytes) == artifact.sha256
        checks["workbenchIndependent"] = service.history.isEmpty && !service.isGenerating
        let replay = try await tool.run(argumentsJSON: data, context: context)
        checks["replaySameFile"] = replay.artifacts == result.artifacts
        try Data("Later user edit".utf8).write(to: project.appendingPathComponent(artifact.relativePath))
        let changed = try await tool.run(argumentsJSON: data, context: context)
        let editedFile = try Data(contentsOf: project.appendingPathComponent(artifact.relativePath))
        checks["editedFileNotOverwritten"] = changed.outcomeUnknown && changed.artifacts.isEmpty
            && editedFile == Data("Later user edit".utf8)

        let media = try MacTaskMediaDirectory(root: .init(project), relativeDirectory: "VideoFixture", context: context)
        let sampleURL = root.appendingPathComponent("Input.png")
        try bytes.write(to: sampleURL)
        let source = try FileHandle(forReadingFrom: sampleURL)
        defer { try? source.close() }
        let copy = try media.commit(name: "Source.png", mimeType: "image/png", source: source, maximumBytes: bytes.count, context: context)
        let reopened = try MacTaskMediaDirectory(root: .init(project), relativeDirectory: "VideoFixture", context: context)
        let copyBytes = try reopened.read(name: "Source.png", maximumBytes: bytes.count, context: context)
        checks["streamedExportReopened"] = reopened.identity == media.identity && copy.sha256 == artifact.sha256
            && copyBytes == bytes
        do { _ = try media.commit(name: "Source.png", mimeType: "image/png", data: bytes, context: context); checks["exclusiveCreate"] = false }
        catch { checks["exclusiveCreate"] = true }

        let before = UUID()
        let privateRoot = root.appendingPathComponent("OtherWorkspace")
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: privateRoot.appendingPathComponent("GeneratedImages"), withDestinationURL: root)
        var escaped = context
        escaped.workspaceRootURL = privateRoot
        escaped.toolCallID = before.uuidString
        escaped.runtimeAuthority = authority(context: escaped, payload: data)
        do {
            _ = try await MacTaskImageGenerateTool(access: access, rootURL: privateRoot).run(argumentsJSON: data, context: escaped)
            checks["symlinkOutputRefused"] = false
        } catch { checks["symlinkOutputRefused"] = true }

        var alternative = route
        alternative.model.id = UUID()
        alternative.model.remoteModelID = "gpt-image-alternative"
        alternative.model.displayName = "Alternative Fixture"
        let preferredOnly = MacTaskImageTools(conversationID: task, autonomous: false, preferredID: route.model.id,
                                             routes: [route, alternative], available: { _ in true }, request: access.request)
        let explicit = try JSONDecoder().decode(MacTaskImageGenerateTool.Arguments.self,
            from: Data(#"{"prompt":"fixture","model":"alternative fixture"}"#.utf8))
        do { _ = try await preferredOnly.attempts(for: explicit); checks["preferredOnlyEnforced"] = false }
        catch { checks["preferredOnlyEnforced"] = true }
        let attempts = MacTaskImageRequestLog()
        let sameAccount = MacTaskImageTools(conversationID: task, autonomous: true, preferredID: route.model.id,
                                          routes: [route, alternative], available: { _ in true }, request: { chosen, _ in
            await attempts.add(chosen.model.remoteModelID)
            if chosen.model.id == route.model.id { throw RemoteImageError.providerRejected(statusCode: 401, message: "fixture") }
            return RemoteImageResult(images: [bytes])
        })
        let choice = try await sameAccount.attempts(for: explicit)
        checks["publicModelExact"] = choice.count == 1 && choice.first?.route.model.id == alternative.model.id
        let automatic = Data(#"{"prompt":"fixture"}"#.utf8)
        var fallback = context
        fallback.toolCallID = "billing-test"; fallback.toolIdempotencyKey = "billing-test"
        fallback.runtimeAuthority = authority(context: fallback, payload: automatic)
        let fallbackResult = try await MacTaskImageGenerateTool(access: sameAccount, rootURL: project).run(argumentsJSON: automatic, context: fallback)
        let used = await attempts.names
        checks["sameAccountAuthRefusalFallback"] = fallbackResult.artifacts.count == 1
            && used == [route.model.remoteModelID, alternative.model.remoteModelID]
        let delayed = MacTaskImageTools(conversationID: task, autonomous: false, preferredID: route.model.id, routes: [route], available: { _ in true }, request: { _, _ in
            try await Task.sleep(for: .seconds(10))
            throw CancellationError()
        })
        var cancellable = context
        cancellable.toolCallID = "image-timeout"; cancellable.toolIdempotencyKey = "image-timeout"
        cancellable.cancellation = CancellationToken()
        cancellable.runtimeAuthority = authority(context: cancellable, payload: data)
        let slowContext = cancellable
        let clock = ContinuousClock.now
        let inFlight = Task {
            try await MacTaskImageGenerateTool(access: delayed, rootURL: project).run(argumentsJSON: data, context: slowContext)
        }
        try await Task.sleep(for: .milliseconds(200))
        slowContext.cancellation.cancel()
        do { _ = try await inFlight.value; checks["cancelledInFlight"] = false }
        catch { checks["cancelledInFlight"] = clock.duration(to: .now) < .seconds(3) }

        try await verifySeparateEditingAndPreferences(root: root, suite: suite, prefs: prefs, png: bytes, checks: &checks)
        return checks
    }

    /// Verifies shared/separate image routing against a real loopback HTTP
    /// server, including that reference-image editing actually submits an
    /// `.edit` request to the configured editing model (never just selecting
    /// it or silently falling back to the generation model when unset).
    @MainActor
    private static func verifySeparateEditingAndPreferences(
        root: URL, suite: String, prefs: UserDefaults, png: Data, checks: inout [String: Bool]
    ) async throws {
        guard let server = MacTaskImageEditFixtureServer(png: png) else {
            checks["editFixtureStarted"] = false
            return
        }
        defer { server.stop() }
        let endpoint = URL(string: "http://127.0.0.1:\(server.port)/v1")!
        let workspace = HostAgentWorkspace(supportDirectory: root.appendingPathComponent("RoutingHost"),
                                           namespace: suite + ".routing", useKeychain: false,
                                           preferences: prefs, admitWork: { {} })
        guard workspace.addProvider(name: "Legacy Shared", endpoint: endpoint.absoluteString,
                                    protocolKind: .openAIChatCompletions, modelID: "gpt-image-shared",
                                    key: "floe-image-fixture", presetID: ProviderTemplateID.openAI.rawValue,
                                    allowsPlainHTTP: true, role: .image),
              let accountID = workspace.accounts.first?.id,
              let sharedModelID = workspace.accounts.first?.models.first?.id else {
            checks["routingFixtureAccounts"] = false
            return
        }
        let genModel = ModelProfile(providerID: accountID, remoteModelID: "gpt-image-gen", displayName: "Generation Only",
                                    limits: .init(contextTokens: 32_768, maxOutputTokens: 0),
                                    capabilities: [.imageGeneration], isHiddenFromPrimaryPicker: true)
        let editModel = ModelProfile(providerID: accountID, remoteModelID: "gpt-image-edit", displayName: "Editing Only",
                                     limits: .init(contextTokens: 32_768, maxOutputTokens: 0),
                                     capabilities: [.imageEditing], isHiddenFromPrimaryPicker: true)
        guard workspace.addProviderModel(providerID: accountID, model: genModel),
              workspace.addProviderModel(providerID: accountID, model: editModel) else {
            checks["routingFixtureModels"] = false
            return
        }
        let legacy = MacMediaProviderSelection(accountID: accountID, modelID: sharedModelID)
        try MacMediaProviderSelection.save(legacy, in: prefs, role: .image)
        let service = MacImageGeneration(directory: root.appendingPathComponent("RoutingImages"), namespace: suite + ".routing",
                                         useKeychain: false, workspace: workspace, preferences: prefs, admitWork: { {} })
        checks["legacyImagePreferenceMigrated"] = workspace.imageRoutingInitialized
            && workspace.auxiliaryPreferences.sharedImageModelID == sharedModelID
            && service.providerSelection == legacy
        checks["sharedCandidatesRequireBothOperations"] = workspace.auxiliaryCandidates(.sharedImage).map(\.model.id) == [sharedModelID]
            && Set(workspace.auxiliaryCandidates(.imageGeneration).map(\.model.id)) == [sharedModelID, genModel.id]
            && Set(workspace.auxiliaryCandidates(.imageEditing).map(\.model.id)) == [sharedModelID, editModel.id]

        workspace.setAuxiliaryImageMode(.separate)
        checks["sharedToSeparateTransition"] = workspace.auxiliaryPreferences.auxiliaryImageMode == .separate
            && workspace.auxiliaryPreferences.sharedImageModelID == nil
            && workspace.auxiliaryPreferences.imageGenerationModelID == sharedModelID
            && workspace.auxiliaryPreferences.imageEditingModelID == sharedModelID
        workspace.setAuxiliaryModel(genModel.id, for: .imageGeneration)
        workspace.setAuxiliaryModel(editModel.id, for: .imageEditing)
        checks["separateResolvesPerOperation"] = service.configuration(for: nil, operation: .generate)?.modelID == "gpt-image-gen"
            && service.configuration(for: nil, operation: .edit)?.modelID == "gpt-image-edit"
            && service.providerSelection?.modelID == genModel.id

        service.generate(prompt: "Generate with separate model")
        try await waitForGeneration(service)
        service.generate(prompt: "Edit with separate model", options: .init(referenceImages: [png]))
        try await waitForGeneration(service)
        let requests = server.requests
        let generationHit = requests.contains {
            $0.path == "/v1/images/generations" && $0.body.contains("\"model\":\"gpt-image-gen\"")
        }
        let editHit = requests.contains {
            $0.path == "/v1/images/edits"
                && $0.body.contains("name=\"model\"\r\n\r\ngpt-image-edit\r\n")
                && $0.body.contains("name=\"image\"; filename=\"source-1\"")
                && $0.bodyData.range(of: png) != nil
        }
        checks["workbenchGenerateAndEditCallRespectiveModels"] = generationHit && editHit
            && service.notice == nil && service.history.first?.prompt == "Edit with separate model"

        // Explicitly unset editing route: no silent substitution or network call.
        workspace.setAuxiliaryModel(nil, for: .imageEditing)
        let beforeUnsetEdit = server.requests.count
        service.generate(prompt: "Must not fall back to generation model", options: .init(referenceImages: [png]))
        checks["unsetEditingNeverSubstitutesGenerationModel"] = server.requests.count == beforeUnsetEdit
            && service.configuration(for: nil, operation: .edit) == nil && service.notice != nil

        // Task-facing catalog and request path honor the same per-operation boundary.
        workspace.setAuxiliaryModel(editModel.id, for: .imageEditing)
        workspace.setAutonomousImageRouting(false)
        let taskID = UUID()
        if let access = service.taskTools(conversationID: taskID, autonomous: false) {
            let catalog = MacTaskImageModelsTool(access: access)
            let context = ToolContext(runID: UUID(), toolCallID: "routing-catalog", toolIdempotencyKey: "routing-catalog",
                                      scope: .local, cancellation: .init(), conversationID: taskID)
            let editOutput = try await catalog.run(argumentsJSON: Data(#"{"operation":"edit"}"#.utf8), context: context)
            let genOutput = try await catalog.run(argumentsJSON: Data("{}".utf8), context: context)
            let editModels = try catalogModels(editOutput.summary)
            let genModels = try catalogModels(genOutput.summary)
            checks["taskCatalogSeparatesGenerateAndEdit"] = editModels.first?["model"] as? String == "gpt-image-edit"
                && editModels.first?["preferred"] as? Bool == true
                && !editModels.contains { $0["model"] as? String == "gpt-image-gen" }
                && genModels.first?["model"] as? String == "gpt-image-gen"
                && !genModels.contains { $0["model"] as? String == "gpt-image-edit" }
            let editRoute = try access.routes.first { $0.model.id == editModel.id }
            if let editRoute {
                let beforeTaskEdit = server.requests.count
                _ = try await access.request(editRoute, RemoteImageRequest(
                    operation: .edit, prompt: "Task route edit", sourceImages: [png], modelRemoteID: "gpt-image-edit"))
                checks["taskEditRouteActuallyCallsEditingModel"] = server.requests.count == beforeTaskEdit + 1
                    && server.requests.last?.path == "/v1/images/edits"
                    && server.requests.last?.body.contains("name=\"model\"\r\n\r\ngpt-image-edit\r\n") == true
            } else { checks["taskEditRouteActuallyCallsEditingModel"] = false }
            let editOnlyForGeneration = try JSONDecoder().decode(MacTaskImageGenerateTool.Arguments.self,
                from: Data(#"{"prompt":"x","model":"gpt-image-edit"}"#.utf8))
            do {
                _ = try await access.attempts(for: editOnlyForGeneration)
                checks["editOnlyModelRejectedForGeneration"] = false
            } catch { checks["editOnlyModelRejectedForGeneration"] = true }
        } else { checks["taskCatalogSeparatesGenerateAndEdit"] = false }

        // Temporarily missing synced routes survive reconciliation; explicit
        // cloud nil clears them; known-incompatible models are never adopted.
        let missingID = UUID()
        let missingApplied = workspace.applyCloudConfiguration(.init(configuration: .init(
            preferences: .init(visionModelID: missingID, approvalModelID: missingID))))
        workspace.reconcileAuxiliaryModels()
        checks["missingSyncedRoutesPreserved"] = missingApplied
            && workspace.auxiliaryPreferences.visionModelID == missingID && workspace.approvalModelID == missingID
            && workspace.selectedAuxiliary(.vision) == nil
        _ = workspace.applyCloudConfiguration(.init(configuration: .init(
            preferences: .init(visionModelID: nil, approvalModelID: nil))))
        checks["cloudExplicitNilClearsLocalRoutes"] = workspace.auxiliaryPreferences.visionModelID == nil
            && workspace.approvalModelID == nil
        _ = workspace.applyCloudConfiguration(.init(configuration: .init(
            preferences: .init(approvalModelID: genModel.id))))
        checks["knownIncompatibleCloudRouteRejected"] = workspace.approvalModelID != genModel.id

        try await verifyCloudPreferencePublication(root: root, suite: suite, accountID: accountID,
                                                   sharedModelID: sharedModelID, genModel: genModel, editModel: editModel,
                                                   checks: &checks)
    }

    @MainActor
    private static func waitForGeneration(_ service: MacImageGeneration) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while service.isGenerating && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        if service.isGenerating { service.cancel() }
    }

    private static func catalogModels(_ summary: String) throws -> [[String: Any]] {
        let object = try JSONSerialization.jsonObject(with: Data(summary.utf8)) as? [String: Any]
        return object?["models"] as? [[String: Any]] ?? []
    }

    /// Exercises the production `publishPreferences` against a real SQLite
    /// configuration cache and sync metadata store without needing CloudKit.
    private static func verifyCloudPreferencePublication(
        root: URL, suite: String, accountID: UUID, sharedModelID: UUID,
        genModel: ModelProfile, editModel: ModelProfile, checks: inout [String: Bool]
    ) async throws {
        let support = root.appendingPathComponent("CloudPreferenceProbe")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let namespace = suite + ".sync"
        _ = try HostAgentDatabase.prepareStorageDirectory(applicationSupport: support, namespace: namespace)
        let database = try HostAgentDatabase.openConfigurationCache(
            applicationSupport: support, namespace: namespace, accountHash: String(repeating: "a", count: 64))
        try await database.migrate()
        let store = ModelConfigurationStore(database: database)
        let metadata = ConfigSyncMetadataStore(database: database)
        let engine = ConfigSyncEngine(configurationStore: store, metadataStore: metadata, automaticallySync: false)
        let provider = ProviderProfile(id: accountID, kind: .openAI, wireProtocol: .openAIChatCompletions,
                                       baseURL: URL(string: "https://api.openai.com/v1")!, displayName: "Fixture")
        let shared = ModelProfile(id: sharedModelID, providerID: accountID, remoteModelID: "gpt-image-shared",
                                  displayName: "Shared", limits: .init(contextTokens: 32_768, maxOutputTokens: 0),
                                  capabilities: [.imageGeneration, .imageEditing])
        let text = ModelProfile(providerID: accountID, remoteModelID: "gpt-text", displayName: "Text",
                                limits: .init(contextTokens: 32_768, maxOutputTokens: 1024), capabilities: [.text, .vision])
        try await store.saveProvider(provider)
        for model in [shared, genModel, editModel, text] { try await store.saveModel(model) }
        try await store.savePreferences(.init(visionModelID: text.id, autonomousImageRouting: true,
                                              auxiliaryImageMode: .shared, sharedImageModelID: shared.id))
        let sync = await MacICloudModelSync(applicationSupport: support, namespace: namespace)

        // A fresh Mac's untouched defaults must never wipe existing iCloud routes.
        try await sync.publishPreferences(.init(), modifiedFields: [], configuration: store, engine: engine)
        let untouched = try await store.preferences()
        checks["untouchedMacDefaultsPreserveCloudPreferences"] = untouched.visionModelID == text.id
            && untouched.sharedImageModelID == shared.id && untouched.autonomousImageRouting == true

        // Explicit clear + mode switch publishes nil tombstones with fresh field timestamps.
        let cleared = ModelSelectionPreferences(
            visionModelID: nil, autonomousImageRouting: false, auxiliaryImageMode: .separate,
            sharedImageModelID: nil, imageGenerationModelID: genModel.id, imageEditingModelID: editModel.id)
        let modified: Set<String> = ["visionModelID", "autonomousImageRouting", "auxiliaryImageMode",
                                     "sharedImageModelID", "imageGenerationModelID", "imageEditingModelID"]
        try await sync.publishPreferences(cleared, modifiedFields: modified, configuration: store, engine: engine)
        let saved = try await store.preferences()
        let meta = try await metadata.metadata(recordType: ConfigSyncRecordType.preference.rawValue, recordID: "default")
        let timestamps = meta?.fieldTimestamps ?? [:]
        let decisions = await engine.mergeRemoteChange(
            recordType: .preference,
            local: .init(fields: ["visionModelID": Date(timeIntervalSince1970: 1),
                                  "sharedImageModelID": Date(timeIntervalSince1970: 1)]),
            remote: .init(fields: timestamps))
        checks["explicitNilClearPersistsAndStampsFields"] = saved.visionModelID == nil
            && saved.sharedImageModelID == nil && saved.auxiliaryImageMode == .separate
            && saved.imageGenerationModelID == genModel.id && saved.imageEditingModelID == editModel.id
            && saved.autonomousImageRouting == false
            && timestamps["visionModelID"] != nil && timestamps["sharedImageModelID"] != nil
            && timestamps["auxiliaryImageMode"] != nil && timestamps["autonomousImageRouting"] != nil
            && decisions["visionModelID"] == .adoptRemote && decisions["sharedImageModelID"] == .adoptRemote

        // An image-only model cannot be published as the approval reviewer.
        try await sync.publishPreferences(.init(approvalModelID: genModel.id), modifiedFields: ["approvalModelID"],
                                          configuration: store, engine: engine)
        checks["incompatiblePreferenceNotPublished"] = try await store.preferences().approvalModelID == nil
        try await database.close()
    }

    private static func authority(context: ToolContext, payload: Data) -> RuntimeTaskAuthority {
        .init(id: UUID(), runID: context.runID, taskID: context.conversationID,
              environmentBinding: RuntimeAuthorityDigest.environmentBinding(workspaceRootURL: context.workspaceRootURL,
                                                                            conversationID: context.conversationID),
              canonicalTarget: MacTaskImageGenerateTool.name, toolName: MacTaskImageGenerateTool.name, operation: "execute",
              operationID: context.toolCallID!, idempotencyKey: context.toolIdempotencyKey, baseRevision: nil,
              payloadDigest: RuntimeAuthorityDigest.payloadDigest(payload), approvalGrantID: context.approvalGrantID,
              issuedAt: .now, expiresAt: Date(timeIntervalSinceNow: 120))
    }
}
private actor MacTaskImageRequestLog {
    private(set) var names: [String] = []
    func add(_ value: String) { names.append(value) }
}

/// Minimal loopback HTTP/1.1 server used only by the smoke suite to observe
/// the exact path, model field and reference-image bytes sent by the real
/// `OpenAIImageAdapter` for both generation and multipart editing.
private final class MacTaskImageEditFixtureServer: @unchecked Sendable {
    struct Request: Sendable {
        let path: String
        let body: String
        let bodyData: Data
    }

    private let descriptor: Int32
    let port: UInt16
    private let png: Data
    private let queue = DispatchQueue(label: "floe.smoke.image-edit-fixture")
    private let lock = NSLock()
    private var stored: [Request] = []
    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return stored }

    init?(png: Data) {
        self.png = png
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else { Darwin.close(fd); return nil }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { Darwin.close(fd); return nil }
        self.descriptor = fd
        self.port = UInt16(bigEndian: actual.sin_port)
        queue.async { [weak self] in self?.serve() }
    }

    func stop() { Darwin.close(descriptor) }

    private func serve() {
        while true {
            let client = Darwin.accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSignal: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            if let request = readRequest(client) {
                lock.lock(); stored.append(request); lock.unlock()
                let payload = (try? JSONSerialization.data(withJSONObject: [
                    "data": [["b64_json": png.base64EncodedString()]]
                ])) ?? Data()
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                _ = head.withCString { Darwin.write(client, $0, strlen($0)) }
                payload.withUnsafeBytes { bytes in
                    if let base = bytes.baseAddress { _ = Darwin.write(client, base, payload.count) }
                }
            } else {
                let head = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = head.withCString { Darwin.write(client, $0, strlen($0)) }
            }
            Darwin.close(client)
        }
    }

    private func readRequest(_ client: Int32) -> Request? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var headerEnd: Range<Data.Index>?
        var contentLength = 0
        while data.count <= 4 * 1_048_576 {
            let count = Darwin.read(client, &buffer, buffer.count)
            guard count > 0 else { return nil }
            data.append(buffer, count: count)
            if headerEnd == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = range
                let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    contentLength = line.split(separator: ":").dropFirst().first
                        .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
                }
            }
            if let end = headerEnd, data.count >= end.upperBound + contentLength {
                let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
                let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let bodyData = Data(data[end.upperBound...])
                return Request(path: path, body: String(decoding: bodyData, as: UTF8.self), bodyData: bodyData)
            }
        }
        return nil
    }
}
#endif
