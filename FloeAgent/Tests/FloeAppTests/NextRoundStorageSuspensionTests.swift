#if canImport(UIKit)
import Foundation
import GRDB
import UIKit
import Testing
@testable import FloeApp

@MainActor
private final class StorageLifecycleEvents {
    var values: [String] = []
}

@Suite("RQ26 process storage lifecycle", .serialized)
@MainActor
struct NextRoundStorageSuspensionTests {
    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func postOffMain(_ name: Notification.Name, center: NotificationCenter) {
        let posted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            center.post(name: name, object: nil)
            posted.signal()
        }
        // Keep the main actor occupied until its older callback has actually
        // been queued. The foreground post below then executes synchronously.
        #expect(posted.wait(timeout: .now() + 2) == .success)
    }

    @Test("Queued old background delivery cannot run after foreground resume")
    func oldBackgroundIsFencedByForeground() async {
        let center = NotificationCenter()
        let observer = StorageLifecycleObserver(center: center)
        let events = StorageLifecycleEvents()
        observer.observe(UIApplication.didEnterBackgroundNotification) { events.values.append("background") }
        observer.observe(UIApplication.willEnterForegroundNotification) { events.values.append("foreground") }
        defer { observer.stop() }
        postOffMain(UIApplication.didEnterBackgroundNotification, center: center)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(events.values == ["foreground"])
        await flushMainQueue()
        #expect(events.values == ["foreground"])
    }

    @Test("Stopping observers invalidates their already queued background action")
    func queuedDeliveryAfterStopIsFenced() async {
        let center = NotificationCenter()
        let observer = StorageLifecycleObserver(center: center)
        let events = StorageLifecycleEvents()
        observer.observe(UIApplication.didEnterBackgroundNotification) { events.values.append("background") }
        postOffMain(UIApplication.didEnterBackgroundNotification, center: center)
        observer.stop()
        await flushMainQueue()
        #expect(events.values.isEmpty)
    }

    @Test("Scene focus and temporary inactive overlays do not own process suspension")
    func scenesAndInactiveOverlaysDoNotSuspend() {
        let center = NotificationCenter()
        let observer = StorageLifecycleObserver(center: center)
        let events = StorageLifecycleEvents()
        observer.observe(UIApplication.didEnterBackgroundNotification) { events.values.append("background") }
        observer.observe(UIApplication.willEnterForegroundNotification) { events.values.append("foreground") }
        defer { observer.stop() }
        for name in [UIScene.willDeactivateNotification, UIScene.didActivateNotification,
                     UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            center.post(name: name, object: nil)
        }
        #expect(events.values.isEmpty)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(events.values == ["background", "foreground"])
    }

    @Test func spaceSkipsBackgroundAndRecoversInterruptedRead() async throws {
        let refresh = SpaceLibraryRefresh()
        var calls = 0
        let ignored = try await refresh.read { calls += 1; return 0 }
        #expect(ignored == nil && calls == 0)
        refresh.setActive(true)
        let result = try await refresh.read {
            calls += 1
            if calls == 1 {
                throw DatabaseError(resultCode: .SQLITE_ABORT, message: "Database is suspended",
                                    sql: "BEGIN DEFERRED TRANSACTION")
            }
            return 42
        }
        #expect(result == 42 && calls == 2)
    }

    @Test func spaceDiscardsReadsFromOldSceneOrOlderRequest() async throws {
        let refresh = SpaceLibraryRefresh()
        refresh.setActive(true)
        let interrupted: Int? = try await refresh.read {
            refresh.setActive(false)
            throw DatabaseError(resultCode: .SQLITE_INTERRUPT)
        }
        #expect(interrupted == nil)
        refresh.setActive(true)
        var latest: Int?
        let obsolete = try await refresh.read {
            latest = try await refresh.read { 2 }
            return 1
        }
        #expect(obsolete == nil && latest == 2)
    }

    @Test func spaceBoundsRetriesAndKeepsSQLPrivate() async throws {
        let refresh = SpaceLibraryRefresh()
        refresh.setActive(true)
        for code in [ResultCode.SQLITE_ABORT, .SQLITE_CORRUPT] {
            var attempts = 0
            do {
                let _: Int? = try await refresh.read {
                    attempts += 1
                    throw DatabaseError(resultCode: code, message: "private detail", sql: "BEGIN DEFERRED TRANSACTION")
                }
                Issue.record("A persistent storage error must be reported")
            } catch let error as DatabaseError {
                #expect(error.resultCode == code)
                #expect(attempts == (code == .SQLITE_ABORT ? 2 : 1))
                for reading in [true, false] {
                    let message = SpaceLibraryRefresh.message(error, reading: reading)
                    #expect(!message.contains("BEGIN") && !message.contains("private detail"))
                }
            }
        }
    }
}
#endif
