// SPDX-License-Identifier: MPL-2.0
import XCTest
@testable import FloeInteriorCore

final class CabinetCoreTests: XCTestCase {
    func testBookcaseTakeoffAfterSpacingOneBayKeepsAllPartsAndDimensions() throws {
        let initial = try InteriorResearchSamples.cabinet().applying(.bookcase)
        let recipe = try initial.spacingShelves(minimumClearHeightMM: 350, in: initial.bays[1].id)
        XCTAssertEqual(try recipe.shelfSpacing(minimumClearHeightMM: 350, in: initial.bays[1].id).clearHeightMM, 378.4, accuracy: 1e-8)
        let assembly = try CabinetBuilder.build(recipe)
        let groups = assembly.designPanelGroups
        XCTAssertEqual(groups.map(\.panel.role), [.leftSide, .rightSide, .bottom, .top, .back, .partition, .shelf])
        XCTAssertEqual(groups.map(\.quantity), [1, 1, 1, 1, 1, 2, 14])
        XCTAssertEqual(groups.reduce(0) { $0 + $1.quantity }, assembly.panels.count)
        XCTAssertEqual(groups.reduce(0) { $0 + $1.faceAreaM2 }, assembly.designFaceAreaM2, accuracy: 1e-8)
        XCTAssertEqual(groups.last?.panel.faceDimensionsMM, [376, 291])
        XCTAssertEqual(groups[4].panel.material.thicknessMM, 9)
        XCTAssertEqual(groups.last?.panel.material.thicknessMM, 18)
        XCTAssertFalse(assembly.manufacturingVerified)
    }

    func testTakeoffSeparatesDoorsAndDoesNotGroupRoundedSizesOrMaterialRevisions() throws {
        var assembly = try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        XCTAssertEqual(assembly.designPanelGroups.first { $0.panel.role == .front }?.quantity, 3)
        let shelves = assembly.panels.indices.filter { assembly.panels[$0].role == .shelf }
        assembly.panels[shelves[0]].material.version = "2"
        assembly.panels[shelves[1]].sizeMM.x += 0.0001
        let groups = assembly.designPanelGroups.filter { $0.panel.role == .shelf }
        XCTAssertEqual(groups.map(\.quantity), [1, 1, 7])
        XCTAssertEqual(Set(groups.map(\.id)).count, 3)
        XCTAssertThrowsError(try assembly.validateGeneratedSnapshot())
    }

    func testMinimumHeightMatchesGeneratedOpeningsAndUsesActualThickness() throws {
        var recipe = InteriorResearchSamples.cabinet()
        let bay = recipe.bays[1]
        let preview = try recipe.shelfSpacing(minimumClearHeightMM: 379, in: bay.id)
        XCTAssertEqual(preview.shelves, 5)
        XCTAssertEqual(preview.clearHeightMM, 379)
        XCTAssertEqual(try recipe.shelfSpacing(minimumClearHeightMM: Double(379).nextUp, in: bay.id).shelves, 4)
        let next = try recipe.spacingShelves(minimumClearHeightMM: 379, in: bay.id)
        XCTAssertEqual(next.bays[0], recipe.bays[0])
        XCTAssertEqual(next.bays[2], recipe.bays[2])
        XCTAssertEqual(Array(next.bays[1].shelfIDs.prefix(3)), bay.shelfIDs)
        XCTAssertEqual(next.fronts, recipe.fronts)
        let sheet = try CabinetSheetPlanner.make(CabinetBuilder.build(next))
        let key = "/opening/" + bay.id.uuidString.lowercased() + "/"
        let gaps = sheet.dimensions.filter { $0.role == "opening-clear-height" && $0.id.contains(key) }
        XCTAssertEqual(gaps.count, 6)
        for gap in gaps { XCTAssertEqual(gap.valueMM, preview.clearHeightMM, accuracy: 1e-8) }
        recipe.carcassMaterial.thicknessMM = 20
        XCTAssertEqual(try recipe.shelfSpacing(minimumClearHeightMM: 379, in: bay.id).shelves, 4)
    }

