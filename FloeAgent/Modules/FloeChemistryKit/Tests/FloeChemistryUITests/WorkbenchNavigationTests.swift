import Foundation
import Testing
@testable import FloeChemistryCore
@testable import FloeChemistryUI

private func molecule(_ title: String, formula: String? = nil, smiles: String? = nil, format: String = "smi", source: String = "") -> ChemicalObject {
    var object = ChemicalObject(title: title, kind: .molecule, format: format, source: source)
    if let formula { object.facts = .object(["formula": .string(formula)]) }
    object.sketchSMILES = smiles
    return object
}

@Test func objectQueryMatchesNameFormulaKindAndSourceWithoutReordering() throws {
    let water = molecule("Water", formula: "H2O", smiles: "O", format: "xyz", source: "3\nwater\nO 0 0 0\n")
    let ethanol = molecule("Ethanol", formula: "C2H6O", smiles: "CCO", format: "smi", source: "CCO")
    let combustion = ChemicalObject(title: "Combustion", kind: .reaction, format: "reaction.json",
                                     source: "{\"reactants\":[\"C2H6\",\"O2\"],\"products\":[\"CO2\",\"H2O\"]}")
    let spectrum = ChemicalObject(title: "IR sample", kind: .spectrum, format: "csv", source: "x,y\n0,0\n1,1\n")
    let objects = [water, ethanol, combustion, spectrum]

    #expect(ChemistryObjectQuery().filter(objects).map(\.id) == objects.map(\.id))
    #expect(ChemistryObjectQuery(text: "  ").filter(objects).count == 4)
    #expect(ChemistryObjectQuery(text: "ethanol").filter(objects).map(\.id) == [ethanol.id])
    #expect(ChemistryObjectQuery(text: "c2h6o").filter(objects).map(\.id) == [ethanol.id])
    #expect(ChemistryObjectQuery(text: "cco").filter(objects).map(\.id) == [ethanol.id])
    #expect(ChemistryObjectQuery(text: "reaction").filter(objects).map(\.id) == [combustion.id])
    #expect(ChemistryObjectQuery(text: "晶体").filter(objects).isEmpty)
    #expect(ChemistryObjectQuery(text: spectrum.kind.displayTitle).filter(objects).map(\.id) == [spectrum.id])
    #expect(ChemistryObjectQuery(text: "water xyz").filter(objects).map(\.id) == [water.id])
    #expect(ChemistryObjectQuery(text: "C2H6 O2").filter(objects).map(\.id) == [combustion.id])

    var query = ChemistryObjectQuery(text: "sample", kind: .spectrum)
    #expect(query.filter(objects).map(\.id) == [spectrum.id])
    query.kind = .molecule
    #expect(query.filter(objects).isEmpty)
    #expect(query.isActive)
}

@Test func objectQuerySkipsDerivedPayloadsAndListsPresentKinds() throws {
    let ketOnly = ChemicalObject(title: "Sketch", format: "ket", source: "{\"secretCoordinate\":12345}")
    let cjsonOnly = ChemicalObject(title: "Parsed", format: "cjson", source: "{\"secretCoordinate\":12345}")
    let crystal = ChemicalObject(title: "CsCl", kind: .crystal, format: "cjson", source: "{}")
    let objects = [ketOnly, crystal, cjsonOnly, molecule("Second molecule")]

    #expect(ChemistryObjectQuery(text: "12345").filter(objects).isEmpty)
    #expect(ChemistryObjectQuery.presentKinds(in: objects) == [.molecule, .crystal])
}

