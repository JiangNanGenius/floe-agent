// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeBiologyCore
@testable import FloeBiologyUI

struct BiologyNavigationTests {
    private func sequenceAsset(_ title:String,_ records:[SequenceRecord],format:String="fasta") -> BiologyAsset {
        BiologyAsset(title:title,payload:.sequence(records),originalData:Data(),originalFormat:format)
    }

    private func structureAsset(_ title:String,chains:[String],structureTitle:String="") -> BiologyAsset {
        let atoms=chains.enumerated().map{i,chain in
            StructureAtom(id:i,serial:i+1,name:"CA",element:"C",chain:chain,residue:"ALA",residueNumber:i+1,model:1,x:Double(i),y:0,z:0)
        }
        return BiologyAsset(title:title,payload:.proteinStructure(ProteinStructure(atoms:atoms,title:structureTitle)),originalData:Data(),originalFormat:"pdb")
    }

    private func run(_ asset:BiologyAsset,method:String="sequence.stats",status:BiologyRunStatus = .succeeded) -> BiologyRun {
        var r=BiologyRun(asset:asset,inputDigest:"digest",method:method,options:.object([:]),environmentID:"native.local",engineVersion:"test",owner:nil)
        r.status=status
        return r
    }

    private func filter(_ assets:[BiologyAsset],_ runs:[BiologyRun]=[],_ query:String) -> BiologyMaterialResults {
        BiologyNavigation.filter(assets:assets,runs:runs,query:query,
            kindLabel:{kind in
                switch kind {
                case .sequence:"Sequences"
                case .proteinStructure:"Protein structure"
                case .microscopyImage:"Microscopy"
                case .expressionMatrix:"Expression matrix"
                case .biochemicalNetwork:"Reaction network"
                case .externalDataset:"Scientific dataset"
                }
            },
            methodLabel:{method in method == "sequence.stats" ? "Sequence statistics":method},
            statusLabel:{status in status == .succeeded ? "Completed":status.rawValue})
    }

    @Test func blankQueryKeepsEveryDatasetAndRun() {
        let a=sequenceAsset("Construct A",[SequenceRecord(name:"rec1",sequence:"ACGT")])
        let r=run(a)
        let result=filter([a],[r],"  \n ")
        #expect(result.assets.map(\.id) == [a.id])
        #expect(result.runs.map(\.id) == [r.id])
        #expect(!result.isEmpty)
    }

    @Test func multiTermSearchNarrowsAcrossTitleKindAndFormat() {
        let pdb=structureAsset("Ubiquitin · PDB 1UBQ",chains:["A"],structureTitle:"Ubiquitin")
        let cif=BiologyAsset(title:"Ubiquitin · mmCIF",payload:pdb.payload,originalData:Data(),originalFormat:"cif")
        let seq=sequenceAsset("Ubiquitin coding DNA",[SequenceRecord(name:"UBQ_CDS",sequence:"ATG")])
        let all=[pdb,cif,seq]
        #expect(filter(all,[],"ubiquitin").assets.count == 3)
        #expect(filter(all,[],"UBIQUITIN pdb").assets.map(\.id) == [pdb.id])
        #expect(filter(all,[],"protein structure cif").assets.map(\.id) == [cif.id])
        #expect(filter(all,[],"ubiquitin sequences").assets.map(\.id) == [seq.id])
        #expect(filter(all,[],"ubiquitin missing").isEmpty)
    }

    @Test func searchLocatesParentByRecordAnnotationChainAndSpecies() {
        var record=SequenceRecord(name:"pUC19_insert",sequence:"ACGTACGTACGT")
        record.annotations=[SequenceAnnotation(name:"AmpR_promoter",start:2,end:10)]
        let seq=sequenceAsset("Plasmid",[record])
        let structure=structureAsset("Complex",chains:["A","B"])
        let network=BiologyAsset(title:"Glycolysis",payload:.biochemicalNetwork(BiochemicalNetwork(
            species:[NetworkSpecies(id:"ATP_pool",initialAmount:1)],
            reactions:[NetworkReaction(id:"r1",reactants:["ATP_pool":1],products:["ADP":1],rateConstant:0.5)])),
            originalData:Data(),originalFormat:"json")
        #expect(filter([seq],[],"puc19").assets.map(\.id) == [seq.id])
        #expect(filter([seq],[],"ampr").assets.map(\.id) == [seq.id])
        #expect(filter([structure],[],"complex b").assets.map(\.id) == [structure.id])
        #expect(filter([network],[],"atp_pool").assets.map(\.id) == [network.id])
        #expect(filter([seq,network],[],"atp_pool").assets.map(\.id) == [network.id])
    }