    func testWholeCabinetSpacingPreservesSurvivingPanelsAndRoundTrips() throws {
        let recipe = try InteriorResearchSamples.cabinet().applying(.wardrobe)
        let next = try recipe.spacingShelves(minimumClearHeightMM: 700, in: nil)
        XCTAssertEqual(next.bays.map(\.id), recipe.bays.map(\.id))
        XCTAssertEqual(next.bays.map { $0.shelfIDs.count }, [2, 2, 2])
        XCTAssertEqual(next.bays[1].shelfIDs, Array(recipe.bays[1].shelfIDs.prefix(2)))
        XCTAssertFalse(next.preservesPanelLayout(of: recipe))
        XCTAssertEqual(try next.spacingShelves(minimumClearHeightMM: 700, in: nil), next)
        let decoded = try JSONDecoder().decode(CabinetRecipe.self, from: JSONEncoder().encode(next))
        XCTAssertEqual(try CabinetBuilder.build(decoded).geometryFingerprint, try CabinetBuilder.build(next).geometryFingerprint)
    }

    func testSpacingRejectsInvalidHeightOrMissingBayWithoutChangingLayout() throws {
        let recipe = InteriorResearchSamples.cabinet()
        for height in [Double.nan, .infinity, -.infinity, 0, -1, 2364.01] {
            XCTAssertThrowsError(try recipe.spacingShelves(minimumClearHeightMM: height, in: nil))
        }
        XCTAssertThrowsError(try recipe.spacingShelves(minimumClearHeightMM: 300, in: UUID()))
        let empty = try recipe.spacingShelves(minimumClearHeightMM: 2364, in: nil)
        XCTAssertTrue(empty.bays.allSatisfy { $0.shelfIDs.isEmpty })
        XCTAssertEqual(recipe, InteriorResearchSamples.cabinet())
    }

    func testSpacingObservesPerBayAndWholePanelLimits() throws {
        let recipe = InteriorResearchSamples.cabinet(bayCount: 16)
        let uniform = try recipe.spacingShelves(minimumClearHeightMM: 1, in: nil)
        XCTAssertEqual(uniform.bays.map { $0.shelfIDs.count }, Array(repeating: 29, count: 16))
        let partial = try uniform.spacingShelves(minimumClearHeightMM: 1, in: uniform.bays[0].id)
        XCTAssertEqual(partial.bays[0].shelfIDs.count, 32)
        var full = partial
        for index in 1...3 { full = try full.settingShelfCount(32, in: full.bays[index].id) }
        XCTAssertEqual(try CabinetBuilder.build(full).panels.count, 512)
        XCTAssertEqual(try full.spacingShelves(minimumClearHeightMM: 1, in: full.bays[4].id), full)
    }

    func testPlacedPanelGuardMatchesBuilderIDsForAllowedResizesAndReplacements() throws {
        let placed = try InteriorResearchSamples.cabinet().applying(.wardrobe)
        let ids = try CabinetBuilder.build(placed).panels.map(\.id)
        var resized = placed
        resized.widthMM += 100
        resized.carcassMaterial.thicknessMM = 20
        XCTAssertTrue(resized.preservesPanelLayout(of: placed))
        XCTAssertEqual(try CabinetBuilder.build(resized).panels.map(\.id), ids)
        let bay = placed.bays[1].id
        let fewer = try placed.settingShelfCount(3, in: bay)
        let replacement = try fewer.settingShelfCount(4, in: bay)
        XCTAssertFalse(fewer.preservesPanelLayout(of: placed))
        XCTAssertFalse(replacement.preservesPanelLayout(of: placed))
        XCTAssertNotEqual(try CabinetBuilder.build(replacement).panels.map(\.id), ids)
        XCTAssertFalse(try placed.includingFronts(false).preservesPanelLayout(of: placed))
        XCTAssertFalse(try placed.settingBayCount(2).preservesPanelLayout(of: placed))
    }

