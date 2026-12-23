import Foundation
import Testing
@testable import FloeLinuxCore

private enum ProbeFailure: Error, Equatable { case append }

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@Test func originalFailureIsPropagatedAndLaterCallbacksAreFenced() throws {
    let attempts = Counter()
    let gate = FloeLinuxProgressGate { _, _ in attempts.increment(); throw ProbeFailure.append }
    gate.report("first", [:]); gate.report("second", [:])
    #expect(gate.hasFailed)
    #expect(attempts.value == 1)
    #expect(throws: ProbeFailure.append) { try gate.sealAndCheck() }
    gate.report("late", [:])
    #expect(attempts.value == 1)
}

@Test func sealWaitsForAlreadyAdmittedAppendAndStopsLateCallbacks() throws {
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let sealed = DispatchSemaphore(value: 0), writes = Counter()
    let gate = FloeLinuxProgressGate { _, _ in
        entered.signal(); _ = release.wait(timeout: .now() + 2); writes.increment()
    }
    DispatchQueue.global().async { gate.report("in flight", [:]) }
    #expect(entered.wait(timeout: .now() + 2) == .success)
    DispatchQueue.global().async { try? gate.sealAndCheck(); sealed.signal() }
    #expect(sealed.wait(timeout: .now() + 0.03) == .timedOut)
    release.signal()
    #expect(sealed.wait(timeout: .now() + 2) == .success)
    gate.report("after terminal", [:])
    #expect(writes.value == 1)
}

@Test func concurrentCallbacksAreSerializedBeforeSeal() throws {
    let writes = Counter()
    let gate = FloeLinuxProgressGate { _, _ in writes.increment() }
    DispatchQueue.concurrentPerform(iterations: 100) { index in gate.report("\(index)", [:]) }
    try gate.sealAndCheck()
    #expect(writes.value == 100)
    DispatchQueue.concurrentPerform(iterations: 100) { index in gate.report("late \(index)", [:]) }
    #expect(writes.value == 100)
}
