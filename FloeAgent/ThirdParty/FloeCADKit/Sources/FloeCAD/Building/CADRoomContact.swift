// SPDX-License-Identifier: MPL-2.0
import Foundation

/// A single contact owns at most one terminal action. Once interrupted, no
/// finger from this set may become a replacement drag or copy placement.
nonisolated struct CADRoomContact {
    enum Action: Equatable { case none, tap, preview, finish }
    private var current: (generation: Int, revision: Int)?
    private var moved = false

    mutating func begin(generation: Int, revision: Int) {
        current = (generation, revision)
        moved = false
    }

    mutating func cancel() { current = nil }

    mutating func update(generation: Int, revision: Int, distance: CGFloat, ending: Bool) -> Action {
        guard let current, current.generation == generation, current.revision == revision,
              distance.isFinite else {
            cancel()
            return .none
        }
        if ending { cancel() }
        if distance >= 5 { moved = true }
        if !moved { return ending ? .tap : .none }
        return ending ? .finish : .preview
    }
}