    @Test func historySearchMatchesMethodSourceTitleAndStatus() {
        let a=sequenceAsset("Construct R1",[SequenceRecord(name:"r1",sequence:"ACGT")])
        let b=structureAsset("Ubiquitin",chains:["A"])
        let done=run(a,method:"sequence.stats",status:.succeeded)
        let failed=run(b,method:"structure.geometry",status:.failed)
        let all=[done,failed]
        #expect(filter([a,b],all,"sequence statistics").runs.map(\.id) == [done.id])
        #expect(filter([a,b],all,"ubiquitin").runs.map(\.id) == [failed.id])
        #expect(filter([a,b],all,"structure failed").runs.map(\.id) == [failed.id])
        #expect(filter([a,b],all,"completed").runs.map(\.id) == [done.id])
        // Orphaned runs (source dataset deleted) carry no asset title, but
        // remain findable by method and status without crashing.
        #expect(filter([a],all,"structure failed").runs.map(\.id) == [failed.id])
        #expect(filter([a],all,"ubiquitin").runs.isEmpty)
    }

    @Test func largeOptionSearchIsCaseInsensitiveAndBounded() {
        let genes=(0..<20_000).map{"GENE_\($0)"}
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"gene_19999") == [19_999])
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"  GENE_1999  ") == [1_999] + Array(19_990...19_999))
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"",limit:12) == Array(0..<12))
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"gene_1",limit:5).count == 5)
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"absent").isEmpty)
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"gene",limit:0).isEmpty)
        #expect(BiologyNavigation.matchingIndices(titles:genes,query:"gene",limit:-1).isEmpty)
    }

    @Test func matrixPreviewWindowKeepsDistantSelectionVisible() {
        #expect(BiologyNavigation.previewWindow(selected:2,total:8,capacity:40) == 0..<8)
        #expect(BiologyNavigation.previewWindow(selected:1,total:4,capacity:24) == 0..<4)
        #expect(BiologyNavigation.previewWindow(selected:0,total:20_000,capacity:40) == 0..<40)
        let middle=BiologyNavigation.previewWindow(selected:500,total:20_000,capacity:40)
        #expect(middle == 480..<520)
        #expect(middle.contains(500))
        let tail=BiologyNavigation.previewWindow(selected:19_999,total:20_000,capacity:40)
        #expect(tail == 19_960..<20_000)
        #expect(tail.contains(19_999))
        #expect(BiologyNavigation.previewWindow(selected:99_999,total:100,capacity:40) == 60..<100)
        #expect(BiologyNavigation.previewWindow(selected:0,total:0,capacity:40).isEmpty)
        #expect(BiologyNavigation.previewWindow(selected:0,total:10,capacity:0).isEmpty)
    }

    @Test func sequencePaginationAndLineTargetingAreExact() {
        let length=4_000
        #expect(BiologyNavigation.sequencePageCount(length:length) == 2)
        #expect(BiologyNavigation.sequencePageCount(length:4_001) == 3)
        #expect(BiologyNavigation.sequencePage(for:1_999,length:length) == 0)
        #expect(BiologyNavigation.sequencePage(for:2_000,length:length) == 1)
        #expect(BiologyNavigation.sequencePage(for:3_999,length:length) == 1)
        #expect(BiologyNavigation.sequencePage(for:99_999,length:length) == 1)
        #expect(BiologyNavigation.sequencePageRange(page:1,length:length) == 2_000..<4_000)
        #expect(BiologyNavigation.sequencePageRange(page:5,length:4_100) == 4_000..<4_100)
        #expect(BiologyNavigation.sequenceLineOffset(for:2_050,page:1,length:length) == 2_000)
        #expect(BiologyNavigation.sequenceLineOffset(for:2_125,page:1,length:length) == 2_120)
        #expect(BiologyNavigation.sequenceLineOffset(for:199,page:0,length:length) == 180)
        // Offset on another page falls back to the requested page start.
        #expect(BiologyNavigation.sequenceLineOffset(for:3_500,page:0,length:length) == 0)
        #expect(BiologyNavigation.sequencePageCount(length:0) == 0)
        #expect(BiologyNavigation.sequencePageRange(page:0,length:0).isEmpty)
    }

    @Test func annotationRangesClampSafelyWithoutEmptyOrInvalidHighlights() {
        #expect(BiologyNavigation.clampedRange(start:100,end:250,length:1_000) == 100..<250)
        #expect(BiologyNavigation.clampedRange(start:990,end:2_000,length:1_000) == 990..<1_000)
        #expect(BiologyNavigation.clampedRange(start:-5,end:10,length:1_000) == 0..<10)
        #expect(BiologyNavigation.clampedRange(start:300,end:200,length:1_000) == 300..<301)
        #expect(BiologyNavigation.clampedRange(start:5_000,end:6_000,length:1_000) == 999..<1_000)
        #expect(BiologyNavigation.clampedRange(start:0,end:10,length:0) == nil)
    }
}