@Test func documentOutlineBuildsObjectAndTextSectionsWithDraftPreviews() throws {
    let water = molecule("Water", formula: "H2O")
    let objectBlock = ChemistryBlock(text: "Saved note", objectID: water.id)
    let blankBlock = ChemistryBlock(text: "   \n  ")
    let noteBlock = ChemistryBlock(text: "Recrystallization\nSlow cooling gave clear plates.")
    let missingObjectBlock = ChemistryBlock(text: "Orphan fallback", objectID: UUID())
    let blocks = [objectBlock, blankBlock, noteBlock, missingObjectBlock]

    let sections = ChemistryDocumentOutline.sections(blocks: blocks, objects: [water], drafts: [objectBlock.id: "Draft observation\nSecond line"])
    #expect(sections.count == 4)
    #expect(sections[0].objectID == water.id)
    #expect(sections[0].title == "Water")
    #expect(sections[0].detail == "H2O")
    #expect(sections[0].preview == "Draft observation Second line")
    #expect(sections[1].title == chemistryText("Text section 1", "文字段落 1"))
    #expect(sections[2].title == "Recrystallization")
    #expect(sections[2].preview == "Slow cooling gave clear plates.")
    #expect(sections[3].objectID == nil)
    #expect(sections[3].title == "Orphan fallback")

    #expect(ChemistryDocumentOutline.matching(sections, query: "h2o").map(\.id) == [objectBlock.id])
    #expect(ChemistryDocumentOutline.matching(sections, query: "draft second").map(\.id) == [objectBlock.id])
    #expect(ChemistryDocumentOutline.matching(sections, query: "clear plates").map(\.id) == [noteBlock.id])
    #expect(ChemistryDocumentOutline.matching(sections, query: "no-such-section").isEmpty)
    #expect(ChemistryDocumentOutline.sectionID(forObjectID: water.id, in: blocks) == objectBlock.id)
    #expect(ChemistryDocumentOutline.sectionID(forObjectID: UUID(), in: blocks) == nil)
}

@Test func boundedTruncationLimitsLongLines() throws {
    let long = String(repeating: "a", count: 10_000)
    let truncated = ChemistryDocumentOutline.truncate(long, limit: 60)
    #expect(truncated.count == 60)
    #expect(truncated.hasSuffix("…"))
    #expect(ChemistryDocumentOutline.truncate("short", limit: 60) == "short")
    #expect(ChemistryDocumentOutline.truncate("abcdef", limit: 1) == "…")
    #expect(ChemistryDocumentOutline.truncate("abcdef", limit: 0).isEmpty)
}

@Test func runTrayExpandsOnlyForLiveOrNewlyStartedRuns() throws {
    let input = molecule("Water", formula: "H2O")
    func run(_ status: ChemistryRunStatus) -> ChemistryRun {
        var value = ChemistryRun(input: input, inputDigest: "digest", method: "uff.optimize",
                                 options: .object([:]), environmentID: "native.local", engineVersion: "test")
        value.status = status
        return value
    }
    let completed = [run(.succeeded)]
    #expect(!ChemistryRunTray.shouldExpand(runs: completed, previousCount: nil))
    #expect(!ChemistryRunTray.shouldExpand(runs: completed, previousCount: 1))
    #expect(ChemistryRunTray.shouldExpand(runs: completed + [run(.succeeded)], previousCount: 1))
    #expect(ChemistryRunTray.shouldExpand(runs: [run(.running)], previousCount: nil))
    #expect(ChemistryRunTray.shouldExpand(runs: [run(.queued)], previousCount: 1))

    #expect(ChemistryRunTray.statusSummary(runs: []) == nil)
    #expect(ChemistryRunTray.statusSummary(runs: completed) == completed.last?.status.displayTitle)
    #expect(ChemistryRunTray.statusSummary(runs: completed + [run(.running), run(.queued)]) == "2 " + chemistryText("active", "个进行中"))
}

@Test func chemistryStringsHonorHostLocalizerAndLanguageFallback() throws {
    #expect(ChemistryUIStrings.resolve("Objects", "对象", preferredLanguages: ["zh-Hans-CN"]) == "对象")
    #expect(ChemistryUIStrings.resolve("Objects", "对象", preferredLanguages: ["zh-CN"]) == "对象")
    #expect(ChemistryUIStrings.resolve("Objects", "对象", preferredLanguages: ["en-AU", "zh-CN"]) == "Objects")
    #expect(ChemistryUIStrings.resolve("Objects", "对象", preferredLanguages: []) == "Objects")

    let previous = ChemistryUIStrings.localizer
    defer { ChemistryUIStrings.localizer = previous }
    ChemistryUIStrings.localizer = { chinese, english in chinese == "对象" ? "宿主:\(chinese)" : english }
    #expect(chemistryText("Objects", "对象") == "宿主:对象")
    ChemistryUIStrings.localizer = nil
    #expect(ChemistryUIStrings.text("Objects", "对象") == ChemistryUIStrings.resolve("Objects", "对象", preferredLanguages: Locale.preferredLanguages))
}