    func testLayoutsProduceActualPanelsAndSixViewsAfterRecipeRoundTrip() throws {
        let seed = InteriorResearchSamples.cabinet()
        let layouts: [(CabinetLayoutPreset, [Int], Int, Int)] = [
            (.wardrobe, [0,4,0], 3, 14), (.sideboard, [1,2,1], 3, 14),
            (.bookcase, [5,5,5], 0, 22), (.shoeCabinet, [5,5], 2, 18)
        ]
        XCTAssertEqual(layouts.count, CabinetLayoutPreset.allCases.count)
        for (layout, counts, doors, total) in layouts {
            let recipe = try seed.applying(layout)
            let restored = try JSONDecoder().decode(CabinetRecipe.self, from: JSONEncoder().encode(recipe))
            XCTAssertEqual(restored, recipe)
            XCTAssertEqual(restored.schemaVersion, 1)
            XCTAssertEqual(restored.id, seed.id)
            XCTAssertEqual(restored.bays.map { $0.shelfIDs.count }, counts)
            let assembly = try CabinetBuilder.build(restored)
            XCTAssertEqual(assembly.panels.count, total)
            XCTAssertEqual(assembly.panels.filter { $0.role == .front }.count, doors)
            for (index, bay) in restored.bays.enumerated() {
                XCTAssertEqual(assembly.panels.filter { $0.role == .shelf && $0.bayID == bay.id }.count, counts[index])
            }
            let sheet = try CabinetSheetPlanner.make(assembly)
            XCTAssertEqual(sheet.views.count, 6)
            let interior = try XCTUnwrap(sheet.views.first { $0.kind == .internalElevation })
            XCTAssertEqual(interior.panelIDs.count, total - doors)
            let depth = try XCTUnwrap(sheet.dimensions.first { $0.role == "overall-depth" })
            XCTAssertEqual(depth.valueMM, recipe.carcassDepthMM + (doors == 0 ? 0 : 20), accuracy: 0.001)
            XCTAssertEqual(try restored.applying(layout), restored)
        }
    }

    func testEditingMiddleBayUsesClearDimensionsFromTheGeneratedSheet() throws {
        var recipe = try InteriorResearchSamples.cabinet().applying(.wardrobe)
        let middle = recipe.bays[1]
        let original = recipe
        recipe = try recipe.settingShelfCount(2, in: middle.id)
        recipe.carcassMaterial.thicknessMM = 20
        recipe.backMaterial.thicknessMM = 12
        recipe.fronts?.material.thicknessMM = 22
        XCTAssertEqual(recipe.bays[0], original.bays[0])
        XCTAssertEqual(recipe.bays[2], original.bays[2])
        XCTAssertEqual(recipe.bays[1].shelfIDs, Array(middle.shelfIDs.prefix(2)))
        let assembly = try CabinetBuilder.build(recipe)
        let sheet = try CabinetSheetPlanner.make(assembly)
        let key = middle.id.uuidString.lowercased()
        let width = try XCTUnwrap(sheet.dimensions.first { $0.role == "bay-clear-width" && $0.sourceObjectIDs == [key] })
        XCTAssertEqual(width.valueMM, (1800.0 - 80) / 3, accuracy: 0.001)
        let gaps = sheet.dimensions.filter { $0.role == "opening-clear-height" && $0.id.contains("/opening/\(key)/") }
        XCTAssertEqual(gaps.count, 3)
        for gap in gaps { XCTAssertEqual(gap.valueMM, (2200.0 - 80) / 3, accuracy: 0.001) }
        let shelf = try XCTUnwrap(assembly.panels.first { $0.role == .shelf && $0.bayID == middle.id })
        XCTAssertEqual(shelf.sizeMM.y, 548)
        XCTAssertEqual(assembly.panels.first { $0.role == .front }?.originMM.y, -24)
        let open = try recipe.includingFronts(false)
        XCTAssertNil(open.fronts)
        XCTAssertEqual(open.bays, recipe.bays)
        let closed = try open.includingFronts(true)
        XCTAssertEqual(try CabinetBuilder.build(closed).panels.map(\.id), assembly.panels.map(\.id))
    }

    func testBayResizeRetainsSurvivorsAndNeverReusesDiscardedIDs() throws {
        let original = InteriorResearchSamples.cabinet()
        let pair = try original.settingBayCount(2)
        XCTAssertEqual(pair.bays, Array(original.bays.prefix(2)))
        let expanded = try pair.settingBayCount(3)
        XCTAssertEqual(Array(expanded.bays.prefix(2)), pair.bays)
        XCTAssertNotEqual(expanded.bays[2].id, original.bays[2].id)
        XCTAssertTrue(expanded.bays[2].shelfIDs.isEmpty)
        XCTAssertThrowsError(try expanded.settingShelfCount(1, in: original.bays[2].id))
        let taller = try expanded.settingShelfCount(5, in: pair.bays[0].id)
        XCTAssertEqual(Array(taller.bays[0].shelfIDs.prefix(3)), pair.bays[0].shelfIDs)
        XCTAssertEqual(taller.bays[1], pair.bays[1])
        XCTAssertEqual(taller.bays[2], expanded.bays[2])
    }

