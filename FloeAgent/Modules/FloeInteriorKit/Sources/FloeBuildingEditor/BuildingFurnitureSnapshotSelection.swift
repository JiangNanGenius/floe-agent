// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeBuildingAssets
import FloeBuildingProject
import FloeInteriorCore

/// Owned by one furniture workspace. Do not restore it from a project, a
/// recovery draft, a directory listing or the presence of pin.json.
@MainActor
final class BuildingFurnitureCopyLedger {
    struct Scope: Equatable, Sendable {
        let mountID: UUID
        let workingCopyID: String
        let resources: URL

        init(mountID: UUID, workingCopyID: String, resources: URL) {
            self.mountID = mountID
            self.workingCopyID = workingCopyID
            self.resources = resources.standardizedFileURL
        }
    }

    private let scope: Scope
    private var receipts: [BuildingFurnitureSnapshotSelection.Receipt] = []

    init(scope: Scope) { self.scope = scope }

    /// Substitute only for the two create-new calls. The library never adopts
    /// an existing destination. Record even if the caller is now cancelled.
    func makeOfflineCopy(library: FurnitureAssetLibrary, pin: FurnitureAssetPin,
                         to destination: URL) async throws -> FurnitureAssetOfflineCopy {
        let copy = try await library.makeOfflineCopy(pin: pin, to: destination)
        // The current private OBJ importer allocates one new UUID per import.
        // Keep catalogues, upgrades and old import formats out of this rule.
        guard pin.version == "1", let id = UUID(uuidString: String(pin.assetID.dropFirst(5))),
              pin.assetID == "user." + id.uuidString.lowercased(),
              copy.manifest.provenance == .userProvided(source: "User-selected OBJ package")
        else { return copy }
        let expected = scope.resources.appendingPathComponent(pin.manifestSHA256, isDirectory: true)
        guard pin == copy.pin, destination.standardizedFileURL.path == expected.path,
              copy.rootURL.standardizedFileURL.path == expected.path,
              copy.manifest.format == .obj, copy.manifest.admission == .ready,
              let files = try? copy.expectedSnapshotFiles() else { return copy }

        let records = files.map {
            BuildingFileRecord(section: .assetResources, relativePath: pin.manifestSHA256 + "/" + $0.path,
                               byteCount: $0.bytes, sha256: $0.hash)
        }
        receipts.append(.init(pin: pin, files: records))
        return copy
    }

    /// Freeze using the very same editor state as the checkpoint, after the
    /// existing native, pin and attachment checks. No filesystem access here.
    func selection(mountID: UUID, workingCopy: BuildingProjectWorkingCopy,
                   published: BuildingProjectGeneration?, pins: [FurnitureAssetPin],
                   placements: [FurniturePlacementInput]) -> BuildingFurnitureSnapshotSelection {
        let current = Scope(mountID: mountID, workingCopyID: workingCopy.workingCopyID,
                            resources: workingCopy.assetResourcesDirectoryURL)
        guard scope == current, !receipts.isEmpty, let published, workingCopy.baseGenerationID == published.generationID,
              workingCopy.metadata.baseProjectID == published.record.projectID else { return .keepAll }
        return .init(receipts: receipts, baseline: published.record.files,
                     pins: pins, placedAssetIDs: Set(placements.map(\.assetID)))
    }
}

/// Pure selection over a complete, validated Resources inventory. A candidate
/// is one immutable package, never a loose file or a filename pattern.
struct BuildingFurnitureSnapshotSelection: Sendable {
    struct Receipt: Sendable {
        let pin: FurnitureAssetPin
        let files: [BuildingFileRecord]
    }

    static let keepAll = Self(receipts: [], baseline: [], pins: [], placedAssetIDs: [])
    private let candidates: [String: Set<BuildingFileRecord>]
    var needsInventory: Bool { !candidates.isEmpty }

    init(receipts: [Receipt], baseline: [BuildingFileRecord], pins: [FurnitureAssetPin],
         placedAssetIDs: Set<String>) {
        guard !receipts.isEmpty else { candidates = [:]; return }
        // Preserve even a differently versioned sibling of a referenced asset.
        let protectedIDs = placedAssetIDs.union(pins.map(\.assetID))
        var protectedRoots = Set(pins.map { $0.manifestSHA256.lowercased() })
        for file in baseline where file.section == .assetResources {
            protectedRoots.insert(Self.root(file).lowercased())
        }
        var eligible: [String: Set<BuildingFileRecord>] = [:]
        let groups = Dictionary(grouping: receipts, by: { $0.pin.assetID })
        for group in groups.values {
            guard group.count == 1, let receipt = group.first,
                  !protectedIDs.contains(receipt.pin.assetID) else { continue }
            let key = receipt.pin.manifestSHA256
            guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !protectedRoots.contains(key) else { continue }
            let files = receipt.files
            let paths = Set(files.map(\.relativePath))
            guard paths.count == files.count, paths.contains(key + "/pin.json"),
                  files.contains(where: { $0.relativePath == key + "/manifest.json" && $0.sha256 == key }),
                  files.contains(where: { $0.relativePath.hasPrefix(key + "/files/") && $0.sha256 == receipt.pin.sourceSHA256 }),
                  files.allSatisfy({ $0.section == .assetResources && $0.relativePath.hasPrefix(key + "/") })
            else { continue }
            eligible[key] = Set(files)
        }
        candidates = eligible
    }

    private static func root(_ record: BuildingFileRecord) -> String {
        String(record.relativePath.prefix { $0 != "/" })
    }

    /// The two comparisons must stay independent. The unfiltered source
    /// includes the files required for redo, the destination does not.
    struct Projection: Sendable {
        let source: [BuildingFileRecord]
        let included: [BuildingFileRecord]

        func matches(sourceAfter: [BuildingFileRecord], destination: [BuildingFileRecord]) -> Bool {
            sourceAfter == source && destination == included
        }
    }

    func project(_ completeInventory: [BuildingFileRecord]) -> Projection {
        .init(source: completeInventory, included: selected(from: completeInventory))
    }

    /// Run off the main actor. Preserve order. A missing, modified, extra or
    /// duplicate member keeps the entire group, including unknown attachments.
    private func selected(from source: [BuildingFileRecord]) -> [BuildingFileRecord] {
        guard needsInventory else { return source }
        var remaining = candidates
        for file in source where file.section == .assetResources {
            let key = Self.root(file).lowercased()
            guard remaining[key] != nil else { continue }
            if remaining[key]?.remove(file) == nil { remaining[key] = nil }
        }
        let excluded = Set(remaining.compactMap { $0.value.isEmpty ? $0.key : nil })
        guard !excluded.isEmpty else { return source }
        return source.filter { $0.section != .assetResources || !excluded.contains(Self.root($0)) }
    }
}
