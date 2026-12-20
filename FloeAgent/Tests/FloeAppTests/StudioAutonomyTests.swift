// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CryptoKit
import Testing
import FloeCore
import FloeTools
import FloeCAD
import FloeManufacturingCore
import FloeManufacturingUI
import FloeElectronicsCore
@testable import FloeApp

@MainActor @Suite("Studio autonomy copies, parallel merge and same-version delivery", .serialized)
struct StudioAutonomyTests {
    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Pure contracts

    @Test func lineageAndCopyTitleValidationAreStrict() throws {
        let copyID = UUID(), sourceID = UUID(), baseID = UUID()
        let digest = sha256(Data("base".utf8))
        let lineage = StudioCopyLineage(
            copyProjectID: copyID, sourceProjectID: sourceID, sourceTitle: "支架",
            sourceRevision: digest, baseVersionID: baseID,
            baseContentSHA256: digest, baseModelSHA256: digest)
        let decoded = try JSONDecoder().decode(StudioCopyLineage.self, from: JSONEncoder().encode(lineage))
        #expect(try decoded.validated(for: copyID) == lineage)
        #expect(throws: StudioCopyError.self) { try decoded.validated(for: sourceID) }

        let selfCopy = StudioCopyLineage(copyProjectID: copyID, sourceProjectID: copyID,
                                         sourceTitle: "支架", sourceRevision: digest)
        #expect(throws: StudioCopyError.self) { try selfCopy.validated(for: copyID) }
        let partialBase = StudioCopyLineage(copyProjectID: copyID, sourceProjectID: sourceID,
                                            sourceTitle: "支架", sourceRevision: digest, baseVersionID: baseID)
        #expect(throws: StudioCopyError.self) { try partialBase.validated(for: copyID) }

        #expect(try StudioCopyLineage.validatedTitle("  支架 副本  ") == "支架 副本")
        for bad in ["", "   ", "../a", "a/b", "a\\b", "a:b", ".hidden", ".floeproject",
                    String(repeating: "长", count: 161), "bad\nname"] {
            #expect(throws: StudioCopyError.self, "\(bad)") { try StudioCopyLineage.validatedTitle(bad) }
        }
        let long = String(repeating: "件", count: 200) + ".floecad"
        let suggested = StudioCopyLineage.suggestedTitle(basedOn: long, suffix: "ab12")
        #expect(suggested.count <= StudioCopyLineage.maximumTitleCharacters)
        #expect(!suggested.contains(".floecad"))
        #expect(try StudioCopyLineage.validatedTitle(suggested) == suggested)
    }