    func testPresetKeepsManualNotesAndDoesNotRebindRemovedShelf() throws {
        let recipe = InteriorResearchSamples.cabinet()
        let original = try CabinetBuilder.build(recipe)
        var sheet = try CabinetSheetPlanner.make(original)
        let removed = try XCTUnwrap(original.panels.first { $0.role == .shelf && $0.bayID == recipe.bays[0].id })
        let shelf = try XCTUnwrap(sheet.dimensions.first { $0.role == "panel-thickness" && $0.sourceObjectIDs == [removed.id] })
        let width = try XCTUnwrap(sheet.dimensions.first { $0.role == "overall-width" })
        let label = CabinetDimensionPresentation(dimensionID: width.id, additionalText: "现场复尺")
        let oldShelf = CabinetDimensionPresentation(dimensionID: shelf.id, visible: false)
        sheet.dimensionPresentation = [label, oldShelf]
        sheet.manualNotes = [.init(text: "留检修口", positionMM: .init(20, 280))]
        let changed = try CabinetSheetPlanner.make(CabinetBuilder.build(recipe.applying(.wardrobe)), previous: sheet)
        XCTAssertEqual(changed.manualNotes, sheet.manualNotes)
        XCTAssertEqual(changed.dimensionPresentation, [label])
        XCTAssertEqual(changed.orphanedPresentation, [oldShelf])
        let undo = try CabinetSheetPlanner.make(original, previous: changed)
        XCTAssertEqual(undo.dimensionPresentation, sheet.dimensionPresentation)
        XCTAssertTrue(undo.orphanedPresentation.isEmpty)
    }

    func testInvalidLayoutEditsRejectBeforeReplacingRecipe() throws {
        let seed = InteriorResearchSamples.cabinet()
        for count in [Int.min, 0, 17, Int.max] { XCTAssertThrowsError(try seed.settingBayCount(count)) }
        for count in [Int.min, -1, 33, Int.max] {
            XCTAssertThrowsError(try seed.settingShelfCount(count, in: seed.bays[0].id))
        }
        var compact = InteriorResearchSamples.cabinet(bayCount: 1, shelvesPerBay: 0)
        compact.widthMM = 54
        compact.heightMM = 54
        try compact.validate()
        XCTAssertThrowsError(try compact.settingBayCount(2)) {
            XCTAssertEqual($0 as? InteriorDesignError, .insufficientInternalSpace)
        }
        XCTAssertThrowsError(try compact.settingShelfCount(1, in: compact.bays[0].id)) {
            XCTAssertEqual($0 as? InteriorDesignError, .insufficientInternalSpace)
        }
        XCTAssertEqual(compact.bays.count, 1)
        XCTAssertTrue(compact.bays[0].shelfIDs.isEmpty)
        var full = InteriorResearchSamples.cabinet(bayCount: 16, shelvesPerBay: 30)
        full.fronts = nil
        try full.validate()
        XCTAssertThrowsError(try full.includingFronts(true)) {
            XCTAssertEqual($0 as? InteriorDesignError, .researchBudgetExceeded)
        }
        var future = seed
        future.schemaVersion = 2
        XCTAssertThrowsError(try future.applying(.sideboard))
    }

