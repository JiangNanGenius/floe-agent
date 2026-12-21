// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — Work assistant result action simplification and compact chrome.
//

#if canImport(UIKit)
import Foundation
import SwiftUI
import Testing
import FloeCore
@testable import FloeApp

@MainActor @Suite("Studio result presentation and compact assistant controls", .serialized)
struct StudioResultPresentationTests {
    private let workID = UUID()
    private let otherWorkID = UUID()

    private func work(_ id: UUID, kind: PersonalContentKind = .cad3D) -> PersonalContentRecord {
        PersonalContentRecord(
            id: id, kind: kind, title: "Bracket",
            createdAt: Date(timeIntervalSince1970: 1),
            modifiedAt: Date(timeIntervalSince1970: 2),
            lastOpenedAt: nil, folders: [], relativePath: "Bracket.floeproject")
    }

    private func decode(_ json: String) throws -> StudioToolResultView.Result {
        try JSONDecoder().decode(StudioToolResultView.Result.self, from: Data(json.utf8))
    }

    // MARK: - Same work inside the open editor

    @Test("Ordinary successful results in the open editor keep only their summary")
    func sameEditorWorkHidesDuplicateNavigationAndEmptyReview() {
        for chinese in [true, false] {
            let policy = StudioResultPresentation.make(
                workID: workID, editorWorkID: workID, workKind: .cad3D,
                hasOrigin: true, hasChangeFocus: true,
                hasBatchOutput: false, isDraft: false, hasFindings: false,
                chinese: chinese)
            #expect(policy.isCurrentEditorWork)
            #expect(!policy.showsOpenWork)
            #expect(!policy.showsOpenProject)
            #expect(!policy.showsMoreActions)
            #expect(!policy.hasPrimaryActions)
            #expect(!policy.showsDelivery)
            #expect(policy.deliveryTitle == nil)
            #expect(policy.openTitle == (chinese ? "查看修改" : "View changes"))
        }
    }

    @Test("Findings and delivery batches keep their matching actions inside the open editor")
    func sameEditorWorkKeepsSubstantiveDeliveryAndIssues() {
        let withIssues = StudioResultPresentation.make(
            workID: workID, editorWorkID: workID, workKind: .electronics,
            hasOrigin: true, hasChangeFocus: true,
            hasBatchOutput: false, isDraft: false, hasFindings: true, chinese: false)
        #expect(!withIssues.hasPrimaryActions)
        #expect(withIssues.showsDelivery)
        #expect(withIssues.deliveryTitle == "Review & deliver")

        let formalBatch = StudioResultPresentation.make(
            workID: workID, editorWorkID: workID, workKind: .cad3D,
            hasOrigin: false, hasChangeFocus: false,
            hasBatchOutput: true, isDraft: false, hasFindings: false, chinese: true)
        #expect(formalBatch.showsDelivery)
        #expect(formalBatch.deliveryTitle == "交付文件与报告")

        let draftBatch = StudioResultPresentation.make(
            workID: workID, editorWorkID: workID, workKind: .printing,
            hasOrigin: false, hasChangeFocus: false,
            hasBatchOutput: true, isDraft: true, hasFindings: true, chinese: true)
        #expect(draftBatch.showsDelivery)
        #expect(draftBatch.deliveryTitle == "查看草稿和报告")
    }

    // MARK: - Ordinary chat, standalone delivery assistant and other works

    @Test("Ordinary chat and standalone delivery assistants keep every action")
    func nilEditorWorkKeepsAllActions() {
        let chat = StudioResultPresentation.make(
            workID: workID, editorWorkID: nil, workKind: .cad3D,
            hasOrigin: true, hasChangeFocus: false,
            hasBatchOutput: false, isDraft: false, hasFindings: false, chinese: false)
        #expect(!chat.isCurrentEditorWork)
        #expect(chat.showsOpenWork)
        #expect(chat.openTitle == "Continue editing")
        #expect(chat.showsOpenProject)
        #expect(chat.showsMoreActions)
        #expect(chat.showsDelivery)
        #expect(chat.deliveryTitle == "Review & deliver")
    }

    @Test("An editor open on another work never suppresses this work's actions")
    func otherEditorWorkKeepsAllActions() {
        let other = StudioResultPresentation.make(
            workID: workID, editorWorkID: otherWorkID, workKind: .cad2D,
            hasOrigin: false, hasChangeFocus: true,
            hasBatchOutput: false, isDraft: false, hasFindings: false, chinese: true)
        #expect(!other.isCurrentEditorWork)
        #expect(other.showsOpenWork)
        #expect(other.openTitle == "查看修改")
        #expect(!other.showsOpenProject)
        #expect(other.showsMoreActions)
        #expect(other.showsDelivery)
        #expect(other.deliveryTitle == "检查与交付")
    }