    @Test func mergeResolutionAndDeliveryReuseRules() throws {
        try StudioCopyMergePlanner.validateResolutions([:], conflictIDs: [])
        let conflicts = ["feature:A", "order"]
        let valid = ["feature:A": "current", "order": "incoming"]
        try StudioCopyMergePlanner.validateResolutions(valid, conflictIDs: conflicts)
        #expect(StudioCopyMergePlanner.missingResolutions(["feature:A": "current"], conflictIDs: conflicts) == ["order"])
        #expect(StudioCopyMergePlanner.hasUnsupported(["current", "unsupported"]))
        #expect(!StudioCopyMergePlanner.hasUnsupported(["current", "incoming", "same"]))

        do {
            try StudioCopyMergePlanner.validateResolutions(["feature:A": "current"], conflictIDs: conflicts)
            Issue.record("Missing conflict choice was accepted")
        } catch StudioCopyError.invalidResolutions(let reason) { #expect(reason == "unresolved") }
        do {
            try StudioCopyMergePlanner.validateResolutions(["feature:Z": "current"], conflictIDs: conflicts)
            Issue.record("Unknown conflict row was accepted")
        } catch StudioCopyError.invalidResolutions(let reason) { #expect(reason == "unknownRow") }
        do {
            try StudioCopyMergePlanner.validateResolutions(["feature:A": "both", "order": "current"], conflictIDs: conflicts)
            Issue.record("Invalid conflict choice was accepted")
        } catch StudioCopyError.invalidResolutions(let reason) { #expect(reason == "invalidChoice") }

        let rev = sha256(Data("r1".utf8))
        let findings = ["cad/empty//a", "cad/warn//b"]
        let base = { (candDraft: Bool, blocked: Bool, req: Bool, revision: String, ids: [String], repairs: [String],
                      reqDraft: Bool) in
            StudioDeliveryReuse.canReuse(
                candidateDraft: candDraft, candidateBlocked: blocked, candidateRequestMatches: req,
                candidateRevision: revision, candidateFindingIDs: ids, candidateRepairs: repairs,
                requestedDraft: reqDraft, revision: rev, findingIDs: findings, repairs: ["fixed"])
        }
        #expect(base(false, false, true, rev, findings, ["fixed"], false))
        #expect(base(true, true, true, rev, findings, ["fixed"], true))
        #expect(!base(true, false, true, rev, findings, ["fixed"], false), "Formal delivery must not reuse a draft")
        #expect(!base(false, true, true, rev, findings, ["fixed"], false), "Formal delivery must not reuse a blocked batch")
        #expect(!base(false, false, false, rev, findings, ["fixed"], false))
        #expect(!base(false, false, true, sha256(Data("r2".utf8)), findings, ["fixed"], false))
        #expect(!base(false, false, true, rev, ["cad/empty//a"], ["fixed"], false))
        #expect(base(false, false, true, rev, Array(findings.reversed()), ["fixed"], false))
        #expect(!base(false, false, true, rev, findings + ["cad/extra//c"], ["fixed"], false))
        #expect(!base(false, false, true, rev, findings, ["other"], false))
    }

    @Test func toolSchemasRejectPathsStaleShapesAndInvalidChoices() throws {
        let coordinator = FloeAgentApp.liveEnvironment.studioCoordinator
        let copy = StudioCopyTool(coordinator: coordinator)
        let project = UUID(), batch = UUID()
        let digest = sha256(Data("rev".utf8))
        try copy.validate(.init(projectID: project, action: "create", area: .cad, expectedRevision: digest))
        try copy.validate(.init(projectID: project, action: "create", area: .pcb, batchID: batch))
        #expect(throws: (any Error).self) {
            try copy.validate(.init(projectID: project, action: "create", area: .cad, expectedRevision: digest, batchID: batch))
        }
        #expect(throws: (any Error).self) {
            try copy.validate(.init(projectID: project, action: "sync", area: .cad, expectedRevision: digest))
        }
        #expect(throws: (any Error).self) {
            try copy.validate(.init(projectID: project, action: "sync", area: .print))
        }
        #expect(throws: (any Error).self) {
            try copy.validate(.init(projectID: project, action: "create", area: .cad, boardID: UUID()))
        }
        #expect(throws: (any Error).self) {
            try copy.validate(.init(projectID: project, action: "create", area: .cad, expectedRevision: "ABC"))
        }
        #expect(throws: (any Error).self) {
            try copy.validate(.init(projectID: project, action: "create", area: .cad, title: "../escape"))
        }

        let merge = StudioMergeTool(coordinator: coordinator)
        #expect(throws: (any Error).self) {
            try merge.validate(.init(projectID: project, incomingProjectID: UUID(), area: .cam,
                                     resolutions: ["feature:A": "incoming"]))
        }
        try merge.validate(.init(projectID: project, incomingProjectID: UUID(), area: .cam,
                                 expectedRevision: digest, incomingRevision: digest,
                                 resolutions: ["feature:A": "incoming"]))
        #expect(throws: (any Error).self) {
            try merge.validate(.init(projectID: project, incomingProjectID: project))
        }
        #expect(throws: (any Error).self) {
            try merge.validate(.init(projectID: project, incomingProjectID: UUID(), area: .pcb))
        }
        #expect(throws: (any Error).self) {
            try merge.validate(.init(projectID: project, incomingProjectID: UUID(),
                                     resolutions: ["feature:A": "both"]))
        }
        let oversized = Dictionary(uniqueKeysWithValues: (0...StudioCopyMergePlanner.maximumResolutions)
            .map { ("row-\($0)", "current") })
        #expect(throws: (any Error).self) {
            try merge.validate(.init(projectID: project, incomingProjectID: UUID(), resolutions: oversized))
        }

        var copyFields = ["action": "create", "projectID": project.uuidString, "area": "cad", "expectedRevision": digest]
        #expect(TypedMutationContract.specs(for: "studio.copy", arguments: copyFields).count == 1)
        copyFields["path"] = "../elsewhere"
        #expect(TypedMutationContract.specs(for: "studio.copy", arguments: copyFields).isEmpty)
        var mergeFields: [String: Any] = ["projectID": project.uuidString, "incomingProjectID": UUID().uuidString,
                                          "expectedRevision": digest, "incomingRevision": digest]
        #expect(TypedMutationContract.specs(for: "studio.merge", arguments: mergeFields).count == 1)
        mergeFields["resolutions"] = ["feature:A": "incoming"]
        #expect(TypedMutationContract.specs(for: "studio.merge", arguments: mergeFields).isEmpty)

        let status = StudioDeliveryTool<DeliveryStatus>(coordinator: coordinator)
        try status.validate(.init(projectID: project, batchID: batch, fileName: "Report.pdf"))
        for bad in ["../Report.pdf", "a/b", "a\\b", "a:b", ""] {
            #expect(throws: (any Error).self) {
                try status.validate(.init(projectID: project, batchID: batch, fileName: bad))
            }
        }
        #expect(throws: (any Error).self) {
            try status.validate(.init(projectID: project, fileName: "Report.pdf"))
        }
    }

    private func decodeToolValue<T: Decodable>(_ type: T.Type, _ object: Any?) throws -> T {
        let value = try #require(object)
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }

    // MARK: - Native CAD workbench fixtures

    private struct Fixture {
        let record: PersonalContentRecord
        let directory: URL
        let firstFeature: UUID
        let secondFeature: UUID
    }

    private func makeCADWork(title: String) async throws -> Fixture {
        let record = try await PersonalContentService.shared.create(kind: .cad3D, title: title)
        let directory = try await PersonalContentService.shared.library().resolve(record.id).url
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        var ids: [UUID] = []
        for x in [0.0, 100.0] {
            let sketch = document.execute(["op": "sketch.create", "args": ["origin": [x, 0, 0], "xAxis": [1, 0, 0], "yAxis": [0, 0, -1]]])
            try #require(sketch.isOK, "\(sketch.message ?? "sketch.create")")
            let payload = try #require(try JSONSerialization.jsonObject(with: sketch.payload) as? [String: Any])
            let sketchID = try #require(payload["sketchID"] as? String)
            for command: [String: Any] in [
                ["op": "sketch.addEntities", "args": ["sketchID": sketchID, "entities": [["kind": "rect", "min": [0, 0], "max": [10, 10]]]]],
                ["op": "feature.extrude", "args": ["sketchID": sketchID, "seedPoint": [5, 5], "distance": 10]],
            ] {
                let result = document.execute(command)
                try #require(result.isOK, "\(result.message ?? "CAD command")")
            }
            let reply = document.nativeQueryJSON(["scope": "features"])
            let rows = try #require((try JSONSerialization.jsonObject(with: reply.payload) as? [String: Any])?["rows"] as? [[String: Any]])
            let feature = try #require(rows.last(where: { $0["kind"] as? String == "extrude" })?["id"] as? String)
            let id = try #require(UUID(uuidString: feature))
            try #require(!ids.contains(id))
            ids.append(id)
        }
        try #require(await document.save().succeeded)
        document.close()
        return Fixture(record: record, directory: directory, firstFeature: ids[0], secondFeature: ids[1])
    }

    private func cleanup(_ record: PersonalContentRecord) async {
        if let directory = try? await PersonalContentService.shared.library().resolve(record.id).url {
            if let document = try? await PersonalCADSessions.open(id: record.id, directory: directory) {
                document.close()
            }
            try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: directory)
        }
        try? StudioDeliveryBatch.purge(record.id)
        StudioProjectHistory.purge(record.id)
        if let current = try? await PersonalContentService.shared.library().resolve(record.id).record {
            _ = try? await PersonalContentService.shared.library().softDelete(current)
        }
    }

    private func editDistance(_ fixture: Fixture, featureID: UUID, distance: Double) async throws {
        let document = try await PersonalCADSessions.open(id: fixture.record.id, directory: fixture.directory)
        let service = CADParameterService(document: document)
        let updated = service.handle(action: "update", args: [
            "feature_id": featureID.uuidString, "changes": ["distance": distance],
        ])
        try #require(updated["ok"] as? Bool == true, "\(updated)")
        try #require(await document.save().succeeded)
        document.close()
    }

    private func extrudeDistance(_ record: PersonalContentRecord, featureID: UUID) async throws -> Double {
        let directory = try await PersonalContentService.shared.library().resolve(record.id).url
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        defer { document.close() }
        let reply = document.nativeQueryJSON(["scope": "features"])
        let rows = try #require((try JSONSerialization.jsonObject(with: reply.payload) as? [String: Any])?["rows"] as? [[String: Any]])
        let row = try #require(rows.first { $0["id"] as? String == featureID.uuidString })
        try #require(row["kind"] as? String == "extrude")
        let parameters = try #require(row["parameters"] as? [[String: Any]])
        return try #require(parameters.first { $0["name"] as? String == "distance" }?["value"] as? Double)
    }

    // MARK: - Real tool lifecycle: copy, merge, conflicts, stale, sync, reuse

    @Test(.timeLimit(.minutes(5))) func registeredCopyMergeConflictStaleSyncAndSameVersionDelivery() async throws {
        typealias Object = [String: Any]
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        registerStudioAgentTools(environment: app)
        let fixture = try await makeCADWork(title: "并行支架 " + UUID().uuidString.prefix(6))
        let originalID = fixture.record.id
        let originalCAD = fixture.directory.appendingPathComponent("Document.floecad")
        let originalIdentity = await FloeCADDocument.storedIdentity(at: originalCAD)
        let owner = try await app.studioCoordinator.assistant(for: fixture.record)
        let runID = UUID()
        try await app.runStore.saveRun(.init(id: runID, conversationID: owner, state: "executing",
                                             goal: "Copy and merge", startedAt: Date()))
        var createdIDs: [UUID] = []
        @MainActor func cleanupAll() async {
            for id in createdIDs {
                if let record = try? await PersonalContentService.shared.library().resolve(id).record {
                    await cleanup(record)
                }
            }
            await cleanup(fixture.record)
            try? await app.conversationStore.deleteConversation(id: owner)
            try? RunOutputCleanupQueue.removeOwnedSnapshots(for: .init(conversationID: owner, runIDs: [runID]))
        }
        @MainActor func invoke(_ name: String, _ params: Object, granted: Bool = true,
                    temporary: Bool = false) async throws -> (Object, ToolExecutionOutput) {
            var context = ToolContext(runID: runID, toolCallID: UUID().uuidString,
                                      allowedToolNames: StudioCoordinator.names,
                                      cancellation: CancellationToken(), conversationID: owner)
            context.frozenEffectiveCatalogNames = StudioCoordinator.names
            context.executionToolName = name
            if granted { context.approvalGrantID = UUID() }
            context.temporaryReadOnly = temporary
            var args: Object = ["projectID": originalID.uuidString]
            args.merge(params, uniquingKeysWith: { _, new in new })
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
            let data = try JSONSerialization.data(withJSONObject: args)
            try runner.validateArguments(data)
            let output = try await runner.execute(argumentsJSON: data, context: context)
            let object = try #require(JSONSerialization.jsonObject(with: Data(output.summary.utf8)) as? Object)
            return (object, output)
        }
        @MainActor func review(_ id: UUID, _ area: String) async throws -> String {
            let (result, _) = try await invoke("studio.review", ["projectID": id.uuidString, "area": area], granted: false)
            return try #require(result["revision"] as? String)
        }

        do {
            let r0 = try await review(originalID, "cad")
            // Grant and temporary-chat boundaries stay closed.
            do {
                _ = try await invoke("studio.copy", ["action": "create", "area": "cad", "expectedRevision": r0], granted: false)
                Issue.record("Copy bypassed approval grant")
            } catch { #expect(error.localizedDescription.contains("approval grant")) }
            do {
                _ = try await invoke("studio.copy", ["action": "create", "area": "cad", "expectedRevision": r0], temporary: true)
                Issue.record("Copy ran inside a temporary chat")
            } catch { #expect(error is FloeError) }

            // Create two independent copies from the same revision.
            let (copyAResult, _) = try await invoke("studio.copy", [
                "action": "create", "area": "cad", "expectedRevision": r0, "title": "副本 A",
            ])
            let recordA = try decodeToolValue(PersonalContentRecord.self, copyAResult["record"])
            createdIDs.append(recordA.id)
            let lineageA = try decodeToolValue(StudioCopyLineage.self, copyAResult["lineage"])
            #expect(recordA.id != originalID && lineageA.sourceProjectID == originalID)
            let baseID = try #require(lineageA.baseVersionID)
            #expect(lineageA.baseContentSHA256 == originalIdentity?.contentSHA256)
            let canEditA = try await app.studioCoordinator.access.get().canAccess(
                conversationID: owner, projectID: recordA.id, editing: true)
            #expect(canEditA)
            let originalAssistant = try await app.studioCoordinator.assistant(for: fixture.record)
            #expect(originalAssistant == owner, "Copy must not steal the original's assistant binding")

            let (copyBResult, _) = try await invoke("studio.copy", [
                "action": "create", "area": "cad", "expectedRevision": r0, "title": "副本 B",
            ])
            let recordB = try decodeToolValue(PersonalContentRecord.self, copyBResult["record"])
            createdIDs.append(recordB.id)
            let lineageB = try decodeToolValue(StudioCopyLineage.self, copyBResult["lineage"])
            #expect(lineageB.baseVersionID == baseID, "Sibling copies from the same saved state share one baseline")

            // Original cannot use copy-only derived sync.
            let rOriginal = try await review(originalID, "cad")
            await #expect(throws: StudioCopyError.self) {
                _ = try await invoke("studio.copy", [
                    "projectID": originalID.uuidString, "action": "sync", "area": "cam", "expectedRevision": rOriginal,
                ])
            }

            // Parallel edits on separate features merge cleanly into a new copy.
            let dirA = try await PersonalContentService.shared.library().resolve(recordA.id).url
            let dirB = try await PersonalContentService.shared.library().resolve(recordB.id).url
            let fixtureA = Fixture(record: recordA, directory: dirA,
                                   firstFeature: fixture.firstFeature, secondFeature: fixture.secondFeature)
            let fixtureB = Fixture(record: recordB, directory: dirB,
                                   firstFeature: fixture.firstFeature, secondFeature: fixture.secondFeature)
            try await editDistance(fixtureA, featureID: fixture.firstFeature, distance: 20)
            try await editDistance(fixtureB, featureID: fixture.secondFeature, distance: 30)
            let rA = try await review(recordA.id, "cad")
            let rB = try await review(recordB.id, "cad")
            let beforeMergeCount = try await PersonalContentService.shared.library().records().count
            let (mergedResult, _) = try await invoke("studio.merge", [
                "projectID": recordA.id.uuidString, "incomingProjectID": recordB.id.uuidString,
                "expectedRevision": rA, "incomingRevision": rB, "title": "合并副本",
            ])
            #expect(mergedResult["status"] as? String == "merged")
            let mergedRecord = try decodeToolValue(PersonalContentRecord.self, mergedResult["record"])
            createdIDs.append(mergedRecord.id)
            let measured_20249 = try await extrudeDistance(mergedRecord, featureID: fixture.firstFeature)
            #expect(measured_20249 == 20)
            let measured_20349 = try await extrudeDistance(mergedRecord, featureID: fixture.secondFeature)
            #expect(measured_20349 == 30)
            let measured_20450 = try await extrudeDistance(recordA, featureID: fixture.firstFeature)
            #expect(measured_20450 == 20)
            let measured_20545 = try await extrudeDistance(recordA, featureID: fixture.secondFeature)
            #expect(measured_20545 == 10)
            let measured_20641 = try await extrudeDistance(recordB, featureID: fixture.firstFeature)
            #expect(measured_20641 == 10)
            let measured_20736 = try await extrudeDistance(recordB, featureID: fixture.secondFeature)
            #expect(measured_20736 == 30)
            let measured_20832 = try await extrudeDistance(fixture.record, featureID: fixture.firstFeature)
            #expect(measured_20832 == 10)
            let measured_20934 = try await extrudeDistance(fixture.record, featureID: fixture.secondFeature)
            #expect(measured_20934 == 10)

            // Same-feature parallel edits produce a real conflict and create nothing.
            try await editDistance(fixtureA, featureID: fixture.firstFeature, distance: 22)
            try await editDistance(fixtureB, featureID: fixture.firstFeature, distance: 33)
            let rA2 = try await review(recordA.id, "cad")
            let rB2 = try await review(recordB.id, "cad")
            let countBeforeConflict = try await PersonalContentService.shared.library().records().count
            #expect(countBeforeConflict == beforeMergeCount + 1)
            let (conflictResult, _) = try await invoke("studio.merge", [
                "projectID": recordA.id.uuidString, "incomingProjectID": recordB.id.uuidString,
                "expectedRevision": rA2, "incomingRevision": rB2,
            ])
            #expect(conflictResult["status"] as? String == "conflicts")
            let conflictIDs = try #require(conflictResult["conflictIDs"] as? [String])
            let conflictKey = "feature:" + fixture.firstFeature.uuidString
            #expect(conflictIDs.contains(conflictKey))
            let countAfterConflict = try await PersonalContentService.shared.library().records().count
            #expect(countAfterConflict == countBeforeConflict, "Conflict preflight must not publish a partial copy")

            // Stale expectedRevision is refused.
            await #expect(throws: (any Error).self) {
                _ = try await invoke("studio.merge", [
                    "projectID": recordA.id.uuidString, "incomingProjectID": recordB.id.uuidString,
                    "expectedRevision": rA, "incomingRevision": rB2,
                    "resolutions": [conflictKey: "incoming"],
                ])
            }
            let (resolvedResult, _) = try await invoke("studio.merge", [
                "projectID": recordA.id.uuidString, "incomingProjectID": recordB.id.uuidString,
                "expectedRevision": rA2, "incomingRevision": rB2,
                "resolutions": [conflictKey: "incoming"], "title": "冲突已裁决副本",
            ])
            let resolvedRecord = try decodeToolValue(PersonalContentRecord.self, resolvedResult["record"])
            createdIDs.append(resolvedRecord.id)
            let measured_23261 = try await extrudeDistance(resolvedRecord, featureID: fixture.firstFeature)
            #expect(measured_23261 == 33)

            // Copy-only print sync regenerates slices after a geometry edit;
            // studio.repair keeps its original no-geometry-sync restriction.
            let fixtureA2 = Fixture(record: recordA, directory: fixtureA.directory,
                                    firstFeature: fixture.firstFeature, secondFeature: fixture.secondFeature)
            let docA = try await PersonalCADSessions.open(id: recordA.id, directory: fixtureA.directory)
            _ = try await CADPrintAttachment.open(document: docA, id: recordA.id,
                                                  directory: fixtureA.directory.appendingPathComponent("Printing"))
            // An initial attachment already represents the current geometry.
            // Change the source *after* linking to exercise a stale plate.
            docA.close()
            try await editDistance(fixtureA2, featureID: fixture.firstFeature, distance: 23)
            let rPrintBefore = try await review(recordA.id, "print")
            let (printReview, _) = try await invoke("studio.review", ["projectID": recordA.id.uuidString, "area": "print"], granted: false)
            #expect(printReview["blocked"] as? Bool == true)
            let printFindings = try #require(printReview["findings"] as? [Object])
            try #require(printFindings.contains { $0["code"] as? String == "sync" })
            let (repairedPrint, _) = try await invoke("studio.repair", [
                "projectID": recordA.id.uuidString, "area": "print", "expectedRevision": rPrintBefore,
            ])
            #expect(repairedPrint["blocked"] as? Bool == true, "studio.repair must not sync changed CAD geometry")
            #expect(repairedPrint["revision"] as? String == rPrintBefore)
            let (syncedPrint, _) = try await invoke("studio.copy", [
                "projectID": recordA.id.uuidString, "action": "sync", "area": "print", "expectedRevision": rPrintBefore,
            ])
            let syncReview = try #require(syncedPrint["review"] as? Object)
            #expect(syncReview["blocked"] as? Bool == false)
            let updated = try #require(syncReview["revision"] as? String)
            #expect(updated != rPrintBefore)
            let savedReview = try await review(recordA.id, "print")
            #expect(savedReview == updated)

            // Same-version formal delivery is reused and individual/report re-sent.
            let rDeliver = try await review(recordA.id, "cad")
            let (firstDelivery, firstOutput) = try await invoke("studio.deliver", [
                "projectID": recordA.id.uuidString, "area": "cad", "expectedRevision": rDeliver,
            ])
            let batchString = try #require(firstDelivery["batchID"] as? String)
            #expect(firstDelivery["reused"] as? Bool == false)
            #expect(firstOutput.outputFiles.count == 1)
            let (secondDelivery, _) = try await invoke("studio.deliver", [
                "projectID": recordA.id.uuidString, "area": "cad", "expectedRevision": rDeliver,
            ])
            #expect(secondDelivery["batchID"] as? String == batchString)
            #expect(secondDelivery["reused"] as? Bool == true)
            let (statusZip, zipOutput) = try await invoke("studio.deliveryStatus", [
                "projectID": recordA.id.uuidString, "batchID": batchString,
            ], granted: false)
            #expect(statusZip["zipAttached"] as? Bool == true)
            #expect((statusZip["publishedFile"] as? String)?.hasSuffix(".zip") == true)
            #expect(zipOutput.outputFiles.count == 1)
            let (statusReport, reportOutput) = try await invoke("studio.deliveryStatus", [
                "projectID": recordA.id.uuidString, "batchID": batchString, "fileName": "Report.pdf",
            ], granted: false)
            #expect(statusReport["publishedFile"] as? String == "Report.pdf")
            #expect(reportOutput.outputFiles.first?.displayName == "Report.pdf")

            // Stale delivery revision is blocked after a new edit.
            try await editDistance(fixtureA2, featureID: fixture.firstFeature, distance: 24)
            await #expect(throws: (any Error).self) {
                _ = try await invoke("studio.deliver", [
                    "projectID": recordA.id.uuidString, "area": "cad", "expectedRevision": rDeliver,
                ])
            }
            let afterOriginal = await FloeCADDocument.storedIdentity(at: originalCAD)
            #expect(afterOriginal?.contentSHA256 == originalIdentity?.contentSHA256)
            await cleanupAll()
        } catch {
            await cleanupAll()
            throw error
        }
    }

    @Test(.timeLimit(.minutes(2))) func pcbBlockedDraftIsRetainedAndCopyRestoresEmbeddedModels() async throws {
        let record = try await PersonalContentService.shared.create(kind: .electronics,
                                                                   title: "电源板副本 " + UUID().uuidString.prefix(6))
        let directory = try await PersonalContentService.shared.library().resolve(record.id).url
        var copied: PersonalContentRecord?
        do {
            let store = try EDAProjectStore(root: directory.appendingPathComponent("Electronics"), projectID: record.id)
            let saved = try await store.load()
            let fixtures = Studio435PCBTests()
            let model = fixtures.stepModel()
            let cacheRoot = try ElectronicsProjectSnapshot.cacheRoot()
            let cached = try #require(ElectronicsProjectSnapshot.cacheDestination(for: model.reference, root: cacheRoot))
            try #require(!FileManager.default.fileExists(atPath: cached.path))
            defer { try? FileManager.default.removeItem(at: cached) }
            var project = fixtures.productionProject(model: model.reference)
            project.id = record.id
            project.revision = saved.project.revision + 1
            project.components[0].reference = ""
            _ = try await store.save(project, expectedRevision: saved.project.revision, expectedDigest: saved.digest)
            try fixtures.writeImportedOriginal(project, assets: [model.asset], directory: directory)
            let beforeCopy = try await store.load()
            let sourceRequest = StudioDeliveryRequest(projectID: record.id, area: .pcb, boardID: project.boards[0].id)
            let sourceReview = try await StudioDeliveryCenter.shared.perform(.review, request: sourceRequest,
                expected: nil, record: record, directory: directory, fence: {})
            let outcome = try await StudioProjectCopyService.createCopy(from: record, directory: directory, area: .pcb,
                boardID: project.boards[0].id, expectedRevision: sourceReview.review.revision)
            copied = outcome.record
            let copyDir = try await PersonalContentService.shared.library().resolve(outcome.record.id).url
            let restoredStore = try EDAProjectStore(root: copyDir.appendingPathComponent("Electronics"),
                                                    projectID: outcome.record.id, readOnly: true)
            let restoredProject = try await restoredStore.load().project
            #expect(restoredProject.id == outcome.record.id)
            #expect(restoredProject.components.count == 1)
            #expect(ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: copyDir, projectID: outcome.record.id)
                    == .verified([model.asset]))
            #expect(try Data(contentsOf: cached) == model.data)
            // The missing component reference must keep this draft from production.
            let request = StudioDeliveryRequest(projectID: outcome.record.id, area: .pcb,
                                                boardID: restoredProject.boards.first?.id)
            let center = StudioDeliveryCenter.shared
            let reviewed = try await center.perform(.review, request: request, expected: nil,
                                                    record: outcome.record, directory: copyDir, fence: {})
            try #require(reviewed.review.blocked)
            do {
                let formal = try await center.perform(.deliver(draft: false), request: request,
                                                      expected: reviewed.review.revision,
                                                      record: outcome.record, directory: copyDir, fence: {})
                #expect(formal.batch == nil)
                let draft = try await center.perform(.deliver(draft: true), request: request,
                                                     expected: reviewed.review.revision,
                                                     record: outcome.record, directory: copyDir, fence: {})
                let batch = try #require(draft.batch)
                #expect(batch.draft && batch.review.blocked)
                try await batch.verifyAll()
                let kept = try await center.keepVersion(request: request, note: "阻断草稿",
                                                        record: outcome.record, directory: copyDir, fence: {})
                #expect(kept.pinned && kept.snapshot != nil)
                let replay = try await center.perform(.deliver(draft: true), request: request,
                    expected: reviewed.review.revision, record: outcome.record, directory: copyDir, fence: {})
                #expect(replay.batch?.id == batch.id)
                #expect(replay.batch?.members.contains { $0.kind == .archive } == true)
            }
            let originalSaved = try await store.load()
            #expect(originalSaved.digest == beforeCopy.digest)
            if let copied { await cleanup(copied) }
            await cleanup(record)
        } catch {
            if let copied { await cleanup(copied) }
            await cleanup(record)
            throw error
        }
    }
}
#endif
