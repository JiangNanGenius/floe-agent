// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeBiologyCore

/// Pure view-navigation helpers for finding and locating existing project
/// content. They never mutate projects, runs, payloads or scientific state.
struct BiologyMaterialResults: Equatable, Sendable {
    var assets: [BiologyAsset]
    var runs: [BiologyRun]
    var isEmpty: Bool { assets.isEmpty && runs.isEmpty }
}

enum BiologyNavigation {
    static let sequencePageSize = 2000
    static let sequenceLineSize = 60
    static let matrixPreviewGenes = 40
    static let matrixPreviewCells = 24

    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every whitespace-separated term must match at least one field,
    /// case-insensitively, so "ubiquitin pdb" narrows rather than broadens.
    static func matches(_ fields: [String?], query: String) -> Bool {
        let terms = normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return true }
        let haystack = fields.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        guard !haystack.isEmpty else { return false }
        return terms.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
    }

    static func assetFields(_ asset: BiologyAsset, kindLabel: String) -> [String?] {
        var fields: [String?] = [
            asset.title, kindLabel, asset.originalFormat,
            asset.originalFormat.isEmpty ? nil : asset.originalFormat.uppercased(),
            asset.fileReference?.fileName, asset.provenance["origin"]
        ]
        switch asset.payload {
        case .sequence(let records):
            fields.append(contentsOf: records.map(\.name))
            fields.append(contentsOf: records.flatMap(\.annotations).map(\.name))
        case .proteinStructure(let structure):
            fields.append(structure.title)
            fields.append(contentsOf: Set(structure.atoms.map(\.chain)).filter { !$0.isEmpty }.sorted())
        case .biochemicalNetwork(let network):
            fields.append(contentsOf: network.species.map(\.id))
        case .microscopyImage, .expressionMatrix, .externalDataset:
            break
        }
        return fields
    }

    static func matches(asset: BiologyAsset, kindLabel: String, query: String) -> Bool {
        matches(assetFields(asset, kindLabel: kindLabel), query: query)
    }

    static func matches(run: BiologyRun, assetTitle: String?, methodLabel: String, statusLabel: String, query: String) -> Bool {
        matches([methodLabel, run.method, assetTitle, statusLabel, run.environmentID], query: query)
    }

    static func filter(
        assets: [BiologyAsset],
        runs: [BiologyRun],
        query: String,
        kindLabel: (BiologyAssetKind) -> String,
        methodLabel: (String) -> String,
        statusLabel: (BiologyRunStatus) -> String
    ) -> BiologyMaterialResults {
        let trimmed = normalized(query)
        guard !trimmed.isEmpty else { return BiologyMaterialResults(assets: assets, runs: runs) }
        let titlesByID = Dictionary(assets.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        return BiologyMaterialResults(
            assets: assets.filter { matches(asset: $0, kindLabel: kindLabel($0.kind), query: trimmed) },
            runs: runs.filter {
                matches(run: $0, assetTitle: titlesByID[$0.assetID], methodLabel: methodLabel($0.method), statusLabel: statusLabel($0.status), query: trimmed)
            }
        )
    }

    /// Searches option labels (FASTA records, matrix genes/cells) without
    /// materializing views for non-matching entries.
    static func matchingIndices(titles: [String], query: String, limit: Int? = nil) -> [Int] {
        if let limit, limit <= 0 { return [] }
        let trimmed = normalized(query)
        guard !trimmed.isEmpty else {
            if let limit { return Array(titles.indices.prefix(max(0, limit))) }
            return Array(titles.indices)
        }
        var result: [Int] = []
        result.reserveCapacity(min(titles.count, limit ?? titles.count))
        for (index, title) in titles.enumerated() where title.localizedCaseInsensitiveContains(trimmed) {
            result.append(index)
            if let limit, result.count >= limit { break }
        }
        return result
    }

    /// Centers a fixed-size preview window on the selected row/column so a
    /// selection beyond the first preview page stays visible in the heatmap.
    static func previewWindow(selected: Int, total: Int, capacity: Int) -> Range<Int> {
        guard total > 0, capacity > 0 else { return 0..<0 }
        let count = min(total, capacity)
        guard total > count else { return 0..<count }
        let clamped = min(max(0, selected), total - 1)
        let start = min(max(0, clamped - count / 2), total - count)
        return start..<(start + count)
    }

    static func sequencePageCount(length: Int) -> Int {
        guard length > 0 else { return 0 }
        return (length + sequencePageSize - 1) / sequencePageSize
    }

    static func sequencePage(for offset: Int, length: Int) -> Int {
        guard length > 0, offset >= 0 else { return 0 }
        return min(offset / sequencePageSize, sequencePageCount(length: length) - 1)
    }

    static func clampedSequencePage(_ page: Int, length: Int) -> Int {
        guard length > 0 else { return 0 }
        return min(max(0, page), sequencePageCount(length: length) - 1)
    }

    static func sequencePageRange(page: Int, length: Int) -> Range<Int> {
        guard length > 0 else { return 0..<0 }
        let start = clampedSequencePage(page, length: length) * sequencePageSize
        return start..<min(length, start + sequencePageSize)
    }

    /// Scroll target ID for the 60-symbol line containing a zero-based offset
    /// within the currently displayed page.
    static func sequenceLineOffset(for offset: Int, page: Int, length: Int) -> Int {
        let range = sequencePageRange(page: page, length: length)
        guard range.contains(offset) else { return range.lowerBound }
        return range.lowerBound + ((offset - range.lowerBound) / sequenceLineSize) * sequenceLineSize
    }

    /// Converts stored zero-based half-open annotation coordinates into a safe
    /// non-empty range inside the record, or nil when the record is empty.
    static func clampedRange(start: Int, end: Int, length: Int) -> Range<Int>? {
        guard length > 0 else { return nil }
        let lo = min(max(0, start), length - 1)
        let hi = min(max(lo + 1, end), length)
        return lo < hi ? lo..<hi : nil
    }
}
