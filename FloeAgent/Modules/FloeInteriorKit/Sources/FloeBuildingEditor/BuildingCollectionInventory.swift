// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeBuildingAssets
import FloeInteriorCore

/// Presentation snapshot for the current mount. A favorite is just a catalogue
/// ID, never an entitlement to open a file or a claim that it is installed.
struct BuildingCollectionInventory {
    typealias Item = BuildingFurnitureCollection.Item

    enum Location: Equatable, Sendable {
        case remote
        case library
        case project(FurnitureAssetPin, placed: Bool)
        case conflict

        var projectPin: FurnitureAssetPin? {
            if case .project(let pin, _) = self { return pin }
            return nil
        }
        var local: Bool { self == .library || projectPin != nil }

        func label(chinese: Bool) -> String {
            switch self {
            case .project(_, true): chinese ? "已放入工程" : "Placed in project"
            case .project(_, false): chinese ? "工程副本" : "Project copy"
            case .library: chinese ? "已下载" : "Downloaded"
            case .remote: chinese ? "需下载" : "Download"
            case .conflict: chinese ? "请检查附件" : "Check files"
            }
        }

        func includes(_ item: Item, source: String, favorites: Set<String>, localFavorites: Bool = false) -> Bool {
            if localFavorites && (source == "local" || source == "project") && !favorites.contains(item.id) {
                return false
            }
            return switch source {
            case "": true
            case "favorites": favorites.contains(item.id)
            case "local": local
            case "project": projectPin != nil
            case "s", "b": item.id.hasPrefix(source)
            default: false
            }
        }
    }

    struct Entry: Identifiable {
        let item: Item
        let pin: FurnitureAssetPin
        let location: Location
        var id: String { item.id }
    }

    private var locations = [BuildingFurnitureKey: Location]()

    init(rows: [FurnitureAssetSummary], pins: [FurnitureAssetPin], placements: [FurniturePlacementInput]) {
        for row in rows where row.assetID.hasPrefix("floe.sh3d.") && row.admission == .ready {
            locations[BuildingFurnitureKey(row)] = .library
        }
        for pin in pins where pin.assetID.hasPrefix("floe.sh3d.") {
            let key = BuildingFurnitureKey(assetID: pin.assetID, version: pin.version)
            if let existing = locations[key], existing != .library {
                locations[key] = .conflict
            } else {
                locations[key] = .project(pin, placed: false)
            }
        }
        for input in placements where input.assetID.hasPrefix("floe.sh3d.") {
            let key = BuildingFurnitureKey(assetID: input.assetID, version: input.assetVersion)
            guard let pin = locations[key]?.projectPin, pin.sourceSHA256 == input.sourceSHA256,
                  pin.dependencySHA256 == input.dependencySHA256 else {
                locations[key] = .conflict
                continue
            }
            locations[key] = .project(pin, placed: true)
        }
    }

    func location(_ item: Item) -> Location {
        locations[BuildingFurnitureKey(assetID: item.assetID, version: item.version)] ?? .remote
    }

    func projectEntries(in items: [Item], search: String) -> [Entry] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        return items.compactMap { item in
            let state = location(item)
            guard let pin = state.projectPin else { return nil }
            let values = [item.zh, item.en, item.category, item.collection, item.artist,
                          item.sourceTitle, item.assetID, item.version]
            guard words.allSatisfy({ word in values.contains { $0.localizedCaseInsensitiveContains(word) } })
            else { return nil }
            return Entry(item: item, pin: pin, location: state)
        }
    }
}
#endif
