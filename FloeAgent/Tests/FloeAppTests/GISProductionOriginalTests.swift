// SPDX-License-Identifier: MPL-2.0
// Deferred to Main's authorized App/native window. These call real stores and
// preview/import APIs; generating this source is not a test-pass claim.
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeModels
import FloeTools
import FloeGISKit
import FloeHeavyEditorSupport
import FloeHeavyEditorsHostAdapter
@testable import FloeApp

@Suite("GIS production original contracts", .serialized)
@MainActor struct GISProductionOriginalTests {
    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("GISOriginalContract-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }
    private func tree(_ root: URL) throws -> [String: String] {
        let values = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var result: [String: String] = [:]
        while let file = values?.nextObject() as? URL {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                result[String(file.path.dropFirst(root.path.count + 1))] = previewHash(try Data(contentsOf: file))
            }
        }
        return result
    }
    private func fixture(_ root: URL) async throws -> (PersonalContentService, PersonalContentLibrary, PersonalContentRecord, URL) {
        let service = PersonalContentService(root: root)
        let record = try await service.create(kind: .geography, title: "Actual geography")
        let library = try await service.library(), location = try await library.resolve(record.id)
        return (service, library, record, location.url)
    }
    @Test func emptyMapPreviewReadsActualOriginalWithoutCreatingAnEditorOrLock() async throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (content, _, record, directory) = try await fixture(root)
        let lock = directory.appendingPathComponent("GIS/.document.lock")
        try FileManager.default.removeItem(at: lock)
        let before = try tree(directory)
        let previews = PersonalContentPreviewService()
        let request = try await previews.request(for: record, contentService: content, maximumPixelSize: 160)
        let preview = try await previews.preview(request)
        guard case .text(let text) = preview.content else { Issue.record("Empty saved GIS must expose its actual layer summary"); return }
        #expect(text.contains("EPSG:4326"))
        #expect(preview.provenance == .moduleSnapshot)
        #expect(try tree(directory) == before)
        #expect(!FileManager.default.fileExists(atPath: lock.path))
    }
    @Test func actualStoreCASRejectsAStaleWriterAndInvalidatesTheSavedReadPin() async throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (_, _, record, directory) = try await fixture(root)
        let before = try GISProjectOriginal.read(id: record.id, directory: directory)
        let one = try HeavyEditorProjectStore(directory: GISProjectOriginal.root(in: directory), documentID: record.id, kind: .gis)
        let two = try HeavyEditorProjectStore(directory: GISProjectOriginal.root(in: directory), documentID: record.id, kind: .gis)
        var state = before.state.object; state["title"] = .string("Committed map")
        let saved = try await one.commit(content: .object(state), title: "Committed map", expectedRevision: 0)
        #expect(saved.revision == 1)
        let durable = try GISProjectOriginal.read(id: record.id, directory: directory)
        do { _ = try await two.commit(content: before.document.content, expectedRevision: 0); Issue.record("Stale map commit replaced the original") }
        catch HeavyEditorError.revisionConflict { }
        catch { throw error }
        #expect(try GISProjectOriginal.read(id: record.id, directory: directory).sha256 == durable.sha256)
        do { try before.validate(); Issue.record("Old atomic-file identity pin remained valid") } catch { }
    }
    @Test func duplicateHasANewOriginalIdentityAndPreservesTheSourceAndProjectEnvelope() async throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (_, library, record, directory) = try await fixture(root)
        let saved = try GISProjectOriginal.read(id: record.id, directory: directory)
        let duplicate = try await library.create(kind: .geography, title: "Independent map copy") { target, id in
            try await GISProjectOriginal.copy(saved, to: target, id: id, title: "Independent map copy")
        }
        let copiedLocation = try await library.resolve(duplicate.id)
        let copied = try GISProjectOriginal.read(id: duplicate.id, directory: copiedLocation.url)
        #expect(copied.document.id != saved.document.id)
        #expect(copied.document.kind == .gis && copied.document.revision == 0)
        #expect(copied.state["title"].string == "Independent map copy")
        #expect(try GISProjectOriginal.read(id: record.id, directory: directory).sha256 == saved.sha256)
        let envelope = try EditorJSON.decode(GISProjectOriginal.projectData(saved))
        #expect(envelope["kind"].string == "gis" && envelope["data"] == saved.state)
        #expect(envelope["history"]["past"].array.isEmpty)
    }
    @Test func actualLibraryMovePreservesProjectIdentityAndRejectsAnOldLocationPin() async throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (_, library, record, directory) = try await fixture(root)
        let saved = try GISProjectOriginal.read(id: record.id, directory: directory)
        try await library.createFolder("Maps", in: [])
        let moved = try await library.move(record.id, to: ["Maps"], expectedRelativePath: record.relativePath)
        let current = try await library.resolve(record.id)
        #expect(moved.id == record.id && current.url != directory)
        #expect(try GISProjectOriginal.read(id: record.id, directory: current.url).sha256 == saved.sha256)
        do { try saved.validate(); Issue.record("Moved original accepted a stale path pin") } catch { }
    }
    @Test func nativeImportRunsTheActualGISDispatcherBeforePublishingItsLibraryRecord() async throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("actual-points.geojson")
        let bytes = Data(#"{"type":"FeatureCollection","features":[{"type":"Feature","id":"observed-site","geometry":{"type":"Point","coordinates":[151.2,-33.8]},"properties":{"name":"Actual site","value":17}}]}"#.utf8)
        try bytes.write(to: source)
        let service = PersonalContentService(root: root.appendingPathComponent("Library", isDirectory: true))
        let record = try await service.importGeography(source, folders: [])
        let location = try await service.library().resolve(record.id)
        let saved = try GISProjectOriginal.read(id: record.id, directory: location.url)
        let feature = try #require(saved.state["layers"].array.first?["data"]["features"].array.first)
        #expect(record.kind == .geography && saved.document.revision == 1)
        #expect(feature["properties"]["value"].number == 17)
        #expect(feature["geometry"]["coordinates"].array.first?.number == 151.2)
        #expect(try Data(contentsOf: source) == bytes)
    }
    /// Session's production resolver intentionally uses the actual Personal
    /// Library. These two fixtures therefore create unique test-owned originals
    /// there, close their service first, then remove only their own packages.
    private func sessionFixture() async throws -> (PersonalContentRecord, URL) {
        let record = try await PersonalContentService.shared.create(kind: .geography, title: "GIS session contract " + UUID().uuidString)
        let location = try await PersonalContentService.shared.library().resolve(record.id)
        return (record, location.url)
    }
    @Test func actualExternalCommitCanRefreshThenEditAndCloseWithoutAnOldPinConflict() async throws {
        let (record, directory) = try await sessionFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await GISProjectSession.open(id: record.id, directory: directory)
        let owner = try session.beginPresentation()
        do {
            let use = try session.retainModelUse()
            do { try await session.refresh(owner); Issue.record("Refresh interrupted a live model use") }
            catch PersonalFileActionError.busy { }
            catch { session.releaseModelUse(use); throw error }
            #expect(!session.isClosed)
            session.releaseModelUse(use)
            let before = try GISProjectOriginal.read(id: record.id, directory: directory)
            let external = try HeavyEditorProjectStore(directory: GISProjectOriginal.root(in: directory), documentID: record.id, kind: .gis)
            var next = before.state.object; next["title"] = .string("Externally committed map")
            let committed = try await external.commit(content: .object(next), title: "Externally committed map", expectedRevision: before.document.revision)
            try await session.refresh(owner)
            #expect(session.controller.document == committed)
            #expect(try session.originalSHA256() == GISProjectOriginal.read(id: record.id, directory: directory).sha256)
            _ = try await session.controller.execute("layer.create", arguments: .object(["name": .string("After refresh")]), expectedRevision: committed.revision)
            #expect(session.controller.document.revision == committed.revision + 1)
            let closed = await session.flushForClose(owner)
            #expect(closed && session.isClosed)
        } catch { await session.presentationEnded(owner); throw error }
        await session.presentationEnded(owner)
    }
    @Test func unchangedCloseKeepsRevisionAndACameraOnlyChangeStillPersists() async throws {
        let (record, directory) = try await sessionFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        // An untouched close must not append a bare document.save revision.
        let first = try await GISProjectSession.open(id: record.id, directory: directory)
        let firstOwner = try first.beginPresentation()
        #expect(try GISProjectOriginal.read(id: record.id, directory: directory).document.revision == 0)
        #expect(await first.flushForClose(firstOwner))
        #expect(try GISProjectOriginal.read(id: record.id, directory: directory).document.revision == 0)

        // A real content edit already committed once; closing again is a no-op.
        let second = try await GISProjectSession.open(id: record.id, directory: directory)
        let secondOwner = try second.beginPresentation()
        _ = try await second.controller.execute("layer.create", arguments: .object(["name": .string("No extra save")]), expectedRevision: 0)
        #expect(second.controller.document.revision == 1)
        #expect(await second.flushForClose(secondOwner))
        #expect(try GISProjectOriginal.read(id: record.id, directory: directory).document.revision == 1)

        // A real camera move is still a view change worth committing.
        let third = try await GISProjectSession.open(id: record.id, directory: directory)
        let thirdOwner = try third.beginPresentation()
        _ = try await third.controller.webView.evaluateJavaScript("window.FloeEditor.liveView={center:[-7.3334,20],zoom:3}; 'ok'")
        try await third.controller.refreshPresentation()
        #expect(await third.flushForClose(thirdOwner))
        let saved = try GISProjectOriginal.read(id: record.id, directory: directory)
        #expect(saved.document.revision == 2)
        let view = saved.state["view"]
        #expect(abs((view["center"].array.first?.number ?? 0) - (-7.3334)) < 1e-9)
        #expect(view["zoom"].number == 3)
        // The existing CAS still rejects an old writer.
        let stale = try HeavyEditorProjectStore(directory: GISProjectOriginal.root(in: directory), documentID: record.id, kind: .gis)
        do { _ = try await stale.commit(content: saved.document.content, expectedRevision: 1); Issue.record("Stale view commit replaced the original") }
        catch HeavyEditorError.revisionConflict { }
        catch { throw error }
    }
    @Test func secondPresentationIsRefusedWithoutClosingTheFirstController() async throws {
        let (record, directory) = try await sessionFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await GISProjectSession.open(id: record.id, directory: directory)
        let owner = try session.beginPresentation()
        do {
            do { _ = try session.beginPresentation(); Issue.record("One WK controller was accepted by two presentations") }
            catch PersonalFileActionError.busy { }
            #expect(!session.isClosed)
            let revision = session.controller.document.revision
            _ = try await session.controller.execute("layer.create", arguments: .object(["name": .string("First window remains active")]), expectedRevision: revision)
            let closed = await session.flushForClose(owner)
            #expect(closed && session.isClosed)
            let reopened = try await GISProjectSession.open(id: record.id, directory: directory)
            let reopenedOwner = try reopened.beginPresentation()
            #expect(reopened !== session && !reopened.isClosed)
            let closedAgain = await reopened.flushForClose(reopenedOwner)
            #expect(closedAgain)
        } catch { await session.presentationEnded(owner); throw error }
        await session.presentationEnded(owner)
    }

    @Test func lateDismissalCannotCloseTheReopenedMapWhenTheAssistantFinishes() async throws {
        let (record, directory) = try await sessionFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await GISProjectSession.open(id: record.id, directory: directory)
        let oldOwner = try first.beginPresentation()
        let modelUse = try first.retainModelUse()
        var latestOwner = oldOwner
        do {
            try #require(await first.endPresentationKeepingModelWork(oldOwner))
            let reopened = try await GISProjectSession.open(id: record.id, directory: directory)
            #expect(first === reopened)
            let newOwner = try reopened.beginPresentation()
            latestOwner = newOwner
            #expect(newOwner != oldOwner)
            await first.presentationEnded(oldOwner)
            #expect(await first.endPresentationKeepingModelWork(oldOwner) == false)
            do {
                try await first.refresh(oldOwner)
                Issue.record("A stale presentation refreshed the new map")
            } catch is CancellationError { }

            let original = try GISProjectOriginal.read(id: record.id, directory: directory)
            _ = try await first.controller.execute("layer.create", arguments: .object(["name": .string("Assistant edit")]),
                expectedRevision: original.document.revision)
            first.releaseModelUse(modelUse)
            #expect(!reopened.isClosed)
            #expect(await first.flushForClose(oldOwner) == false)
            do {
                _ = try reopened.beginPresentation()
                Issue.record("The old dismissal released the new presentation")
            } catch PersonalFileActionError.busy { }
            try await reopened.requireOriginal()
            _ = try await reopened.controller.execute("layer.create", arguments: .object(["name": .string("Reopened editor")]),
                expectedRevision: original.document.revision + 1)
            try #require(await reopened.flushForClose(newOwner))
            let saved = try GISProjectOriginal.read(id: record.id, directory: directory)
            #expect(saved.document.revision == original.document.revision + 2)
            let names = saved.state["layers"].array.compactMap { $0["name"].string }
            #expect(names.count == 2 && Set(names) == ["Assistant edit", "Reopened editor"])
        } catch {
            first.releaseModelUse(modelUse)
            await first.presentationEnded(latestOwner)
            throw error
        }
    }

    // MARK: - Assistant tool round-trip, export, reopen and layout title

    private func gisToolContext(conversation: UUID, run: UUID) throws -> ToolContext {
        var value = ToolContext(runID: run, toolCallID: "gis-closure",
            allowedToolNames: GISProductionHost.names,
            serviceStorePaths: [TypedMutationContract.nativeStudioLibraryStoreKey: try PersonalContentLibrary.applicationRoot().path],
            cancellation: CancellationToken(), conversationID: conversation)
        value.frozenEffectiveCatalogNames = GISProductionHost.names
        return value
    }

    private func invokeGIS(_ name: String, _ args: EditorJSON, registry: ToolRunnerRegistry, template: ToolContext) async throws -> ToolExecutionOutput {
        var value = template
        value.executionToolName = name; value.toolCallID = "gis-closure-" + UUID().uuidString
        value.runtimeAuthority = nil; value.approvalGrantID = nil
        let data = try args.data(), runner = try #require(registry.runner(named: name))
        if runner.descriptor.isSideEffecting {
            let approval = UUID(); value.approvalGrantID = approval
            var call = try ToolCall(id: value.toolCallID!, toolName: name, argumentsJSON: data, scope: value.scope)
            call.idempotencyKey = value.toolIdempotencyKey
            let binding = value.runtimeAuthorityBinding(toolName: name, operation: "apply",
                canonicalTarget: RuntimeAuthorityDigest.canonicalTarget(for: call, descriptor: runner.descriptor,
                    workspaceRootURL: value.workspaceRootURL, stagedDocument: value.canvasStagedDocument, serviceStorePaths: value.serviceStorePaths),
                baseRevision: RuntimeAuthorityDigest.baseRevision(in: data), payloadDigest: RuntimeAuthorityDigest.payloadDigest(data))
            value.runtimeAuthority = await RuntimeAuthorityStore.shared.issue(.init(runID: binding.runID, taskID: binding.taskID,
                environmentBinding: binding.environmentBinding, canonicalTarget: binding.canonicalTarget, toolName: binding.toolName,
                operation: binding.operation, operationID: binding.operationID, idempotencyKey: binding.idempotencyKey,
                baseRevision: binding.baseRevision, payloadDigest: binding.payloadDigest, approvalGrantID: approval))
        }
        return try await runner.execute(argumentsJSON: data, context: value)
    }

    @Test func registeredGISAssistantLayersAnnotationsSaveReopenAndExport() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let title = "Harbour survey " + UUID().uuidString.prefix(8)
        let record = try await PersonalContentService.shared.create(kind: .geography, title: title)
        let conversation = try await environment.studioCoordinator.assistant(for: record), run = UUID()
        func cleanup() async {
            try? await environment.conversationStore.deleteConversation(id: conversation)
            if let current = try? await PersonalContentService.shared.library().resolve(record.id) {
                try? await PersonalLibraryFileActions.deleteFromFiles(.work(current.record), usingTrash: false, environment: environment)
            }
        }
        do {
            try await environment.runStore.saveRun(.init(id: run, conversationID: conversation, state: "executing",
                goal: "GIS closure", startedAt: Date()))
            let registry = ToolRunnerRegistry()
            try makeGISProductionToolBridge(environment: environment).register(in: registry, kinds: [.gis])
            let template = try gisToolContext(conversation: conversation, run: run)
            var revision: Double = 0
            func json(_ output: ToolExecutionOutput) throws -> EditorJSON {
                try EditorJSON.decode(Data((output.capturedOutput ?? output.summary).utf8))
            }
            func perform(_ tool: String, _ command: String, _ arguments: EditorJSON = .object([:])) async throws -> EditorJSON {
                let output = try await invokeGIS(tool, .object([
                    "projectID": .string(record.id.uuidString), "baseRevision": .number(revision),
                    "command": .string(command), "arguments": arguments
                ]), registry: registry, template: template)
                let body = try json(output)
                revision = try #require(body["baseRevision"].number)
                return body
            }

            let described = try json(try await invokeGIS("gis.describe", .object(["projectID": .string(record.id.uuidString)]),
                registry: registry, template: template))
            #expect(described["baseRevision"].number == 0)
            let commands = Set(described["commands"].array.compactMap { $0["id"].string })
            #expect(commands.isSuperset(of: ["layer.create", "feature.add", "attribute.set", "layout.annotation", "layout.export", "file.export"]))

            let created = try await perform("gis.invoke", "layer.create", .object(["name": .string("Observed sites"), "crs": .string("EPSG:4326")]))
            let layerID = try #require(created["result"]["layerID"].string)
            let added = try await perform("gis.invoke", "feature.add", .object([
                "layer": .string(layerID), "geometry": .string("Point"),
                "coordinates": .array([.number(151.21), .number(-33.87)]),
                "properties": .object(["name": .string("Harbour site"), "value": .number(42)])
            ]))
            let featureID = try #require(added["result"]["featureID"].string)
            _ = try await perform("gis.invoke", "attribute.set", .object([
                "layer": .string(layerID), "feature": .string(featureID), "field": .string("value"),
                "type": .string("number"), "value": .number(58)
            ]))
            _ = try await perform("gis.invoke", "layout.annotation", .object([
                "text": .string("Harbour survey"), "x": .number(151.21), "y": .number(-33.87), "size": .number(20)
            ]))
            _ = try await perform("gis.invoke", "layout.settings", .object([
                "title": .string(""), "paper": .string("A4"), "orientation": .string("landscape")
            ]))
            #expect(revision == 5)

            let queried = try await perform("gis.query", "query.attributes", .object([
                "layer": .string(layerID), "field": .string("value"), "operator": .string("greater"), "value": .number(50)
            ]))
            #expect(revision == 5 && queried["result"].array.first?["value"].number == 58)

            let geoJSONOutput = try await invokeGIS("gis.export", .object([
                "projectID": .string(record.id.uuidString), "baseRevision": .number(revision),
                "command": .string("file.export"),
                "arguments": .object(["layer": .string(layerID), "format": .string("geojson"), "name": .string("observed-sites")])
            ]), registry: registry, template: template)
            revision = try #require(try json(geoJSONOutput)["baseRevision"].number)
            let geoReceipt = try #require(geoJSONOutput.outputFiles.first)
            guard case .verified(let geoURL) = RunOutputSnapshotStore.verify(geoReceipt) else {
                Issue.record("GIS GeoJSON export was not a verifiable run output"); throw HeavyEditorError.invalidDocument
            }
            let geoText = try String(contentsOf: geoURL, encoding: .utf8)
            #expect(geoText.contains("Harbour site") && geoText.contains("58"))

            let svgOutput = try await invokeGIS("gis.export", .object([
                "projectID": .string(record.id.uuidString), "baseRevision": .number(revision),
                "command": .string("layout.export"),
                "arguments": .object(["format": .string("svg"), "width": .number(640), "height": .number(480)])
            ]), registry: registry, template: template)
            let svgReceipt = try #require(svgOutput.outputFiles.first)
            guard case .verified(let svgURL) = RunOutputSnapshotStore.verify(svgReceipt) else {
                Issue.record("GIS SVG layout export was not a verifiable run output"); throw HeavyEditorError.invalidDocument
            }
            let svg = try String(contentsOf: svgURL, encoding: .utf8)
            #expect(svg.contains("Harbour survey") && svg.contains(title) && !svg.contains("NaN"))

            let packageOutput = try await invokeGIS("gis.export", .object([
                "projectID": .string(record.id.uuidString), "baseRevision": .number(revision),
                "command": .string("file.export"),
                "arguments": .object(["layer": .string(layerID), "format": .string("gpkg"), "name": .string("observed-sites")])
            ]), registry: registry, template: template)
            let packageReceipt = try #require(packageOutput.outputFiles.first)
            guard case .verified(let packageURL) = RunOutputSnapshotStore.verify(packageReceipt) else {
                Issue.record("GIS GeoPackage export was not a verifiable run output"); throw HeavyEditorError.invalidDocument
            }
            #expect(try Data(contentsOf: packageURL).prefix(16) == Data("SQLite format 3\0".utf8))

            let location = try await PersonalContentService.shared.library().resolve(record.id)
            let openSession = try await GISProjectSession.open(id: record.id, directory: location.url)
            let owner = try openSession.beginPresentation()
            #expect(openSession.controller.document.revision == 5)
            #expect(await openSession.flushForClose(owner))
            let saved = try GISProjectOriginal.read(id: record.id, directory: location.url)
            #expect(saved.document.revision == 5)
            #expect(saved.state["layers"].array.first?["data"]["features"].array.first?["properties"]["value"].number == 58)
            let annotations = saved.state["layout"]["annotations"].array
            #expect(annotations.count == 1 && annotations.first?["text"].string == "Harbour survey")
            #expect(annotations.first?["x"].number == 151.21 && annotations.first?["y"].number == -33.87)

            // Reopen the saved original again: no bare revision is appended.
            let reopened = try await GISProjectSession.open(id: record.id, directory: location.url)
            let reopenedOwner = try reopened.beginPresentation()
            await reopened.loadExportHistory()
            #expect(reopened.exportHistory.count == 3 && !reopened.incompleteHistory)
            #expect(reopened.exportHistory.allSatisfy { reopened.isCurrent($0) && $0.revision == 5 })
            let restored = try #require(reopened.exportHistory.first { $0.receipt.name.hasSuffix(".geojson") })
            #expect(throws: (any Error).self) { try reopened.exportFile(restored.receipt) }
            let snapshot = try await reopened.share(restored)
            defer { snapshot.finish() }
            #expect(try String(contentsOf: snapshot.url, encoding: .utf8) == geoText)
            #expect(reopened.controller.document == saved.document)
            #expect(await reopened.flushForClose(reopenedOwner))
            #expect(try GISProjectOriginal.read(id: record.id, directory: location.url).document.revision == 5)
        } catch { await cleanup(); throw error }
        await cleanup()
    }

    @Test func exportsReopenAndSearchBeyondFirstPageWithTiedDates() throws {
        let root = try makeRoot(), project = UUID()
        defer { try? FileManager.default.removeItem(at: root) }
        let gis = root.appendingPathComponent("GIS", isDirectory: true)
        try FileManager.default.createDirectory(at: gis, withIntermediateDirectories: false)
        let url = gis.appendingPathComponent("Document.json")
        try Data("map".utf8).write(to: url)
        let pin = try PersonalPreviewFile(root: root, url: url, maximumBytes: 128)
        let digest = try pin.sha256()
        var records = [GISExportRecord]()
        for i in 0..<66 {
            let artifact = try HeavyEditorArtifact(name: "海岸.csv", mediaType: "text/csv", data: Data("x,y\n1,\(i)".utf8))
            let (item, file) = try GISExportRecord.save(root: root, project: project, revision: 7, digest: digest,
                                                       artifact: artifact, original: pin)
            let tied = GISExportRecord(id: item.id, project: project, revision: 7, originalSHA256: digest,
                                       receipt: item.receipt, created: Date(timeIntervalSince1970: 100))
            let marker = file.url.deletingLastPathComponent().appendingPathComponent(".floe-export-v1.json")
            try JSONEncoder().encode(tied).write(to: marker, options: .atomic)
            records.append(tied)
        }
        let snapshot = try tree(root)
        let ordered = records.sorted { $0.id.uuidString > $1.id.uuidString }
        let first = try GISExportRecord.history(root: root, project: project)
        #expect(first.items.count == 64 && !first.incomplete)
        let cursor = try #require(first.next)
        let second = try GISExportRecord.history(root: root, project: project, after: cursor)
        #expect(second.items.count == 2 && second.next == nil && !second.incomplete)
        #expect((first.items + second.items).map(\.id) == ordered.map(\.id))
        let earliest = try #require(ordered.last)
        let query = "海岸.CSV R7 #" + earliest.exportNumber
        let match = try GISExportRecord.history(root: root, project: project, query: query)
        #expect(match.items.contains { $0.id == earliest.id })
        #expect(try GISExportRecord.history(root: root, project: project, query: "r70").items.isEmpty)
        #expect(try GISExportRecord.history(root: root, project: UUID(), query: query).items.isEmpty)
        #expect(try tree(root) == snapshot)

        let new = try HeavyEditorArtifact(name: "河流.csv", mediaType: "text/csv", data: Data("x,y\n0,0".utf8))
        _ = try GISExportRecord.save(root: root, project: project, revision: 8, digest: digest, artifact: new, original: pin)
        let continued = try GISExportRecord.history(root: root, project: project, after: cursor)
        #expect(continued.items.map(\.id) == second.items.map(\.id))
        let output = root.appendingPathComponent("recovered.csv")
        try earliest.copyForShare(root: root, project: project, to: output)
        #expect(previewHash(try Data(contentsOf: output)) == earliest.receipt.sha256)
    }

    @Test func exportHistoryRejectsForeignDamagedAndLinkedArtifacts() throws {
        let root = try makeRoot(), project = UUID()
        defer { try? FileManager.default.removeItem(at: root) }
        let gis = root.appendingPathComponent("GIS", isDirectory: true)
        try FileManager.default.createDirectory(at: gis, withIntermediateDirectories: false)
        let url = gis.appendingPathComponent("Document.json")
        try Data("test-original".utf8).write(to: url)
        let pin = try PersonalPreviewFile(root: root, url: url, maximumBytes: 128)
        let digest = try pin.sha256()
        let artifact = try HeavyEditorArtifact(name: "海岸.csv", mediaType: "text/csv", data: Data("xy".utf8))
        let (item, file) = try GISExportRecord.save(root: root, project: project, revision: 3, digest: digest,
                                                   artifact: artifact, original: pin)
        #expect(try GISExportRecord.history(root: root, project: project).items.map(\.id) == [item.id])
        #expect(try GISExportRecord.history(root: root, project: UUID()).items.isEmpty)
        #expect(!item.belongsTo(revision: 4, digest: digest))
        #expect(!item.belongsTo(revision: 3, digest: String(repeating: "0", count: 64)))
        try Data("xx".utf8).write(to: file.url)
        #expect(try GISExportRecord.history(root: root, project: project).items.isEmpty)
        try FileManager.default.removeItem(at: file.url)
        let twin = root.appendingPathComponent("other.csv")
        try artifact.data.write(to: twin)
        try FileManager.default.createSymbolicLink(at: file.url, withDestinationURL: twin)
        #expect(try GISExportRecord.history(root: root, project: project).items.isEmpty)
        #expect(throws: (any Error).self) {
            try item.copyForShare(root: root, project: project, to: root.appendingPathComponent("share.csv"))
        }
        try pin.verifyHash(digest)
    }

    @Test func unmodifiedMapCloseAdoptsExternalReplacementAndSelfRefreshKeepsLivePage() async throws {
        let (record, directory) = try await sessionFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await GISProjectSession.open(id: record.id, directory: directory)
        let owner = try session.beginPresentation()
        let liveController = session.controller
        // An unchanged self-refresh (the echo of our own save notification)
        // must not tear down or reload the live controller.
        try await session.refresh(owner)
        #expect(!session.isClosed && session.controller === liveController && session.controller.document.revision == 0)

        // An external writer atomically replaces the original while the map is
        // open and unmodified; closing adopts the durable newer original.
        let external = try HeavyEditorProjectStore(directory: GISProjectOriginal.root(in: directory), documentID: record.id, kind: .gis)
        var state = session.controller.document.content.object
        state["title"] = .string("Externally replaced map")
        _ = try await external.commit(content: .object(state), title: "Externally replaced map", expectedRevision: 0)
        #expect(await session.flushForClose(owner))
        #expect(session.isClosed)
        #expect(try GISProjectOriginal.read(id: record.id, directory: directory).document.title == "Externally replaced map")
        let reopened = try await GISProjectSession.open(id: record.id, directory: directory)
        let reopenedOwner = try reopened.beginPresentation()
        #expect(reopened.controller.document.title == "Externally replaced map")
        #expect(await reopened.flushForClose(reopenedOwner))
    }

    @Test func externalReplacementCannotDiscardAnUnreportedCameraMoveOrOverwriteTheNewMap() async throws {
        let (record, directory) = try await sessionFixture()
        defer { try? FileManager.default.removeItem(at:directory) }
        let session = try await GISProjectSession.open(id:record.id,directory:directory)
        let owner = try session.beginPresentation()
        do {
            // The WK page has a local gesture but the native snapshot is still old.
            _ = try await session.controller.webView.evaluateJavaScript("window.FloeEditor.liveView={center:[-7.3334,20],zoom:3}; 'ok'")
            try await session.refresh(owner)
            let external = try HeavyEditorProjectStore(directory:GISProjectOriginal.root(in:directory),documentID:record.id,kind:.gis)
            var state = session.controller.document.content.object
            state["title"] = .string("Changed elsewhere")
            let committed = try await external.commit(content:.object(state),title:"Changed elsewhere",expectedRevision:0)
            let closed = await session.flushForClose(owner)
            #expect(!closed && !session.isClosed)
            #expect(session.controller.document.revision == 0)
            #expect(session.controller.presentation["view"]["zoom"].number == 3)
            #expect(try GISProjectOriginal.read(id:record.id,directory:directory).document == committed)
            do { try await session.requireOriginal(); Issue.record("A camera inspection rebound the stale writer") }
            catch PersonalContentPreviewError.sourceChanged {}
        } catch { await session.presentationEnded(owner); throw error }
        await session.presentationEnded(owner)
    }

    @Test func mapCopyClearsFrozenDefaultLayoutTitleButKeepsCustomLayoutTitle() async throws {
        #expect(GISWorkbench.makeDocument(title: "Fresh map").content["layout"]["title"].string == "")
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let (_, _, record, directory) = try await fixture(root)
        let initial = try GISProjectOriginal.read(id: record.id, directory: directory)
        // Simulate a project saved before layout.title defaulted to empty.
        var legacy = initial.document.content.object
        if case .object(var layout) = legacy["layout"] {
            layout["title"] = .string(initial.document.title); legacy["layout"] = .object(layout)
        }
        let legacyStore = try HeavyEditorProjectStore(directory: GISProjectOriginal.root(in: directory), documentID: record.id, kind: .gis)
        _ = try await legacyStore.commit(content: .object(legacy), expectedRevision: initial.document.revision)
        let legacySaved = try GISProjectOriginal.read(id: record.id, directory: directory)

        let copyTarget = root.appendingPathComponent("copy-legacy", isDirectory: true)
        let legacyCopyID = UUID()
        try await GISProjectOriginal.copy(legacySaved, to: copyTarget, id: legacyCopyID, title: "Renamed copy")
        #expect(try GISProjectOriginal.read(id: legacyCopyID, directory: copyTarget).state["layout"]["title"].string == "")

        var custom = legacySaved.state.object
        if case .object(var layout) = custom["layout"] {
            layout["title"] = .string("Custom print title"); custom["layout"] = .object(layout)
        }
        _ = try await legacyStore.commit(content: .object(["data": .object(custom), "history": legacySaved.document.content["history"]]),
            expectedRevision: legacySaved.document.revision)
        let customSaved = try GISProjectOriginal.read(id: record.id, directory: directory)
        let customTarget = root.appendingPathComponent("copy-custom", isDirectory: true)
        let customID = UUID()
        try await GISProjectOriginal.copy(customSaved, to: customTarget, id: customID, title: "Another copy")
        #expect(try GISProjectOriginal.read(id: customID, directory: customTarget).state["layout"]["title"].string == "Custom print title")
    }
}
#endif
