// SPDX-License-Identifier: MPL-2.0
import Foundation
#if os(iOS)
import CryptoKit
import UIKit
#endif

/// Bundled models, collection metadata and finishes. Each collection retains its own license.
public enum BuildingResourceCatalog {
    #if os(iOS)
    private static let originals = ["toilet_380", "vanity_800", "bathtub_1700", "wardrobe_1200", "base_cabinet_800",
                                    "writing_desk_1200", "nightstand_450", "coffee_table_900", "bookcase_800"]

    public static func fixture(_ id: String) throws -> URL {
        guard originals.contains(id),
              let file = Bundle.module.url(forResource: id, withExtension: "obj",
                                           subdirectory: "Resources/StarterFurniture/" + id)
        else { throw CocoaError(.fileNoSuchFile) }
        return file
    }

    public static func fixturePreview(_ id: String) -> UIImage? {
        guard originals.contains(id),
              let file = Bundle.module.url(forResource: id, withExtension: "png",
                                           subdirectory: "Resources/StarterFurniture/" + id) else { return nil }
        return UIImage(contentsOfFile: file.path)
    }

    public static func openAssetPreview(_ id: String) -> UIImage? {
        guard ["small_wooden_table_01", "dining_chair_02", "white_plaster_02", "red_brick_03",
"Sofa_01",
               "GothicBed_01",
               "ClassicNightstand_01",
               "wooden_table_02",
               "Shelf_01",
               "modern_coffee_table_01",
               "chinese_sofa",
               "vintage_day_bed",
               "painted_wooden_chair_01",
               "wooden_stool_01",
               "Rockingchair_01",
               "SchoolDesk_01",
               "chinese_chandelier",
               "caged_hanging_light",
               "wooden_cutting_board",
               "brass_pan_01",
               "wooden_bowl_01",
               "wicker_basket_01",
               "long_white_tiles",
               "square_tiled_wall",
               "interior_tiles",
               "terrazzo_tiles",
               "granite_tile_02",
               "marble_01",
               "painted_plaster_wall",
               "rough_linen",
               "wooden_floor_02",
               "herringbone_parquet"].contains(id),
              let path = Bundle.module.url(forResource: id, withExtension: "png",
                                           subdirectory: "Resources/OpenPreviews") else { return nil }
        return UIImage(contentsOfFile: path.path)
    }

    /// The first scene can be drawn with no network or user library. The app
    /// keeps the existing paint if its bundled tile is missing or corrupted.
    public static let whiteWallTile: Data? = {
        guard let url = Bundle.module.url(forResource: "Plaster001_1K-JPG_Color", withExtension: "jpg",
                                          subdirectory: "Resources/WallFinishes"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count == 828790,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()
                == "d3fe43282859ab7293ad41f2fa3c29f02df077e5bc326cf90a65cc588a4ac5a4" else { return nil }
        return data
    }()


    #endif
    public static func collectionDirectory() throws -> URL {
        guard let file = Bundle.module.url(forResource: "collection", withExtension: "json",
                                           subdirectory: "Resources/FurnitureCollection") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return file.deletingLastPathComponent()
    }

    public static func starterArmchairDirectory() throws -> URL {
        guard let directory=Bundle.module.url(forResource:"armchair",withExtension:nil,
            subdirectory:"Resources/StarterFurniture") else{throw CocoaError(.fileNoSuchFile)}
        return directory
    }
}