    func testCarcassDimensionsAndNoPanelVolumeOverlaps() throws {
        let assembly=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        XCTAssertEqual(assembly.panels.count,19)
        let top=try XCTUnwrap(assembly.panels.first{$0.role == .top})
        XCTAssertEqual(top.sizeMM,.init(2364,600,18))
        XCTAssertEqual(top.originMM,.init(18,0,2382))
        let shelves=assembly.panels.filter{$0.role == .shelf}
        XCTAssertEqual(shelves.count,9)
        XCTAssertEqual(shelves[0].sizeMM,.init(776,571,18))
        for i in assembly.panels.indices {
            for j in assembly.panels.indices where j>i {
                let a=assembly.panels[i],b=assembly.panels[j]
                let overlap=zip(zip(a.originMM.values,a.sizeMM.values),zip(b.originMM.values,b.sizeMM.values)).map { lhs,rhs in
                    min(lhs.0+lhs.1,rhs.0+rhs.1)-max(lhs.0,rhs.0)
                }
                XCTAssertFalse(overlap.allSatisfy{$0>0.000001},"Overlapping solids: \(a.role), \(b.role)")
            }
        }
    }
    func testResizeRetainsPartIdentityAndChangesDerivedDimensions() throws {
        let original=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        var recipe=original.recipe; recipe.widthMM=2600
        let resized=try CabinetBuilder.build(recipe)
        XCTAssertEqual(original.panels.map(\.id),resized.panels.map(\.id))
        XCTAssertEqual(resized.panels.first{$0.role == .top}?.sizeMM.x,2564)
        XCTAssertNotEqual(original.geometryFingerprint,resized.geometryFingerprint)
        let a=try CabinetDerivations.drawingPlans(original)
        let b=try CabinetDerivations.drawingPlans(resized)
        XCTAssertTrue(zip(a,b).allSatisfy{$0.fingerprint != $1.fingerprint})
    }
    func testMaterialVersionInvalidatesScheduleWithoutChangingGeometry() throws {
        let original=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        var recipe=original.recipe; recipe.carcassMaterial.version="2"
        let updated=try CabinetBuilder.build(recipe)
        XCTAssertEqual(original.geometryFingerprint,updated.geometryFingerprint)
        XCTAssertNotEqual(original.scheduleFingerprint,updated.scheduleFingerprint)
        let originalPlans=try CabinetDerivations.drawingPlans(original)
        let updatedPlans=try CabinetDerivations.drawingPlans(updated)
        XCTAssertEqual(originalPlans.first{$0.kind == .front}?.fingerprint,updatedPlans.first{$0.kind == .front}?.fingerprint)
        XCTAssertNotEqual(originalPlans.first{$0.kind == .partsSchedule}?.fingerprint,updatedPlans.first{$0.kind == .partsSchedule}?.fingerprint)
    }
    func testFrontDepthAndNativeCoordinateConventionAreExplicit() throws {
        let assembly=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        let front=try XCTUnwrap(assembly.panels.first{$0.role == .front})
        XCTAssertEqual(front.originMM.y,-20)
        XCTAssertEqual(assembly.recipe.carcassDepthMM-front.originMM.y,620)
        let drafts=try CabinetDerivations.nativeDrafts(assembly)
        let draft=try XCTUnwrap(drafts.first{$0.panelID==front.id})
        XCTAssertEqual(draft.rectangleMin[1],-20)
        XCTAssertEqual(draft.translationXYZ,[0,2,0])
        XCTAssertEqual(draft.extrusionMM,2396)
    }
    func testLargeCabinetViewBudgetRefusesRatherThanDroppingPanels() throws {
        let assembly=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        let plans=try CabinetDerivations.drawingPlans(assembly)
        let front=try XCTUnwrap(plans.first{$0.kind == .front})
        XCTAssertEqual(front.panelIDs.count,19)
        XCTAssertTrue(front.issues.contains("native-drawing-source-budget-exceeded"))
        let part=try XCTUnwrap(plans.first{$0.kind == .individualParts})
        XCTAssertEqual(part.panelIDs.count,19)
        XCTAssertEqual(part.status,"design-draft")
        let small=try CabinetBuilder.build(InteriorResearchSamples.cabinet(bayCount:1,shelvesPerBay:2,includeFronts:false))
        XCTAssertEqual(small.panels.count,7)
        XCTAssertTrue(try CabinetDerivations.drawingPlans(small).first{$0.kind == .front}!.issues.isEmpty)
    }
    func testManufacturingInputsRemainUnverifiedAndNoHolesInvented() throws {
        let assembly=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        XCTAssertFalse(assembly.manufacturingVerified)
        XCTAssertEqual(assembly.missingManufacturingInputs.count,4)
        let plans=try CabinetDerivations.drawingPlans(assembly)
        for kind in [CabinetDrawingKind.edging,.machining,.nesting] {
            XCTAssertEqual(plans.first{$0.kind == kind}?.status,"needs-input-or-adapter")
        }
        let csv=try CabinetDerivations.partsCSV(assembly)
        XCTAssertTrue(csv.contains("design-finished-dimensions"))
        XCTAssertTrue(csv.contains("not-validated"))
    }
    func testInvalidRecipesFailBeforeAnyCommandPlan() throws {
        for value in [Double.nan,Double.infinity,-1,0] {
            var recipe=InteriorResearchSamples.cabinet(); recipe.widthMM=value
            XCTAssertThrowsError(try CabinetBuilder.build(recipe))
        }
        var tooShort=InteriorResearchSamples.cabinet(); tooShort.heightMM=50
        XCTAssertThrowsError(try CabinetBuilder.build(tooShort))
        var tooShallow=InteriorResearchSamples.cabinet(); tooShallow.carcassDepthMM=25
        XCTAssertThrowsError(try CabinetBuilder.build(tooShallow))
        var unknown=InteriorResearchSamples.cabinet(); unknown.constructionRule.version="future"
        XCTAssertThrowsError(try CabinetBuilder.build(unknown))
    }
    func testDuplicateSemanticIDsRefused() throws {
        var recipe=InteriorResearchSamples.cabinet()
        recipe.bays[1].shelfIDs[0]=recipe.bays[0].shelfIDs[0]
        XCTAssertThrowsError(try CabinetBuilder.build(recipe))
    }
    func testSourceSnapshotsAreReproducibleAndFutureVersionsRefused() throws {
        let recipe=InteriorResearchSamples.cabinet()
        let assembly=try CabinetBuilder.build(recipe)
        let data=try InteriorFingerprint.data(assembly)
        let restored=try JSONDecoder().decode(CabinetAssembly.self,from:data)
        XCTAssertEqual(assembly,restored)
        try restored.validateGeneratedSnapshot()
        var future=recipe; future.schemaVersion=2
        XCTAssertThrowsError(try CabinetBuilder.build(future))
    }
    func testAlteredOrStalePanelSnapshotCannotEnterNativeAdapter() throws {
        var assembly=try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        assembly.panels[0].sizeMM.x=99
        XCTAssertThrowsError(try CabinetDerivations.nativeDrafts(assembly))
        XCTAssertThrowsError(try CabinetDerivations.drawingPlans(assembly))
        XCTAssertThrowsError(try CabinetDerivations.partsCSV(assembly))
    }
    func testCSVQuotesAssetIdentifiers() throws {
        var recipe=InteriorResearchSamples.cabinet()
        recipe.carcassMaterial.id="wood,\"oak\""
        let assembly=try CabinetBuilder.build(recipe)
        XCTAssertTrue(try CabinetDerivations.partsCSV(assembly).contains("\"wood,\"\"oak\"\"\""))
    }

