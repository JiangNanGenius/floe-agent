// SPDX-License-Identifier: MPL-2.0
import Foundation

extension FurnitureAssetOfflineCopy {
    /// The exact output of makeOfflineCopy. Do not admit extra files found
    /// by enumerating a directory. Use the writer's actual metadata encoding.
    package func expectedSnapshotFiles() throws -> [(path: String, bytes: Int, hash: String)] {
        let stored = FurnitureAssetStoredPin(schemaVersion: 1, pin: pin)
        let data = try FurnitureAssetHashing.canonicalJSON(stored)
        var result: [(path: String, bytes: Int, hash: String)] = [
            ("manifest.json", bundle.manifestBytes.count, bundle.manifestSHA256),
            ("pin.json", data.count, FurnitureAssetHashing.sha256Hex(data))
        ]
        for file in bundle.allFiles {
            result.append((file.relativePath, file.byteCount, file.sha256))
        }
        return result
    }
}
