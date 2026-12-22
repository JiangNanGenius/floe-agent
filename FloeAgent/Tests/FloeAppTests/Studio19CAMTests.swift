// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeManufacturingCore
@testable import FloeManufacturingUI
@testable import FloeApp

/// Behavioral coverage for Studio 19 CAM templates, diff review, geometry and
/// toolpath validity, batch edits, reorder invalidation and report export.
/// Uses the real native engine and verified archives; no device control.
@MainActor @Suite("Studio 19 CAM workbench review and templates", .serialized)
struct Studio19CAMTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("studio19-cam-\(UUID().uuidString)", isDirectory: true)
    }
    private func expectStale(_ body: () throws -> Void) {
        do { try body(); Issue.record("A stale CAM revision was accepted") }
        catch ManufacturingError.stale { }
        catch { Issue.record("Expected ManufacturingError.stale, got \(error)") }
    }
    private func expectInvalid(_ body: () throws -> Void) {
        do { try body(); Issue.record("An invalid CAM edit was accepted") }
        catch ManufacturingError.invalid { }
        catch { Issue.record("Expected ManufacturingError.invalid, got \(error)") }
    }

    @Test func nonEmptyProjectBatchEditedReorderedRecalculatedAndReopened() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let block = ManufacturingStudy.featureCAM()
        let model = ManufacturingModel(directory: root, initialStudy: block)
        let first = try await model.calculateAndWait()
        #expect(model.artifact != nil && model.lastSavedStudy == block)
        #expect(first.result.camReport?.map(\.operationID) == ["face-1", "pocket-1", "holes-1"])
        #expect(try model.camReviewReport().diff.isEmpty)

        let epoch = try model.study.fingerprint()
        var edit = CAMBatchEdit()
        edit.clearanceMM = 4.5
        edit.feedScale = 1.2
        edit.spindleRPM = 2400
        let batch = try model.applyCAMBatchEdit(edit, operationIDs: ["face-1", "pocket-1"], expectedFingerprint: epoch)
        #expect(batch.changedOperationIDs == ["face-1", "pocket-1"])
        #expect(batch.skipped == ["端面"], "face-1 has no live-tool spindle schedule and must be reported as skipped")
        let pocket = try #require(model.study.cam?.operations.first { $0.id == "pocket-1" })
        #expect(pocket.clearanceMM == 4.5 && pocket.cutting?.toolSpindleRPM == 2400)
        #expect(try #require(pocket.cutting?.feedPerToothMM) == 0.03)
        #expect(try pocket.effectiveFeed(tool: model.study.cam!.tools[0]) == 288)
        #expect(model.artifact == nil && model.state == .prepared, "Batch edit must synchronously invalidate the old result")
        #expect(model.lastSavedStudy == block, "Saved baseline stays available for diffing after edits")

        let reordered = try model.reorderCAMOperations(from: IndexSet(integer: 2), to: 0, expectedFingerprint: model.study.fingerprint())
        #expect(reordered)
        #expect(model.study.cam?.operations.map(\.id) == ["holes-1", "face-1", "pocket-1"])
        let draftReview = try model.camReviewReport()
        #expect(draftReview.diff.orderChanged)
        #expect(draftReview.diff.operationDiffs.first { $0.operationID == "holes-1" }?.kind == .reordered)
        #expect(draftReview.diff.operationDiffs.first { $0.operationID == "holes-1" }?.baselineIndex == 2)
        #expect(draftReview.diff.operationDiffs.first { $0.operationID == "holes-1" }?.currentIndex == 0)
        #expect(try !model.moveCAMOperation(id: "holes-1", by: -1, expectedFingerprint: model.study.fingerprint()), "Moving the first row up is a no-op")

        let second = try await model.calculateAndWait()
        #expect(second.result.camReport?.map(\.operationID) == ["holes-1", "face-1", "pocket-1"])
        #expect(second.inputSHA256 == (try model.study.fingerprint()))
        let archiveURL = try model.exportResult()
        let archiveBytes = try Data(contentsOf: archiveURL)

        let reopened = ManufacturingModel(directory: root)
        #expect(reopened.study == model.study)
        #expect(reopened.artifact?.inputSHA256 == second.inputSHA256)
        #expect(try reopened.camReviewReport().diff.isEmpty)
        #expect(try Data(contentsOf: archiveURL) == archiveBytes)

        // Editing the cold-reopened project invalidates live outputs while the
        // last verified archive remains intact until an explicit recalculation.
        let reopenedEpoch = try reopened.study.fingerprint()
        _ = try reopened.moveCAMOperation(id: "pocket-1", by: -1, expectedFingerprint: reopenedEpoch)
        #expect(reopened.artifact == nil && reopened.state == .prepared)
        #expect(try reopened.camReviewReport().diff.orderChanged)
        #expect(try Data(contentsOf: archiveURL) == archiveBytes)
        let coldDraft = ManufacturingModel(directory: root)
        #expect(coldDraft.study == reopened.study && coldDraft.artifact == nil)
        #expect(coldDraft.lastSavedStudy?.cam?.operations.map(\.id) == ["holes-1", "face-1", "pocket-1"])
    }

    @Test func staleRevisionsAndCADSyncGateFenceMutationsWithoutBlockingReview() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = ManufacturingModel(directory: root, initialStudy: .featureCAM())
        let artifact = try await model.calculateAndWait()
        let archive = try Data(contentsOf: model.archiveURL)
        let staleEpoch = try model.study.fingerprint()
        var renamed = model.study; renamed.name = "Newer owner revision"
        try model.replaceStudy(renamed, expectedFingerprint: staleEpoch)
        let committed = try Data(contentsOf: root.appendingPathComponent("draft.json"))

        expectStale { _ = try model.applyCAMBatchEdit(CAMBatchEdit(depthMM: 2), operationIDs: ["face-1"], expectedFingerprint: staleEpoch) }
        expectStale { _ = try model.reorderCAMOperations(from: IndexSet(integer: 0), to: 2, expectedFingerprint: staleEpoch) }
        expectStale { _ = try model.moveCAMOperation(id: "face-1", by: 1, expectedFingerprint: staleEpoch) }
        expectStale { _ = try model.applyCAMTemplate(CAMOperationTemplate.builtIns[0], toolID: "mill-4", expectedFingerprint: staleEpoch) }
        #expect(try Data(contentsOf: root.appendingPathComponent("draft.json")) == committed)

        // Simulate an external CAD geometry update: toolpath exports stay
        // fenced, while review and its report explicitly expose the stale state.
        model.isLiveSourceCurrent = { false }
        #expect(model.requiresSourceUpdate)
        let review = try model.camReviewReport()
        #expect(review.sourceNeedsUpdate && !review.validity.hasCurrentArtifact)
        #expect(review.validity.findings.contains { $0.code == "staleArtifact" && $0.severity == .error })
        let reportURL = try model.exportCAMReviewReport(format: .markdown)
        #expect(try String(contentsOf: reportURL, encoding: .utf8).contains("需要同步 CAD 模型"))
        #expect(throws: ManufacturingError.self) { _ = try model.export(stl: false) }
        await #expect(throws: ManufacturingError.self) { _ = try await model.exportGCode() }
        #expect(try Data(contentsOf: model.archiveURL) == archive)
        _ = artifact
    }

    @Test func comparisonCapturesFieldToolOrderSetupAndExtensionParameterChanges() throws {
        let baseline = ManufacturingStudy.featureCAM()
        var current = baseline
        current.name = "Edited mounting plate"
        current.fixtures[0].minMM[2] = -5
        current.cam?.tools[0].name = "Ø4 finishing end mill"
        current.cam?.tools[0].flutes = 5
        current.cam?.operations[1].depthMM = 2.75
        current.cam?.operations[1].frame.originMM = [0, 0, 6.5]
        current.cam?.operations.remove(at: 2)
        var added = ManufacturingCAM.Operation(id: "contour-new", name: "外轮廓", strategy: "contour", toolID: "mill-4")
        added.contourUVMM = [[-8, -6], [8, -6], [8, 6], [-8, 6]]
        added.parameters = .init()
        added.parameters?.set("vendor.operation.future", .string("kept"))
        current.cam?.operations.append(added)

        let diff = try CAMStudyDiff.compare(baseline: baseline, current: current)
        #expect(diff.hasBaseline && !diff.isEmpty)
        #expect(diff.setupChanges.contains { $0.path == "name" && $0.before == "多工序方料" && $0.after == "Edited mounting plate" })
        #expect(diff.setupChanges.contains { $0.path.hasPrefix("fixtures") })
        let tool = try #require(diff.toolDiffs.first { $0.toolID == "mill-4" })
        #expect(tool.kind == .modified)
        #expect(tool.changes.contains { $0.path == "name" && $0.after == "Ø4 finishing end mill" })
        #expect(tool.changes.contains { $0.path == "flutes" && $0.before == "4" && $0.after == "5" })
        let pocket = try #require(diff.operationDiffs.first { $0.operationID == "pocket-1" })
        #expect(pocket.kind == .modified)
        #expect(pocket.changes.contains { $0.path == "depthMM" && $0.before == "2" && $0.after == "2.75" })
        #expect(pocket.changes.contains { $0.path == "frame.originMM" && $0.before == "[0, 0, 7]" && $0.after == "[0, 0, 6.5]" })
        #expect(diff.operationDiffs.first { $0.operationID == "holes-1" }?.kind == .removed)
        #expect(diff.operationDiffs.first { $0.operationID == "contour-new" }?.kind == .added)

        var vendorOnly = baseline
        vendorOnly.cam?.operations[0].parameters = .init()
        vendorOnly.cam?.operations[0].parameters?.set("vendor.operation.note", .string("second"))
        var withVendor = baseline
        withVendor.cam?.operations[0].parameters = .init()
        withVendor.cam?.operations[0].parameters?.set("vendor.operation.note", .string("first"))
        let parameterDiff = try CAMStudyDiff.compare(baseline: withVendor, current: vendorOnly)
        #expect(parameterDiff.operationDiffs.first?.changes.contains { $0.path == "parameters.vendor.operation.note" } == true)
    }

    @Test func staticGeometryAndActualComputedToolpathChecksFindRealDefects() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let valid = ManufacturingStudy.featureCAM()
        let model = ManufacturingModel(directory: root, initialStudy: valid)
        let artifact = try await model.calculateAndWait()
        let clean = try CAMGeometryValidityReport.evaluate(study: valid, artifact: artifact)
        #expect(clean.hasCurrentArtifact && clean.checkedOperationCount == 3 && clean.checkedPathCount > 0)
        #expect(!clean.hasErrors && !clean.hasWarnings, "Unexpected findings on valid featureCAM: \(clean.findings)")

        var edited = valid
        edited.cam?.operations[0].depthMM = 20 // beyond 12 mm flute
        edited.cam?.operations[0].stepOverMM = 6 // beyond Ø4 cutter
        edited.cam?.operations[1].radiusMM = 1.5 // smaller than Ø4 cutter radius
        edited.cam?.operations[2].holesUVMM = [[50, 0]] // outside 20x16 stock
        let staticReport = try CAMGeometryValidityReport.evaluate(study: edited, artifact: artifact)
        #expect(!staticReport.hasCurrentArtifact)
        let codes = Set(staticReport.findings.map(\.code))
        #expect(codes.contains("depthExceedsFlute"))
        #expect(codes.contains("stepOverExceedsDiameter"))
        #expect(codes.contains("pocketSmallerThanTool"))
        #expect(codes.contains("holeOutsideStock"))
        #expect(codes.contains("staleArtifact"))

        var shortDrill = valid
        shortDrill.cam?.tools[1].cuttingLengthMM = 2
        let drillReport = try CAMGeometryValidityReport.evaluate(study: shortDrill)
        #expect(drillReport.findings.contains { $0.code == "drillTipExceedsFlute" && $0.severity == .error })

        var noMesh = valid
        noMesh.cam?.operations = [ManufacturingCAM.Operation(id: "surf", name: "曲面", strategy: "surfaceRaster", toolID: "mill-4")]
        let meshReport = try CAMGeometryValidityReport.evaluate(study: noMesh)
        #expect(meshReport.findings.contains { $0.code == "missingReferenceMesh" && $0.severity == .error })

        // Real native sampling catches a sub-millimetre fixture contact that
        // misses every exported path endpoint.
        var collisionStudy = ManufacturingStudy.featureCAM()
        var tiny = ManufacturingCAM.Tool.researchExample(id: "tiny-flat")
        tiny.diameterMM = 0.04; tiny.cuttingLengthMM = 1.5
        var op = ManufacturingCAM.Operation(id: "mid-contact", name: "Midpoint contact", strategy: "face", toolID: tiny.id)
        op.frame.originMM = [0, 0, 8]; op.minUVMM = [-1, 0]; op.maxUVMM = [1, 0.1]
        op.stepOverMM = 0.1; op.depthMM = 1
        collisionStudy.cam = .init(tools: [tiny], operations: [op])
        collisionStudy.fixtures = [.init(id: "between-endpoints", minMM: [0.098, -0.002, 7.2], maxMM: [0.102, 0.002, 7.3])]
        let collisionArtifact = try NativeManufacturingEngine().compute(collisionStudy, control: .init())
        let collisionReview = try CAMGeometryValidityReport.evaluate(study: collisionStudy, artifact: collisionArtifact)
        #expect(collisionReview.hasCurrentArtifact)
        #expect(collisionReview.findings.contains { $0.code == "collisionIntersecting" && $0.severity == .error })
    }

    @Test func templatesPersistAcrossProjectsInstantiateReplaceAndRefuseIncompatibleTools() throws {
        let rootA = scratch(), rootB = scratch()
        defer { try? FileManager.default.removeItem(at: rootA); try? FileManager.default.removeItem(at: rootB) }
        let projectA = ManufacturingModel(directory: rootA, initialStudy: .featureCAM())
        let source = try #require(projectA.study.cam?.operations.first { $0.id == "pocket-1" })
        let mill = try #require(projectA.study.cam?.tools.first { $0.id == "mill-4" })
        let template = CAMOperationTemplate(name: "Ø4 圆形型腔粗铣", notes: "分层 1 mm，留侧壁余量",
                                            operation: source, tool: mill, now: Date(timeIntervalSince1970: 1_760_000_000))
        try projectA.saveCAMTemplate(template)
        #expect(FileManager.default.fileExists(atPath: CAMOperationTemplateLibrary.fileURL(in: rootA).path))
        #expect(try projectA.loadCAMTemplates().templates.map(\.id) == [template.id])

        // A separate project loads the shared template file and binds its own tool.
        var studyB = ManufacturingStudy.featureCAM()
        studyB.cam?.tools[0].name = "Project B end mill"
        studyB.cam?.operations = []
        let projectB = ManufacturingModel(directory: rootB, initialStudy: studyB)
        var library = try projectB.loadCAMTemplates()
        #expect(library.templates.isEmpty)
        library = try projectB.saveCAMTemplate(template)
        #expect(library.templates.count == 1)
        let beforeCount = projectB.study.cam?.operations.count ?? 0
        let insertedID = try projectB.applyCAMTemplate(template, toolID: "mill-4", expectedFingerprint: projectB.study.fingerprint())
        #expect(!insertedID.isEmpty && insertedID != source.id)
        #expect(projectB.study.cam?.operations.count == beforeCount + 1)
        let instantiated = try #require(projectB.study.cam?.operations.last)
        #expect(instantiated.name == template.name && instantiated.toolID == "mill-4")
        #expect(instantiated.depthMM == source.depthMM && instantiated.stepDownMM == source.stepDownMM)
        #expect(instantiated.cutting == source.cutting)
        #expect(instantiated.frame == .init(originMM: [0, 0, 8]), "Template must adopt the target stock/machine surface frame")

        // Replace in place preserves sequence position with a fresh identity.
        let firstID = try #require(projectB.study.cam?.operations.first?.id)
        let replacement = try #require(CAMOperationTemplate.builtIns.first { $0.strategy == "drill" })
        try projectB.applyCAMTemplate(replacement, toolID: "drill-2", replacingOperationID: firstID, expectedFingerprint: projectB.study.fingerprint())
        #expect(projectB.study.cam?.operations.count == beforeCount + 1)
        #expect(projectB.study.cam?.operations.first?.id != firstID)
        #expect(projectB.study.cam?.operations.first?.strategy == "drill")
        #expect(projectB.study.cam?.operations.first?.holesUVMM == [[0, 0]])

        let snapshot = projectB.study
        let epoch = try projectB.study.fingerprint()
        expectInvalid { _ = try projectB.applyCAMTemplate(template, toolID: "drill-2", expectedFingerprint: epoch) }
        var fiveAxis = template
        fiveAxis.operation.acSeed = [0, 0, 50, 0, 0]
        fiveAxis.requiresGaugeLength = true
        expectInvalid { _ = try projectB.applyCAMTemplate(fiveAxis, toolID: "mill-4", expectedFingerprint: epoch) }
        expectInvalid { _ = try CAMBatchEdit(toolID: "drill-2").apply(to: projectB.study, operationIDs: [insertedID]) }
        expectInvalid { _ = try CAMBatchEdit(feedScale: .nan).apply(to: projectB.study, operationIDs: [insertedID]) }
        #expect(projectB.study == snapshot, "Rejected template and batch edits must leave the project untouched")

        // A tampered library never silently resets to an empty list.
        let file = CAMOperationTemplateLibrary.fileURL(in: rootB)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var rows = try #require(object["templates"] as? [[String: Any]])
        rows.append(rows[0])
        object["templates"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        #expect(throws: ManufacturingError.self) { _ = try projectB.loadCAMTemplates() }
    }

    @Test func reviewReportExportsVerifiedMarkdownAndJSONAndPreservesPriorFileOnFailure() async throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = ManufacturingModel(directory: root, initialStudy: .featureCAM())
        _ = try await model.calculateAndWait()
        var edited = model.study
        edited.cam?.operations[0].depthMM = 0.75
        try model.replaceStudy(edited, expectedFingerprint: model.study.fingerprint())
        let stamp = Date(timeIntervalSince1970: 1_765_000_000)
        let report = try model.camReviewReport(generatedAt: stamp)
        #expect(report.scope == "preview-review-export-only")
        #expect(report.reportDigest == ManufacturingStudy.digest(try report.payloadEncoded()))
        let decoded = try JSONDecoder().decode(CAMReviewReport.self, from: report.encoded())
        #expect(decoded == report)

        let mdURL = try model.exportCAMReviewReport(format: .markdown, generatedAt: stamp)
        let md = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(md.contains("## 1. 差异对比") || md.contains("## 1. Operation comparison"))
        #expect(md.contains("depthMM") && md.contains("0.75") && md.contains(report.reportDigest))

        let jsonURL = try model.exportCAMReviewReport(format: .json, generatedAt: stamp)
        let exported = try JSONDecoder().decode(CAMReviewReport.self, from: Data(contentsOf: jsonURL))
        #expect(exported == report)
        #expect(exported.diff.operationDiffs.first?.operationID == "face-1")

        // Tampered payload digest is detectable by recomputing canonical bytes.
        var tampered = exported; tampered.studyName = "forged"
        #expect(ManufacturingStudy.digest(try tampered.payloadEncoded()) != tampered.reportDigest)

        // Storage lease failure leaves the previously verified report untouched.
        let prior = try Data(contentsOf: mdURL)
        model.storageLeaseProvider = { throw ManufacturingError.stale }
        #expect(throws: ManufacturingError.self) { _ = try model.exportCAMReviewReport(format: .markdown) }
        #expect(try Data(contentsOf: mdURL) == prior)

        // Removing CAM from a previously computed project still produces a
        // truthful review: empty current operations and every old op removed.
        model.storageLeaseProvider = nil
        var plain = ManufacturingStudy.shaft()
        plain.cam = nil
        try model.replaceStudy(plain, expectedFingerprint: model.study.fingerprint())
        let empty = try model.camReviewReport()
        #expect(empty.operations.isEmpty && empty.diff.hasBaseline)
        #expect(empty.diff.operationDiffs.count == 3 && empty.diff.operationDiffs.allSatisfy { $0.kind == .removed })
        #expect(empty.validity.findings.contains { $0.code == "staleArtifact" })
    }

    @Test func camSequencePatchListsSelectableRowsInMachiningOrder() throws {
        var study = ManufacturingStudy.featureCAM()
        study.cam?.operations[1].enabled = false
        let rows = StudioCAMSequencePatch.summary(study)
        #expect(rows.count == 3)
        #expect(rows.map { $0["id"] as? String } == ["face-1", "pocket-1", "holes-1"])
        #expect(rows.map { $0["order"] as? Int } == [1, 2, 3])
        #expect(rows.map { $0["name"] as? String } == ["端面", "圆形型腔", "停留双孔"])
        #expect(rows.map { $0["toolID"] as? String } == ["mill-4", "mill-4", "drill-2"])
        #expect(rows.map { $0["toolName"] as? String } == ["Ø4 end mill", "Ø4 end mill", "Ø2 drill"])
        #expect(rows.map { $0["enabled"] as? Bool } == [true, false, true])

        var plain = ManufacturingStudy.shaft()
        plain.cam = nil
        #expect(StudioCAMSequencePatch.summary(plain).isEmpty)
    }

    @Test func camSequencePatchMovesDuplicatesAndRenamesAgainstTheRealDraft() throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = ManufacturingModel(directory: root, initialStudy: .featureCAM())
        try model.saveDraft()
        let draftURL = root.appendingPathComponent("draft.json")
        let committed = try Data(contentsOf: draftURL)

        // A batch move keeps the selection's internal order as one block.
        let epoch = try model.study.fingerprint()
        let moved = try StudioCAMSequencePatch.applying(
            Data(#"{"sequenceAction":"moveLater","operationIDs":["face-1","pocket-1"]}"#.utf8), to: model.study)
        #expect(moved.cam?.operations.map(\.id) == ["holes-1", "face-1", "pocket-1"])
        #expect(try moved.fingerprint() != epoch)
        try model.replaceStudy(moved, expectedFingerprint: epoch)
        #expect(try Data(contentsOf: draftURL) != committed)

        // Duplication lands adjacent with a fresh identity and the stored
        // configuration carried over verbatim, then reopens from the draft.
        let epoch2 = try model.study.fingerprint()
        let duplicated = try StudioCAMSequencePatch.applying(
            Data(#"{"sequenceAction":"duplicate","operationIDs":["holes-1"]}"#.utf8), to: model.study)
        #expect(duplicated.cam?.operations.count == 4)
        #expect(duplicated.cam?.operations.map(\.name) == ["停留双孔", "停留双孔", "端面", "圆形型腔"])
        #expect(duplicated.cam?.operations[0].id == "holes-1" && duplicated.cam?.operations[2].id == "face-1")
        let inserted = try #require(duplicated.cam?.operations[1])
        #expect(inserted.id != "holes-1", "The copy receives a fresh identity")
        #expect(inserted.holesUVMM == [[5, -4], [5, 4]] && inserted.toolID == "drill-2")
        try model.replaceStudy(duplicated, expectedFingerprint: epoch2)

        // Rename is exact, single-target, and leaves every other field alone.
        let epoch3 = try model.study.fingerprint()
        let copyID = try #require(duplicated.cam?.operations[1].id)
        let renamed = try StudioCAMSequencePatch.applying(
            Data(#"{"sequenceAction":"rename","operationIDs":["\#(copyID)"],"name":"精修双孔"}"#.utf8), to: model.study)
        #expect(renamed.cam?.operations[1].name == "精修双孔" && renamed.cam?.operations[1].id == copyID)
        var untouched = renamed
        untouched.cam?.operations[1].name = "停留双孔"
        #expect(untouched == model.study, "Rename must change only the operation name")
        try model.replaceStudy(renamed, expectedFingerprint: epoch3)

        let reopened = ManufacturingModel(directory: root)
        #expect(reopened.study == model.study)
        #expect(reopened.study.cam?.operations.map(\.name) == ["停留双孔", "精修双孔", "端面", "圆形型腔"])
    }

    @Test func camSequencePatchRefusesMalformedStaleAndOverBudgetRequestsWithoutWritingBack() throws {
        let root = scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let model = ManufacturingModel(directory: root, initialStudy: .featureCAM())
        try model.saveDraft()
        let draftURL = root.appendingPathComponent("draft.json")
        let committed = try Data(contentsOf: draftURL)
        let study = model.study
        let epoch = try study.fingerprint()

        func expectRefused(_ json: String) throws {
            expectInvalid { _ = try StudioCAMSequencePatch.applying(Data(json.utf8), to: study) }
            #expect(try study.fingerprint() == epoch, "A refused request must leave the study unchanged")
            #expect(try Data(contentsOf: draftURL) == committed, "A refused request must not write back to the draft")
        }

        try expectRefused("[\"face-1\"]")
        try expectRefused(#"{"sequenceAction":"moveLater","operationIDs":["face-1"],"extra":true}"#)
        try expectRefused(#"{"sequenceAction":"delete","operationIDs":["face-1"]}"#)
        try expectRefused(#"{"sequenceAction":"moveLater","operationIDs":"face-1"}"#)
        try expectRefused(#"{"sequenceAction":"moveLater","operationIDs":[]}"#)
        try expectRefused(#"{"sequenceAction":"moveLater","operationIDs":["face-1","pocket-1","face-1"]}"#)
        try expectRefused(#"{"sequenceAction":"moveLater","operationIDs":["face-1"],"name":"nope"}"#)
        try expectRefused(#"{"sequenceAction":"rename","operationIDs":["face-1","pocket-1"],"name":"nope"}"#)
        try expectRefused(#"{"sequenceAction":"rename","operationIDs":["face-1"]}"#)
        try expectRefused(#"{"sequenceAction":"rename","operationIDs":["face-1"],"name":"   "}"#)
        try expectRefused("{\"sequenceAction\":\"rename\",\"operationIDs\":[\"face-1\"],\"name\":\""
                          + String(repeating: "x", count: 600) + "\"}")
        try expectRefused(#"{"sequenceAction":"duplicate","operationIDs":["face-1","missing"]}"#)

        // Boundary moves are no-ops rather than errors and stay unpersisted.
        let boundary = try StudioCAMSequencePatch.applying(
            Data(#"{"sequenceAction":"moveEarlier","operationIDs":["face-1"]}"#.utf8), to: study)
        #expect(boundary == study)
        #expect(try Data(contentsOf: draftURL) == committed)

        // The twelve-operation budget refuses an otherwise valid duplicate.
        var full = study
        let originalIDs = try #require(full.cam?.operations.map(\.id))
        try #require(!originalIDs.isEmpty)
        for index in originalIDs.count..<12 {
            let id = originalIDs[index % originalIDs.count]
            full = try CAMSequenceEdit.duplicating(full, operationIDs: [id]).study
        }
        #expect(full.cam?.operations.count == 12)
        expectInvalid { _ = try StudioCAMSequencePatch.applying(
            Data(#"{"sequenceAction":"duplicate","operationIDs":["face-1"]}"#.utf8), to: full) }
        let lastID = try #require(full.cam?.operations.last?.id)
        let fullBoundary = try StudioCAMSequencePatch.applying(
            Data(#"{"sequenceAction":"moveLater","operationIDs":["\#(lastID)"]}"#.utf8), to: full)
        #expect(fullBoundary == full, "Moving the last row down is a no-op even at the budget")
    }
}
#endif