    func testArchitecturalDrawingFramesUseNativeHorizontalAxisAndYUp() throws {
        let expected:[InteriorDrawingView:([Double],[Double])] = [
            .frontElevation: ([0,0,1],[1,0,0]),
            .sideSection: ([1,0,0],[0,0,-1]),
            .horizontalPlan: ([0,1,0],[1,0,0])
        ]
        for view in InteriorDrawingView.allCases {
            let frame=try InteriorDrawingFrame(view:view,originMM:.init(200,300,700))
            XCTAssertEqual(frame.nativeOriginMM.values,[200,700,-300])
            XCTAssertEqual(frame.nativeNormal.values,expected[view]!.0)
            XCTAssertEqual(frame.nativeHorizontalAxis.values,expected[view]!.1)
        }
    }

    func testDrawingFrameRoundTripAndNonFiniteOriginRefusal() throws {
        let frame=try InteriorDrawingFrame(view:.sideSection,originMM:.init(1200,300,1050))
        XCTAssertEqual(try JSONDecoder().decode(InteriorDrawingFrame.self,
            from:InteriorFingerprint.data(frame)),frame)
        XCTAssertThrowsError(try InteriorDrawingFrame(view:.frontElevation,originMM:.init(.nan,0,0)))
        let decoder=JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity:"Infinity",negativeInfinity:"-Infinity",nan:"NaN")
        let input=Data(#"{"view":"frontElevation","originMM":{"x":"NaN","y":0,"z":0}}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(InteriorDrawingFrame.self,from:input))
    }
}