    @Test("Canvas and document keep editing from chat without manufacturing actions")
    func nonDeliverableKindsStayMinimal() {
        for kind in [PersonalContentKind.meeting, .game, .canvas, .document] {
            let chat = StudioResultPresentation.make(
                workID: workID, editorWorkID: nil, workKind: kind,
                hasOrigin: true, hasChangeFocus: false,
                hasBatchOutput: true, isDraft: false, hasFindings: true, chinese: false)
            #expect(chat.showsOpenWork)
            let canEdit = kind == .canvas || kind == .document
            #expect(chat.openTitle == (canEdit ? "Continue editing" : "Open work"))
            #expect(chat.showsOpenProject == canEdit)
            #expect(chat.showsMoreActions == canEdit)
            let embedded = StudioResultPresentation.make(
                workID: workID, editorWorkID: workID, workKind: kind, hasOrigin: true,
                hasChangeFocus: true, hasBatchOutput: false, isDraft: false, hasFindings: false)
            #expect(!embedded.hasPrimaryActions)
            #expect(!embedded.showsDelivery)
            #expect(!chat.showsDelivery)
            #expect(chat.deliveryTitle == nil)
        }
    }

    // MARK: - Real tool JSON payloads

    @Test("Tool payloads derive substantive files, batch reports and findings from JSON")
    func decodesToolPayloadsIntoPresentation() throws {
        let plainEdit = try decode("""
        {"projectID":"\(workID.uuidString)","delivery":"space",
         "changeFocus":{"projectID":"\(workID.uuidString)","surface":"cad3D","changedCount":1,
                        "targets":[{"id":"\(UUID().uuidString)","role":"cadFeature","change":"changed"}]}}
        """)
        #expect(plainEdit.id == workID)
        #expect(!plainEdit.hasBatchOutput)
        #expect(plainEdit.review(for: work(workID)) == nil)
        let plainInEditor = plainEdit.presentation(
            workID: workID, work: work(workID), editorWorkID: workID, hasOrigin: true, chinese: false)
        #expect(!plainInEditor.hasPrimaryActions && !plainInEditor.showsDelivery)

        let cleanReview = try decode("""
        {"projectID":"\(workID.uuidString)","area":"cad","revision":"r1",
         "findings":[],"totalFindings":0}
        """)
        #expect(!cleanReview.hasBatchOutput)
        #expect(cleanReview.presentation(
            workID: workID, work: work(workID), editorWorkID: workID, hasOrigin: false, chinese: false
        ).showsDelivery == false)
        #expect(cleanReview.presentation(
            workID: workID, work: work(workID), editorWorkID: nil, hasOrigin: false, chinese: false
        ).deliveryTitle == "Review & deliver")

        let blockedReview = try decode("""
        {"projectID":"\(workID.uuidString)","area":"cad","revision":"r2","blocked":true,
         "findings":[{"code":"geometry.openSurface","severity":"blocker","area":"cad",
                      "zh":"开放曲面","en":"Open surface"}],
         "totalFindings":1}
        """)
        #expect(blockedReview.review(for: work(workID))?.blocked == true)
        let blockedInEditor = blockedReview.presentation(
            workID: workID, work: work(workID), editorWorkID: workID, hasOrigin: true, chinese: true)
        #expect(blockedInEditor.showsDelivery)
        #expect(blockedInEditor.deliveryTitle == "检查与交付")
        #expect(!blockedInEditor.hasPrimaryActions)
        // A finding for another area cannot trigger delivery on this work.
        #expect(blockedReview.review(for: work(workID, kind: .cad2D)) != nil)
        let mismatched = try decode("""
        {"projectID":"\(workID.uuidString)","area":"pcb","revision":"r2",
         "findings":[{"code":"drc","severity":"warning","area":"pcb","zh":"间距","en":"Clearance"}]}
        """)
        #expect(mismatched.review(for: work(workID, kind: .cad3D)) == nil)

        let delivered = try decode("""
        {"projectID":"\(workID.uuidString)","area":"cad","revision":"r3","findings":[],
         "batchID":"\(UUID().uuidString)","draft":false,"fileCount":3,"publishedFile":"Bracket.zip"}
        """)
        #expect(delivered.hasBatchOutput)
        let deliveredInEditor = delivered.presentation(
            workID: workID, work: work(workID), editorWorkID: workID, hasOrigin: false, chinese: false)
        #expect(deliveredInEditor.showsDelivery)
        #expect(deliveredInEditor.deliveryTitle == "Files & report")

        // Legacy payloads without batchID still expose published file output.
        let legacyFile = try decode("""
        {"projectID":"\(workID.uuidString)","area":"print","revision":"r4",
         "fileCount":2,"publishedFile":"plate.3mf","draft":true}
        """)
        #expect(legacyFile.batchID == nil && legacyFile.hasBatchOutput)
        #expect(legacyFile.presentation(
            workID: workID, work: work(workID, kind: .printing), editorWorkID: workID,
            hasOrigin: false, chinese: false).deliveryTitle == "Drafts & report")
    }

    // MARK: - Environment identity and compact control metrics

    @Test("Editor work identity defaults to nil and compact controls keep 30–34 / 44 / 16–18 metrics")
    func environmentDefaultAndCompactMetrics() {
        var values = EnvironmentValues()
        #expect(values.studioEditorWorkID == nil)
        values.studioEditorWorkID = workID
        #expect(values.studioEditorWorkID == workID)

        #expect((30...34).contains(StudioCompactControlMetrics.visualSize))
        #expect(StudioCompactControlMetrics.touchTarget == 44)
        #expect((16...18).contains(StudioCompactControlMetrics.iconSize))
    }
}
#endif
