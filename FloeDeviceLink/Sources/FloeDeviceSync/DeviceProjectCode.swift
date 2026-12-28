// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Human comparison only. Always pass one peer's complete, freshly verified
/// directory. Never persist this map or use a prefix to resolve a project.
public enum DeviceProjectCode {
    /// Nil rejects a malformed directory. A missing key means the individual
    /// row has no safe, unique code. A regrant cannot use the old row's key.
    public static func labels(for directory: [DeviceTaskProject]) -> [DeviceTaskProject: String]? {
        guard directory.count <= 512,
              Set(directory.map(\.projectID)).count == directory.count else { return nil }
        let grants = Set(directory.map(\.grantID))
        let widths = [8, 13, 18] // UUID groups 8, 8-4 and 8-4-4, including separators.
        let ids = directory.map { $0.projectID.uuidString.uppercased() }
        var occurrences: [Substring: Int] = [:]
        for id in ids {
            for width in widths { occurrences[id.prefix(width), default: 0] += 1 }
        }
        var codes: [DeviceTaskProject: String] = [:]
        for (project, id) in zip(directory, ids) {
            guard id != "00000000-0000-0000-0000-000000000000",
                  !grants.contains(project.projectID),
                  let length = widths.first(where: { occurrences[id.prefix($0)] == 1 }) else { continue }
            codes[project] = String(id.prefix(length))
        }
        return codes
    }
}
