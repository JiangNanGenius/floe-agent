// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Synchronous admission and the journal append share one lock. Once sealed,
/// escaped callbacks can no longer write, including after the lease is freed.
final class FloeLinuxProgressGate: @unchecked Sendable {
    typealias Append = @Sendable (String, [String: String]) throws -> Void
    private let lock = NSLock()
    private var append: Append?
    private var firstFailure: (any Error)?
    private var sealed = false

    init(append: @escaping Append) { self.append = append }

    func report(_ note: String, _ payload: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        guard !sealed, firstFailure == nil, let append else { return }
        do { try append(note, payload) }
        catch { firstFailure = error }
    }

    var hasFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return firstFailure != nil
    }

    /// Waits for any admitted callback, rejects all later callbacks and
    /// propagates the first error. Releases the journal closure before return.
    func sealAndCheck() throws {
        lock.lock(); defer { lock.unlock() }
        sealed = true
        append = nil
        if let firstFailure { throw firstFailure }
    }
}
