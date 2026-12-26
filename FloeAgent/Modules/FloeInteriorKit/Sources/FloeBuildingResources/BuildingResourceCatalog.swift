// SPDX-License-Identifier: MPL-2.0
import Foundation
#if os(iOS)
import CryptoKit
import UIKit
#endif

/// One bundled, unmodified CC0 source package shared by user imports and the
/// native admission qualification. Missing resources are errors, never skips.
public enum BuildingResourceCatalog {
    #if os(iOS)
    public static func openAssetPreview(_ id: String) -> UIImage? {
        guard ["small_wooden_table_01", "dining_chair_02", "white_plaster_02", "red_brick_03"].contains(id),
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
    public static func starterArmchairDirectory() throws -> URL {
        guard let directory=Bundle.module.url(forResource:"armchair",withExtension:nil,
            subdirectory:"Resources/StarterFurniture") else{throw CocoaError(.fileNoSuchFile)}
        return directory
    }
}
