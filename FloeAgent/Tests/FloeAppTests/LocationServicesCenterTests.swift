// FloeAppTests — LocationServicesCenter behavior.
//
// A controllable driver stands in for Core Location: no real permission sheet,
// GPS, background session or Simulator TCC is touched. The tests exercise the
// actual production service decisions (authorization wait, request identity,
// timeout, cancellation, background assist lifecycle) and the real
// `apple.location.current` tool seam.
//
// The suite is serialized because the tool-seam cases temporarily swap the
// shared service through `setSharedForTesting`; Swift Testing can interleave
// otherwise-independent async tests even on the main actor.

#if canImport(UIKit) && canImport(CoreLocation)
import CoreLocation
import FloeToolboxUtilities
import AVFAudio
import Foundation
import Testing
import FloeCore
import FloeTools
@testable import FloeApp

@MainActor
private final class FakeLocationDriver: ForegroundHeadingDriving, NavigationLocationDriving {
    var hasCompass = true
    private(set) var headingStarts = 0
    private(set) var headingStops = 0
    private(set) var headingCallback: (@MainActor (ForegroundHeading?) -> Void)?
    func startHeadingUpdates(id: UUID, receive: @escaping @MainActor (ForegroundHeading?) -> Void) -> Bool {
        guard hasCompass, foregroundID == id else { return false }
        headingStarts += 1
        headingCallback = receive
        return true
    }
    func stopHeadingUpdates(id: UUID) {
        guard foregroundID == id else { return }
        headingStops += 1
        headingCallback = nil
    }

    private(set) var foregroundID: UUID?
    private(set) var navigationID: UUID?
    private(set) var navigationCallback: (@MainActor (NavigationLocationEvent) -> Void)?

    func startForegroundUpdates(id: UUID) { foregroundID = id }
    func stopForegroundUpdates(id: UUID) {
        if foregroundID == id { foregroundID = nil }
    }

    func startNavigationUpdates(id: UUID, driving: Bool,
                                receive: @escaping @MainActor (NavigationLocationEvent) -> Void) -> Bool {
        guard navigationID == nil else { return false }
        navigationID = id
        navigationCallback = receive
        return true
    }

    func stopNavigationUpdates(id: UUID) {
        guard navigationID == id else { return }
        navigationID = nil
        navigationCallback = nil
    }

    private var storedAuthorizationStatus: CLAuthorizationStatus
    private var storedLocationServicesEnabled = true
    var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
    var onEvent: (@MainActor (LocationDriverEvent) -> Void)?

    /// Counts real "system reads". The shared production service must not
    /// consult CoreLocation during construction or an idle, no-work reconcile.
    private(set) var authorizationStatusReadCount = 0
    private(set) var locationServicesEnabledReadCount = 0

    var authorizationStatus: CLAuthorizationStatus {
        get {
            authorizationStatusReadCount += 1
            return storedAuthorizationStatus
        }
        set { storedAuthorizationStatus = newValue }
    }

    var locationServicesEnabled: Bool {
        get {
            locationServicesEnabledReadCount += 1
            return storedLocationServicesEnabled
        }
        set { storedLocationServicesEnabled = newValue }
    }

    private(set) var authorizationRequestCount = 0
    private(set) var startedFixIDs: [UInt64] = []
    private(set) var cancelledFixIDs: [UInt64] = []
    /// Models the real request-scoped manager: once a fix delivered, a late
    /// cancel is a no-op and is not counted as a cancellation of live work.
    private var liveFixIDs: Set<UInt64> = []
    private(set) var prepareCount = 0
    private(set) var beginUpdatesCount = 0
    private(set) var endUpdatesCount = 0
    private(set) var teardownCount = 0
    var prepareSucceeds = true

    init(status: CLAuthorizationStatus) {
        storedAuthorizationStatus = status
    }

    func requestWhenInUseAuthorization() {
        authorizationRequestCount += 1
    }

    func startOneShotFix(id: UInt64) {
        startedFixIDs.append(id)
        liveFixIDs.insert(id)
    }

    func cancelOneShotFix(id: UInt64) {
        guard liveFixIDs.remove(id) != nil else { return }
        cancelledFixIDs.append(id)
    }

    func prepareBackgroundActivity() -> Bool {
        prepareCount += 1
        return prepareSucceeds
    }

    func beginCoarseUpdates() { beginUpdatesCount += 1 }
    func endCoarseUpdates() { endUpdatesCount += 1 }
    func teardownBackgroundActivity() { teardownCount += 1 }

    // MARK: - Test controls

    func deliverAuthorization(_ status: CLAuthorizationStatus) {
        storedAuthorizationStatus = status
        onEvent?(.authorizationChanged(status))
    }

    func deliverFix(id: UInt64, location: SendableLocation) {
        // A real delegate only fires once; the id leaves the live set either
        // way so a later cancel is correctly a no-op.
        liveFixIDs.remove(id)
        onEvent?(.oneShotResult(id: id, result: .success(location)))
    }

    func failFix(id: UInt64) {
        liveFixIDs.remove(id)
        onEvent?(.oneShotResult(id: id, result: .failure(.unavailable("no fix"))))
    }

    func deliverCoarseFix(_ location: SendableLocation) {
        onEvent?(.coarseLocationUpdate(location))
    }

    func failUpdates() {
        onEvent?(.coarseUpdatesFailed)
    }
}

@Suite("FloeApp.LocationServicesCenter", .serialized)
@MainActor
struct LocationServicesCenterTests {
    private func makeService(
        status: CLAuthorizationStatus,
        fixTimeout: TimeInterval = 15,
        authorizationWaitTimeout: TimeInterval = 10
    ) -> (LocationServicesCenter, FakeLocationDriver) {
        let driver = FakeLocationDriver(status: status)
        let service = LocationServicesCenter(
            driver: driver,
            fixTimeout: fixTimeout,
            authorizationWaitTimeout: authorizationWaitTimeout
        )
        // The service starts without touching CoreLocation; the status read is
        // what a real first-rendered launch / Settings open performs.
        service.refreshAuthorizationStatus()
        return (service, driver)
    }

    /// Bounded wait for a cooperatively scheduled state change; never a fixed
    /// guess about how many run-loop turns an await needs.
    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                Issue.record("condition not met within \(timeout)s")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A real scene reported foreground, so the system sheet may be shown.
    private func enterForeground(_ service: LocationServicesCenter) {
        service.applyBackgroundLocationInputs(
            supportEnabled: false, workEligible: false, fullyBackgroundScene: false
        )
    }

    private func sample(
        latitude: Double = -33.86,
        longitude: Double = 151.20,
        accuracy: Double = 65,
        timestamp: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> SendableLocation {
        SendableLocation(
            latitude: latitude,
            longitude: longitude,
            accuracy: accuracy,
            timestamp: timestamp
        )
    }

    @Test func speedCompassIsScopedToTheVisibleMeterNotTheNavigationLease() throws {
        let driver = FakeLocationDriver(status: .authorizedWhenInUse)
        let service = LocationServicesCenter(driver: driver)
        enterForeground(service)
        let map = UUID(), meter = UUID(), second = UUID(), navigation = UUID()
        service.beginForegroundObservation(owner: map)
        let stream = try #require(driver.foregroundID)
        let started = service.beginNavigationObservation(owner: navigation, driving: true) { _ in }
        #expect(started && driver.headingStarts == 0)
        service.beginForegroundObservation(owner: meter, includeCompass: true)
        service.beginForegroundObservation(owner: second, includeCompass: true)
        #expect(driver.foregroundID == stream && driver.headingStarts == 1)
        let old = try #require(driver.headingCallback)
        let sample = ForegroundHeading(magnetic: 0, trueNorth: 3, accuracy: 1, timestamp: .now)
        old(sample)
        #expect(service.foregroundHeading == sample)
        service.endForegroundObservation(owner: second)
        #expect(driver.headingStops == 0)
        service.endForegroundObservation(owner: meter)
        #expect(driver.headingStops == 1 && service.foregroundHeading == nil)
        #expect(driver.foregroundID == stream && driver.navigationID == navigation)
        service.beginForegroundObservation(owner: meter, includeCompass: true)
        old(.init(magnetic: 90, trueNorth: 95, accuracy: 2, timestamp: .now))
        #expect(service.foregroundHeading == nil)
        driver.headingCallback?(.init(magnetic: 190, trueNorth: 193, accuracy: 2, timestamp: .now))
        #expect(service.foregroundHeading?.magnetic == 190)
        service.applyBackgroundLocationInputs(supportEnabled: false, workEligible: false, fullyBackgroundScene: true)
        #expect(driver.headingStops == 2 && service.foregroundHeading == nil)
        enterForeground(service)
        #expect(driver.headingStarts == 3)
        driver.authorizationStatus = .denied
        service.refreshAuthorizationStatus()
        #expect(driver.headingStops == 3 && driver.headingCallback == nil)
        #expect(service.foregroundHeading == nil)
    }

    @Test func noCompassStillAllowsForegroundLocation() throws {
        let driver = FakeLocationDriver(status: .authorizedWhenInUse)
        driver.hasCompass = false
        let service = LocationServicesCenter(driver: driver)
        enterForeground(service)
        let meter = UUID()
        service.beginForegroundObservation(owner: meter, includeCompass: true)
        let id = try #require(driver.foregroundID)
        driver.onEvent?(.foregroundLocation(id: id, value: sample(timestamp: .now)))
        #expect(service.compassUnavailable && service.foregroundState == .active)
        service.endForegroundObservation(owner: meter)
        #expect(!service.compassUnavailable && driver.headingStops == 0)
    }

    @Test("A status refresh reads service availability once, even during an authorization change")
    func oneAvailabilityReadPerRefresh() throws {
        let driver = FakeLocationDriver(status: .authorizedWhenInUse)
        let service = LocationServicesCenter(driver: driver)
        enterForeground(service)
        service.refreshAuthorizationStatus()
        #expect(driver.locationServicesEnabledReadCount == 1)

        let owner = UUID()
        service.beginForegroundObservation(owner: owner)
        let first = try #require(driver.foregroundID)
        driver.onEvent?(.foregroundLocation(id: first, value: sample(timestamp: Date())))
        #expect(service.foregroundLocation != nil)
        service.applyBackgroundLocationInputs(supportEnabled: true, workEligible: true, fullyBackgroundScene: false)
        let route = UUID()
        var losses = 0
        let began = service.beginNavigationObservation(owner: route, driving: false) { event in
            if case .permissionLost = event { losses += 1 }
        }
        #expect(began)
        #expect(driver.navigationID == route)
        #expect(service.backgroundState == .ready)

        func refreshOnce() {
            let before = driver.locationServicesEnabledReadCount
            service.refreshAuthorizationStatus()
            #expect(driver.locationServicesEnabledReadCount == before + 1)
        }
        driver.authorizationStatus = .authorizedAlways
        refreshOnce()
        #expect(service.authorizationStatus == .authorizedAlways)
        #expect(driver.foregroundID == first && driver.navigationID == route)
        #expect(losses == 0)

        // Same authorization enum, system switch changed. All three consumers
        // must stop before refresh returns, with no wait for a delegate event.
        driver.locationServicesEnabled = false
        refreshOnce()
        #expect(driver.foregroundID == nil && service.foregroundLocation == nil)
        #expect(service.foregroundState == .servicesDisabled)
        #expect(driver.navigationID == nil && losses == 1)
        #expect(service.backgroundState == .unavailable && driver.teardownCount == 1)
        driver.locationServicesEnabled = true
        refreshOnce()
        let next = try #require(driver.foregroundID)
        #expect(next != first && service.foregroundState == .locating)
        #expect(driver.navigationID == nil && losses == 1)
        #expect(service.backgroundState == .ready)
        driver.onEvent?(.foregroundLocation(id: first, value: sample(timestamp: Date())))
        #expect(service.foregroundLocation == nil)
        driver.onEvent?(.foregroundLocation(id: next, value: sample(timestamp: Date())))
        #expect(service.foregroundLocation != nil)
        driver.authorizationStatus = .denied
        refreshOnce()
        #expect(service.foregroundLocation == nil && driver.foregroundID == nil)
        #expect(service.foregroundState == .denied && service.backgroundState == .unavailable)
        #expect(driver.authorizationRequestCount == 0)
    }

    @Test("Foreground and navigation callbacks cannot reuse a previous refresh's positive answer")
    func locationCallbacksRecheckAvailability() throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        service.beginForegroundObservation(owner: UUID())
        let id = try #require(driver.foregroundID)
        var fixes = 0, losses = 0
        let began = service.beginNavigationObservation(owner: UUID(), driving: false) { event in
            switch event {
            case .permissionLost: losses += 1
            case .fix: fixes += 1
            case .waiting: break
            }
        }
        #expect(began)
        let callback = try #require(driver.navigationCallback)
        let before = driver.locationServicesEnabledReadCount
        driver.locationServicesEnabled = false
        let value = sample(timestamp: Date())
        driver.onEvent?(.foregroundLocation(id: id, value: value))
        #expect(service.foregroundLocation == nil)
        #expect(driver.locationServicesEnabledReadCount > before)
        callback(.fix(value))
        #expect(fixes == 0 && losses == 1)
        #expect(driver.navigationID == nil)
        driver.locationServicesEnabled = true
        callback(.fix(value))
        #expect(fixes == 0 && losses == 1)
    }

    @Test("Turning off services drains the existing fix during the same refresh")
    func refreshDrainsFixOnDisable() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        let request = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let id = try #require(driver.startedFixIDs.first)
        let before = driver.locationServicesEnabledReadCount
        driver.locationServicesEnabled = false
        service.refreshAuthorizationStatus()
        #expect(driver.locationServicesEnabledReadCount == before + 1)
        #expect(driver.cancelledFixIDs.contains(id))
        driver.deliverFix(id: id, location: sample(timestamp: Date()))
        guard case .failure(let error) = await request.result else {
            Issue.record("A late callback must not resurrect a disabled request")
            return
        }
        #expect(error as? FloeError == .validationFailed("Location Services are disabled"))
    }

    @Test("Continuous location waits through an unknown fix but stops on denied access")
    func continuousFailureClassification() {
        #expect(!CoreLocationDriver.shouldStopCoarseUpdates(after:
            NSError(domain: kCLErrorDomain, code: CLError.Code.locationUnknown.rawValue)))
        #expect(CoreLocationDriver.shouldStopCoarseUpdates(after:
            NSError(domain: kCLErrorDomain, code: CLError.Code.denied.rawValue)))
        #expect(CoreLocationDriver.shouldStopCoarseUpdates(after:
            NSError(domain: "test.unrelated", code: CLError.Code.locationUnknown.rawValue)))
    }

    private func activateBackgroundUpdates(_ service: LocationServicesCenter) {
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
    }

    @Test("The explicit location tool consumes a fresh background fix with its actual accuracy")
    func toolConsumesBackgroundFix() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        activateBackgroundUpdates(service)
        driver.deliverCoarseFix(sample(accuracy: 3_000, timestamp: Date()))
        let output = try await AppleCurrentLocationTool(locationService: service).execute(
            AppleCurrentLocationTool.Arguments(),
            context: ToolContext(runID: UUID(), cancellation: CancellationToken())
        )
        #expect(output.exitStatus == 0)
        #expect(output.summary.contains("latitude=-33.86"))
        #expect(output.summary.contains("accuracyMeters=3000.0"))
        #expect(driver.startedFixIDs.isEmpty)
        #expect(service.backgroundState == .active)
    }

    @Test("Stale, invalid and future background fixes cannot replace a new one-shot", arguments: [
        SendableLocation(latitude: -33, longitude: 151, accuracy: 3_000,
                         timestamp: Date(timeIntervalSince1970: 1_700_000_000)),
        SendableLocation(latitude: 91, longitude: 151, accuracy: 3_000, timestamp: Date()),
        SendableLocation(latitude: -33, longitude: 151, accuracy: -1, timestamp: Date()),
        SendableLocation(latitude: -33, longitude: 151, accuracy: 3_000,
                         timestamp: Date().addingTimeInterval(3_600))
    ])
    func invalidBackgroundFixRequiresOneShot(_ invalid: SendableLocation) async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        activateBackgroundUpdates(service)
        driver.deliverCoarseFix(invalid)
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let id = try #require(driver.startedFixIDs.first)
        let expected = sample(latitude: 12, longitude: 34, accuracy: 75, timestamp: Date())
        driver.deliverFix(id: id, location: expected)
        #expect(try await task.value == expected)
    }

    @Test("A callback after the background owner stops is not a current fix")
    func stoppedBackgroundFixIsIgnored() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        activateBackgroundUpdates(service)
        enterForeground(service)
        driver.deliverCoarseFix(sample(timestamp: Date()))
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let id = try #require(driver.startedFixIDs.first)
        let expected = sample(latitude: 20, longitude: 21, timestamp: Date())
        driver.deliverFix(id: id, location: expected)
        #expect(try await task.value == expected)
    }

    @Test("Turning Precise Location off discards a previously cached precise fix")
    func reducedAccuracyDoesNotExposeOldPreciseFix() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        activateBackgroundUpdates(service)
        driver.deliverCoarseFix(sample(accuracy: 10, timestamp: Date()))
        driver.accuracyAuthorization = .reducedAccuracy
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let id = try #require(driver.startedFixIDs.first)
        let approximate = sample(latitude: -34, longitude: 151, accuracy: 5_000, timestamp: Date())
        driver.deliverFix(id: id, location: approximate)
        #expect(try await task.value == approximate)
    }

    @Test("Revocation or disabled location services blocks a cached fix", arguments: [false, true])
    func unavailableAuthorizationNeverReturnsCachedFix(disableServices: Bool) async {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        activateBackgroundUpdates(service)
        driver.deliverCoarseFix(sample(timestamp: Date()))
        if disableServices { driver.locationServicesEnabled = false }
        else { driver.deliverAuthorization(.denied) }
        let result = await Task { try await service.currentLocation() }.result
        guard case .failure(let error) = result else {
            Issue.record("cached coordinates must not bypass current authorization")
            return
        }
        #expect(error as? FloeError == .validationFailed(disableServices
            ? "Location Services are disabled" : "Location permission was denied"))
        #expect(driver.startedFixIDs.isEmpty)
    }

    @Test("An already cancelled read cannot return a cached position")
    func cancelledReadCannotReturnCachedFix() async {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        activateBackgroundUpdates(service)
        driver.deliverCoarseFix(sample(timestamp: Date()))
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.currentLocation()
        }.result
        guard case .failure(let error) = result else {
            Issue.record("cancelled read must not return a cached position")
            return
        }
        #expect(error as? FloeError == .cancelled)
        #expect(driver.startedFixIDs.isEmpty)
    }

    // MARK: - Authorization

    @Test("The initial prompt is asked at most once and never after a denial")
    func initialPromptIsAskedOnce() {
        let (service, driver) = makeService(status: .notDetermined)
        enterForeground(service)
        service.requestInitialAuthorizationIfNeeded()
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 1)

        driver.deliverAuthorization(.denied)
        #expect(service.authorizationStatus == .denied)
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 1)

        // The Settings status read never prompts, even when it changes state.
        service.refreshAuthorizationStatus()
        #expect(driver.authorizationRequestCount == 1)
    }

    @Test("A one-shot waits for the permission answer before asking for a fix")
    func oneShotWaitsForAuthorization() async throws {
        let (service, driver) = makeService(status: .notDetermined)
        enterForeground(service)
        let expected = sample()
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.authorizationRequestCount == 1 }
        // The GPS request must not start while the permission sheet is
        // unanswered; the authorization wait is separate from the fix timeout.
        #expect(driver.startedFixIDs.isEmpty)

        driver.deliverAuthorization(.authorizedWhenInUse)
        try await waitUntil { driver.startedFixIDs.count == 1 }
        driver.deliverFix(id: driver.startedFixIDs[0], location: expected)
        let value = try await task.value
        #expect(value == expected)
        #expect(driver.startedFixIDs.count == 1)
    }

    @Test("A denied answer fails the one-shot honestly without a GPS request")
    func deniedAuthorizationFailsHonestly() async throws {
        let (service, driver) = makeService(status: .notDetermined)
        enterForeground(service)
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.authorizationRequestCount == 1 }
        driver.deliverAuthorization(.denied)
        let result = await task.result
        guard case .failure(let error) = result else {
            Issue.record("expected an honest permission failure")
            return
        }
        #expect(error as? FloeError == .validationFailed("Location permission was denied"))
        #expect(driver.startedFixIDs.isEmpty)
    }

    @Test("An unanswered permission wait is bounded, not a hang")
    func unansweredAuthorizationIsBounded() async throws {
        let (service, driver) = makeService(
            status: .notDetermined,
            authorizationWaitTimeout: 0.05
        )
        enterForeground(service)
        let result = await Task { try await service.currentLocation() }.result
        guard case .failure(let error) = result else {
            Issue.record("expected an unanswered-permission failure")
            return
        }
        #expect(error as? FloeError == .validationFailed("Location permission was not answered in time"))
        #expect(driver.startedFixIDs.isEmpty)
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 1)
    }

    // MARK: - Request identity, cancellation, timeout

    @Test("A cancelled request's late result cannot complete the next request")
    func staleResultCannotCompleteNewRequest() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        let first = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let firstID = driver.startedFixIDs[0]
        first.cancel()
        try await waitUntil { driver.cancelledFixIDs.contains(firstID) }

        let second = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 2 }
        let secondID = driver.startedFixIDs[1]
        #expect(firstID != secondID)

        // A slow delegate from the cancelled request arrives late.
        driver.deliverFix(id: firstID, location: sample(latitude: 1, longitude: 1))
        let firstResult = await first.result
        guard case .failure = firstResult else {
            Issue.record("the cancelled request must not resolve as a success")
            return
        }
        let expected = sample(latitude: 2, longitude: 3, accuracy: 120)
        driver.deliverFix(id: secondID, location: expected)
        let secondValue = try await second.value
        #expect(secondValue == expected)
    }

    @Test("A pre-cancelled request never reaches the driver")
    func preCancelledRequestNeverStarts() async {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        let task = Task { try await service.currentLocation() }
        task.cancel()
        let result = await task.result
        guard case .failure = result else {
            Issue.record("a pre-cancelled request must not succeed")
            return
        }
        #expect(driver.startedFixIDs.isEmpty)
    }

    @Test("A fix timeout resumes once, cleans up, and a retry is a fresh request")
    func timeoutThenRetry() async throws {
        let (service, driver) = makeService(
            status: .authorizedWhenInUse,
            fixTimeout: 0.05
        )
        enterForeground(service)
        let first = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let firstID = driver.startedFixIDs[0]
        let firstResult = await first.result
        guard case .failure(let error) = firstResult else {
            Issue.record("expected a timeout failure")
            return
        }
        #expect(error as? FloeError == .syncUnavailable(
            "Location did not become available within 0.05 seconds"
        ))
        #expect(driver.cancelledFixIDs.contains(firstID))

        // A fix arriving after the timeout is stale and must not resolve
        // anything, let alone the next request.
        driver.deliverFix(id: firstID, location: sample(latitude: 9, longitude: 9))

        let second = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 2 }
        let expected = sample(latitude: 5, longitude: 6, accuracy: 80)
        driver.deliverFix(id: driver.startedFixIDs[1], location: expected)
        let secondValue = try await second.value
        #expect(secondValue == expected)
    }

    // MARK: - Background assist lifecycle

    @Test("A foreground preparation becomes an active coarse assist in the background")
    func foregroundPrepareThenBackgroundActivate() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        #expect(service.backgroundState == .ready)
        #expect(driver.prepareCount == 1)
        #expect(driver.beginUpdatesCount == 0)

        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .active)
        #expect(driver.beginUpdatesCount == 1)
        #expect(driver.prepareCount == 1)
    }

    @Test("Work appearing only after the app is already backgrounded never fakes a session")
    func coldBackgroundWorkDoesNotPrepare() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .idle)
        #expect(driver.prepareCount == 0)
        #expect(driver.beginUpdatesCount == 0)
    }

    @Test("Foreground return stops updates and the session, then re-arms in the foreground")
    func foregroundReturnStopsThenRearms() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        #expect(service.backgroundState == .ready)
        #expect(driver.endUpdatesCount == 1)
        #expect(driver.teardownCount == 1)
        // Re-armed for the next exit while the user is back in the app.
        #expect(driver.prepareCount == 2)
    }

    @Test("Last work ending or support turning off stops the assist immediately")
    func workOrSupportEndStopsAssist() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .active)

        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: false, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .idle)
        #expect(driver.endUpdatesCount == 1)
        #expect(driver.teardownCount == 1)

        // Support itself off (all existing capability flags off).
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: false, workEligible: true, fullyBackgroundScene: false
        )
        #expect(service.backgroundState == .idle)
        #expect(driver.prepareCount == 2) // foreground arms only, never a session while off
    }

    @Test("A revoked permission clears an active assist and never retries by itself")
    func revokedAuthorizationClearsAssist() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .active)

        driver.deliverAuthorization(.denied)
        #expect(service.authorizationStatus == .denied)
        #expect(service.backgroundState == .unavailable)
        #expect(driver.endUpdatesCount == 1)
        #expect(driver.teardownCount == 1)

        // Re-applying the same inputs cannot prepare a session again while the
        // permission is revoked.
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        #expect(service.backgroundState == .unavailable)
        #expect(driver.prepareCount == 1)
    }

    @Test("A coarse-update failure is reported once without an automatic retry")
    func updatesFailureIsHonest() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        driver.failUpdates()
        #expect(service.backgroundState == .unavailable)
        #expect(driver.endUpdatesCount == 1)
        #expect(driver.teardownCount == 1)
        #expect(driver.prepareCount == 1)
    }

    @Test("A missing background capability is an honest unavailable, not a success")
    func missingBackgroundCapabilityIsHonest() {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        driver.prepareSucceeds = false
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        #expect(service.backgroundState == .unavailable)
        #expect(driver.beginUpdatesCount == 0)
    }

    @Test("Turning support off never cancels a valid in-flight one-shot")
    func supportOffKeepsInFlightFix() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }

        service.applyBackgroundLocationInputs(
            supportEnabled: false, workEligible: true, fullyBackgroundScene: false
        )
        #expect(service.backgroundState == .idle)
        #expect(driver.teardownCount == 1)

        let expected = sample(latitude: 7, longitude: 8, accuracy: 90)
        driver.deliverFix(id: driver.startedFixIDs[0], location: expected)
        let value = try await task.value
        #expect(value == expected)
        #expect(driver.cancelledFixIDs.isEmpty)
    }

    @Test("Blank planner and reactivation defer location reads, route work still checks permission")
    func navigationDefersOnlyEmptyPlanner() {
        let driver = FakeLocationDriver(status: .denied)
        let service = LocationServicesCenter(driver: driver)
        let planner = ToolboxNavigationSession(location: service)
        let first = UUID()
        let second = UUID()
        planner.showPlanner(first)
        planner.refreshAuthorization()
        planner.setMode(.walking)
        planner.hidePlanner(first)
        planner.showPlanner(second)
        #expect(driver.authorizationStatusReadCount == 0)
        #expect(driver.locationServicesEnabledReadCount == 0)
        #expect(driver.authorizationRequestCount == 0)

        let stop = ToolboxTripStop(place: .init(id: "test", name: "Test", latitude: 1, longitude: 1,
                                                userPin: true), behavior: .visit)
        planner.prepare(ToolboxTripDraft(origin: nil, stops: [stop], mode: .walking))
        #expect(driver.authorizationStatusReadCount > 0)
        #expect(service.authorizationStatus == .denied)
        let reads = driver.authorizationStatusReadCount
        planner.hidePlanner(second)
        planner.showPlanner(first)
        #expect(driver.authorizationStatusReadCount > reads)
        #expect(driver.authorizationRequestCount == 0)
        #expect(driver.startedFixIDs.isEmpty)
        planner.hidePlanner(first)
    }

    @Test("Transit previews have no live turns, arrival estimate or speech, even on repeat")
    func transitPreviewCannotBecomeLiveGuidance() {
        let driver = FakeLocationDriver(status: .authorizedWhenInUse)
        let session = ToolboxNavigationSession(location: LocationServicesCenter(driver: driver))
        let destination = ToolboxTripStop(place: .init(id: "station", name: "Station", latitude: 1, longitude: 1,
                                                      userPin: true), behavior: .visit)
        session.prepare(.init(origin: nil, stops: [destination], mode: .transit))
        #expect(session.phase == .preview)
        #expect(session.activeJourney == nil)
        #expect(session.liveFix == nil && session.liveProgress == nil && session.readout == nil)
        session.repeatInstruction()
        session.toggleMute()
        session.repeatInstruction()
        #expect(session.muted && !session.active)
        #expect(driver.navigationID == nil && driver.authorizationRequestCount == 0)
    }

    @Test("Navigation audio notifications can arrive outside the main actor")
    func navigationAudioBackgroundNotifications() async throws {
        let center = NotificationCenter()
        let voice = ToolboxNavigationVoice(center: center)
        for began in [true, false] {
            let postedOffMain = await Task.detached {
                let offMain = !Thread.isMainThread
                center.post(name: AVAudioSession.routeChangeNotification, object: nil,
                            userInfo: [AVAudioSessionRouteChangeReasonKey:
                                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
                let type: AVAudioSession.InterruptionType = began ? .began : .ended
                center.post(name: AVAudioSession.interruptionNotification, object: nil,
                            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
                return offMain
            }.value
            #expect(postedOffMain)
            for _ in 0..<100 where voice.interrupted != began {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(voice.interrupted == began)
        }
    }

    @Test("Construction and idle no-work inputs perform no CoreLocation reads")
    func deferredStartupDoesNotTouchCoreLocation() {
        let driver = FakeLocationDriver(status: .authorizedWhenInUse)
        let service = LocationServicesCenter(driver: driver)
        // Constructing the service never touches CoreLocation.
        #expect(driver.authorizationStatusReadCount == 0)
        #expect(driver.locationServicesEnabledReadCount == 0)

        // Root's initial scene-phase reconciles, before persistence readiness
        // and before any real work exists: still no CoreLocation reads.
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: false, fullyBackgroundScene: true
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: false, fullyBackgroundScene: false
        )
        #expect(driver.authorizationStatusReadCount == 0)
        #expect(driver.locationServicesEnabledReadCount == 0)
        #expect(service.backgroundState == .idle)

        // Only the explicit first-rendered-launch / Settings read starts the
        // CoreLocation work.
        service.refreshAuthorizationStatus()
        #expect(driver.authorizationStatusReadCount == 1)
        #expect(service.authorizationStatus == .authorizedWhenInUse)
    }

    // MARK: - Permission requestability

    @Test("A background call without permission gives guidance and never burns the first prompt")
    func backgroundCallWithoutPermissionKeepsPrompt() async throws {
        let (service, driver) = makeService(status: .notDetermined)
        service.applyBackgroundLocationInputs(
            supportEnabled: false, workEligible: false, fullyBackgroundScene: true
        )
        let result = await Task { try await service.currentLocation() }.result
        guard case .failure(let error) = result else {
            Issue.record("a background call cannot present a permission sheet")
            return
        }
        #expect(error as? FloeError == .validationFailed(
            "Location access is not allowed yet. Open Floe and allow location access, then try again."
        ))
        #expect(driver.authorizationRequestCount == 0)
        #expect(driver.startedFixIDs.isEmpty)
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 0)

        // The next real foreground launch still gets its one prompt.
        enterForeground(service)
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 1)
    }

    @Test("An authorized background call without a prepared session fails clearly")
    func backgroundCallWithoutPreparedSessionIsHonest() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        // Work is eligible and the app is backgrounded, but no foreground
        // preparation ever happened (cold/background start): no session.
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .idle)

        let result = await Task { try await service.currentLocation() }.result
        guard case .failure(let error) = result else {
            Issue.record("a background call without a prepared session cannot succeed")
            return
        }
        #expect(error as? FloeError == .validationFailed(
            "Background location is unavailable for this task. Keep Floe open while it runs and try again."
        ))
        #expect(driver.startedFixIDs.isEmpty)
    }

    @Test("Global Location Services off never consumes the first prompt")
    func locationServicesOffKeepsPrompt() {
        let (service, driver) = makeService(status: .notDetermined)
        driver.locationServicesEnabled = false
        enterForeground(service)
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 0)

        driver.locationServicesEnabled = true
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 1)
    }

    @Test("Revocation resolves the in-flight fix and a late success cannot resurrect it")
    func revocationResolvesInFlightFix() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        let task = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let fixID = driver.startedFixIDs[0]

        driver.deliverAuthorization(.denied)
        let result = await task.result
        guard case .failure(let error) = result else {
            Issue.record("revoked permission must not report a fix")
            return
        }
        #expect(error as? FloeError == .validationFailed("Location permission was denied"))
        #expect(driver.cancelledFixIDs.contains(fixID))

        // A slow delegate result from the request-scoped manager arrives after
        // the revocation: ignored, exactly once, with no second continuation.
        driver.deliverFix(id: fixID, location: sample(latitude: 4, longitude: 4))
        let settled = await task.result
        if case .success = settled {
            Issue.record("a late success resurrected a revoked request")
        }
    }

    @Test("Refreshing authorization drains an existing fix even without a delegate event")
    func refreshedRevocationDrainsFix() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        let request = Task { try await service.currentLocation() }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        let requestID = driver.startedFixIDs[0]
        driver.authorizationStatus = .denied
        service.refreshAuthorizationStatus()
        guard case .failure(let error) = await request.result else {
            Issue.record("Refreshed revocation must end the active request")
            return
        }
        #expect(error as? FloeError == .validationFailed("Location permission was denied"))
        #expect(driver.cancelledFixIDs.contains(requestID))
        driver.deliverFix(id: requestID, location: sample())
        #expect(service.authorizationStatus == .denied)
    }

    // MARK: - Production tool seam

    #if DEBUG
    @Test("A background one-shot completes and the real tool keeps its output shape")
    func backgroundToolOutputShape() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)

        // Foreground: active work prepares the session. Background: coarse
        // updates keep it honest without any timer.
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: false
        )
        service.applyBackgroundLocationInputs(
            supportEnabled: true, workEligible: true, fullyBackgroundScene: true
        )
        #expect(service.backgroundState == .active)

        let expected = sample(
            latitude: -33.87,
            longitude: 151.21,
            accuracy: 2_500, // approximate (reduced-accuracy) fix is reported as-is
            timestamp: Date(timeIntervalSince1970: 1_700_000_100)
        )
        let runID = UUID()
        let conversationID = UUID()
        let task = Task {
            try await AppleCurrentLocationTool(locationService: service).execute(
                AppleCurrentLocationTool.Arguments(),
                context: ToolContext(
                    runID: runID,
                    cancellation: CancellationToken(),
                    conversationID: conversationID
                )
            )
        }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        driver.deliverFix(id: driver.startedFixIDs[0], location: expected)
        let output = try await task.value

        // Same identity and output shape as before the fix: the existing
        // weather/search tools consume this line inside the SAME task.
        #expect(AppleCurrentLocationTool.name == "apple.location.current")
        #expect(output.exitStatus == 0)
        #expect(output.summary.hasPrefix("status=ok "))
        #expect(output.summary.contains("latitude=-33.87"))
        #expect(output.summary.contains("longitude=151.21"))
        #expect(output.summary.contains("accuracyMeters=2500.0"))
        #expect(output.summary.contains("timestamp="))
        // The one-shot never disturbed the background assist.
        #expect(service.backgroundState == .active)
        #expect(driver.teardownCount == 0)
    }

    @Test("The tool reports an honest failure instead of a fabricated fix")
    func toolFailureIsHonest() async {
        let (service, driver) = makeService(status: .denied)

        let result = await Task {
            try await AppleCurrentLocationTool(locationService: service).execute(
                AppleCurrentLocationTool.Arguments(),
                context: ToolContext(runID: UUID(), cancellation: CancellationToken())
            )
        }.result
        guard case .failure(let error) = result else {
            Issue.record("a denied permission must not produce a fix")
            return
        }
        #expect(error as? FloeError == .validationFailed("Location permission was denied"))
        #expect(driver.startedFixIDs.isEmpty)
    }

    // MARK: - Temporary chat: existing authorization only, never a prompt

    @Test("A conversational temporary-chat read with existing authorization returns the fix without any prompt")
    func temporaryReadUsesExistingAuthorizationWithoutPrompt() async throws {
        let (service, driver) = makeService(status: .authorizedWhenInUse)
        enterForeground(service)
        let expected = sample()
        let task = Task {
            try await AppleCurrentLocationTool(locationService: service).execute(
                AppleCurrentLocationTool.Arguments(),
                context: ToolContext(
                    runID: UUID(),
                    publicWebOnly: true,
                    cancellation: CancellationToken(),
                    temporaryReadOnly: true
                )
            )
        }
        try await waitUntil { driver.startedFixIDs.count == 1 }
        driver.deliverFix(id: driver.startedFixIDs[0], location: expected)
        let output = try await task.value
        #expect(output.exitStatus == 0)
        #expect(output.summary.contains("latitude=-33.86"))
        // The temporary path never asked the system for authorization.
        #expect(driver.authorizationRequestCount == 0)
    }

    @Test("A conversational temporary-chat read before any authorization answer fails with guidance, no prompt, no GPS")
    func temporaryReadNeverConsumesTheSystemPrompt() async {
        let (service, driver) = makeService(status: .notDetermined)
        enterForeground(service)
        let result = await Task {
            try await AppleCurrentLocationTool(locationService: service).execute(
                AppleCurrentLocationTool.Arguments(),
                context: ToolContext(
                    runID: UUID(),
                    publicWebOnly: true,
                    cancellation: CancellationToken(),
                    temporaryReadOnly: true
                )
            )
        }.result
        guard case .failure(let error) = result else {
            Issue.record("an unanswered conversational read must fail honestly")
            return
        }
        #expect(error as? FloeError == .validationFailed(
            "Location access has not been allowed in Floe yet. Open Floe and allow location access, then try again."
        ))
        #expect(driver.authorizationRequestCount == 0)
        #expect(driver.startedFixIDs.isEmpty)
        // The one system prompt is still available to the ordinary flow.
        service.requestInitialAuthorizationIfNeeded()
        #expect(driver.authorizationRequestCount == 1)
    }

    @Test("The direct service seam refuses a no-request conversational read before any answer")
    func currentLocationCanRefuseAuthorizationRequests() async {
        let (service, driver) = makeService(status: .notDetermined)
        enterForeground(service)
        let result = await Task {
            try await service.currentLocation(allowsAuthorizationRequest: false)
        }.result
        guard case .failure(let error) = result else {
            Issue.record("a no-request read before any answer must fail honestly")
            return
        }
        #expect(error as? FloeError == .validationFailed(
            "Location access has not been allowed in Floe yet. Open Floe and allow location access, then try again."
        ))
        #expect(driver.authorizationRequestCount == 0)
        #expect(driver.startedFixIDs.isEmpty)
    }
    #endif
}

@MainActor
struct ToolboxSpeedometerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func speedDashboardFollowsAvailableSpaceRatherThanDeviceClass() {
        func plan(_ width: CGFloat, _ height: CGFloat) -> SpeedDashboardPlan {
            .init(size: .init(width: width, height: height), textScale: 1, accessible: false)
        }
        let phone = plan(390, 636)
        #expect(!phone.split && phone.columns == 2)
        #expect(phone.gaugeWidth(remainingHeight: 300) > phone.gaugeWidth(remainingHeight: 240))
        let landscape = plan(724, 245)
        #expect(landscape.split && landscape.tight && landscape.columns == 3 && landscape.inlineCourse)
        #expect(plan(568, 192).split)
        #expect(!plan(507, 852).split && !plan(834, 996).split)
        let pad = plan(1366, 864)
        #expect(pad.split && pad.spacious && pad.dialWidth > 570 && pad.panelWidth > 460)
        #expect(pad.compassDiameter > phone.compassDiameter)
    }

    @Test func speedDashboardMakesRoomForAccessibleTextAndWindowResizing() {
        for width in [CGFloat(280), 320, 375, 500, 600, 744, 820, 1024, 1366] {
            for height in [CGFloat(165), 250, 475, 748, 1150] {
                for scale in [CGFloat(1), 1.35, 1.9, 3] {
                    let plan = SpeedDashboardPlan(size: .init(width: width, height: height),
                                                  textScale: scale, accessible: scale >= 1.9)
                    let content = plan.dialWidth + (plan.split ? plan.gap + plan.panelWidth : 0)
                    #expect(content + 2 * plan.inset <= width + 0.001)
                    #expect(plan.compassDiameter + 2 * plan.inset <= plan.panelWidth)
                    #expect(plan.gaugeWidth(remainingHeight: 1200) <= plan.dialWidth)
                    #expect(plan.gaugeWidth(remainingHeight: -50) >= 150)
                    if width < 500 && scale >= 1.9 {
                        #expect(plan.columns == 1 && plan.stackedCompass)
                    }
                }
            }
        }
    }

    private func reading(_ speed: Double?, age: Double = 0, live: Bool = true, precise: Bool = true,
                         accuracy: Double = 6, unit: ToolboxSpeedUnit = .metric,
                         altitude: Double? = nil, vertical: Double? = nil, course: Double? = nil) -> ToolboxSpeedReading {
        let fix = ToolboxLocationFix(latitude: 0, longitude: 0, horizontalAccuracy: accuracy,
                                     timestamp: now.addingTimeInterval(-age), altitude: altitude,
                                     verticalAccuracy: vertical, speed: speed, course: course)
        return ToolboxSpeedReading(fix: fix, live: live, precise: precise, unit: unit, now: now)
    }

    private func fix(_ offset: Double, _ speed: Double?, accuracy: Double = 5) -> ToolboxLocationFix {
        .init(latitude: 0, longitude: 0, horizontalAccuracy: accuracy,
              timestamp: now.addingTimeInterval(offset), speed: speed)
    }

    @Test func drivingDashboardFitsPhoneSafeAreasWithoutScrollingSpeedOrControls() {
        // Safe viewport before navigation chrome. Include display zoom, landscape home
        // indicator and camera cutouts, and an unusually short multitasking window.
        for size in [CGSize(width: 480, height: 270), CGSize(width: 568, height: 320),
                     CGSize(width: 667, height: 375), CGSize(width: 812 - 88, height: 375 - 21),
                     CGSize(width: 852 - 118, height: 393 - 21), CGSize(width: 812, height: 409),
                     CGSize(width: 710, height: 190)] {
            #expect(SpeedDashboardPlan.usesDrivingLayout(size))
            for scale in [CGFloat(1), 1.35, 3.1] {
                let plan = SpeedDashboardPlan(size: size, textScale: scale, accessible: scale > 1.5, driving: true)
                #expect(plan.split && plan.tight)
                #expect(plan.panelWidth >= SpeedDashboardPlan.minimumControlsWidth + 16)
                #expect(plan.dialWidth + plan.panelWidth + plan.gap + 2 * plan.inset <= size.width + 0.001)
                if scale > 1.2 || size.height < 260 { #expect(plan.statusInPanel) }
                let space = plan.height - (plan.statusInPanel ? 0 : 60)
                let width = plan.fixedGaugeWidth(remainingHeight: space)
                #expect(width >= 150 && width <= plan.dialWidth)
                #expect(width * 0.88 <= space + 0.001)
                if size.width >= 700 && size.height >= 350 { #expect(width >= 300) }
            }
        }
        #expect(!SpeedDashboardPlan.usesDrivingLayout(.init(width: 390, height: 760)))
        #expect(!SpeedDashboardPlan.usesDrivingLayout(.init(width: 1024, height: 745)))
        #expect(!SpeedDashboardPlan.usesDrivingLayout(.init(width: 507, height: 850)))
    }

    @Test func tripUsesOneContinuousSampleSeriesAcrossWindowChanges() {
        var trip = ToolboxSpeedTrip()
        trip.resume(at: now)
        let portrait = CGSize(width: 390, height: 760)
        let landscape = CGSize(width: 724, height: 354)
        for (index, size) in [portrait, landscape, portrait].enumerated() {
            let time = now.addingTimeInterval(Double(index))
            trip.observe(fix(Double(index), Double(index + 1) * 10), precise: true, at: time)
            #expect(SpeedDashboardPlan.usesDrivingLayout(size) == (index == 1))
            #expect(trip.seconds == Double(index))
        }
        #expect(trip.metres == 40 && trip.average == 20 && trip.peak == 30)
    }

    @Test func tripUsesMatchedIntervalsAcrossStopsAndUnitChanges() {
        var trip = ToolboxSpeedTrip()
        trip.resume(at: now)
        trip.observe(fix(0, 10), precise: true, at: now)
        #expect(trip.average == nil && trip.peak == 10)
        trip.observe(fix(2, 20), precise: true, at: now.addingTimeInterval(2))
        #expect(trip.metres == 30 && trip.seconds == 2 && trip.average == 15)
        trip.observe(fix(2, 90), precise: true, at: now.addingTimeInterval(2))
        trip.observe(fix(1, 99), precise: true, at: now.addingTimeInterval(2))
        trip.observe(fix(3, 0), precise: true, at: now.addingTimeInterval(3))
        trip.observe(fix(5, 0), precise: true, at: now.addingTimeInterval(5))
        #expect(trip.peak == 20 && trip.average == 8 && trip.elapsed == "00:00:05")
        #expect(trip.distance(in: .metric) == 0.04)
        #expect(abs(trip.distance(in: .imperial) * 1609.344 - 40) < 0.001)
        #expect(trip.distance(in: .metres) == 0.04)
        #expect(ToolboxSpeedUnit.metric.value(metresPerSecond: trip.average ?? 0) == 28.8)
    }

    @Test func pauseLossOfPrecisionAndSignalGapsNeverBridgeSegments() {
        var trip = ToolboxSpeedTrip()
        func observe(_ time: Double, _ speed: Double?, _ precision: Bool = true, accuracy: Double = 5) {
            trip.observe(fix(time, speed, accuracy: accuracy), precise: precision, at: now.addingTimeInterval(time))
        }
        trip.resume(at: now)
        observe(-1, 100)
        #expect(trip.peak == nil)
        observe(0, 10)
        trip.pause()
        observe(1, 70)
        trip.resume(at: now.addingTimeInterval(2))
        observe(1.5, 80)
        observe(2, 10)
        observe(8, 10)
        observe(9, nil)
        observe(10, 10)
        observe(11, 80, false)
        observe(12, 10)
        observe(13, 70, accuracy: 51)
        observe(14, 10)
        #expect(trip.peak == 10 && trip.seconds == 0)
        observe(15, 10)
        #expect(trip.metres == 10 && trip.seconds == 1)
        trip = ToolboxSpeedTrip()
        trip.resume(at: now.addingTimeInterval(16))
        observe(15, 80)
        #expect(trip.metres == 0 && trip.seconds == 0 && trip.peak == nil && trip.average == nil)
    }

    @Test func compassIsScreenRelativeAndIndependentOfGPSCourse() {
        func compass(_ edge: ToolboxCompassReading.TopEdge?, north: Double = 350, accuracy: Double = 5,
                     age: Double = 0, precise: Bool = true) -> ToolboxCompassReading? {
            let sample = ForegroundHeading(magnetic: 10, trueNorth: north, accuracy: accuracy,
                                           timestamp: now.addingTimeInterval(-age))
            return ToolboxCompassReading(sample, edge: edge, allowTrueNorth: precise, now: now)
        }
        #expect(compass(.top)?.degrees == 350 && compass(.top)?.trueNorth == true)
        #expect(compass(.right)?.degrees == 80 && compass(.left)?.degrees == 260)
        #expect(compass(.bottom)?.degrees == 170)
        #expect(compass(.top, north: -1)?.degrees == 10 && compass(.top, north: -1)?.trueNorth == false)
        #expect(compass(.top, precise: false)?.degrees == 10)
        #expect(compass(.top, north: 359.8)?.degrees == 0)
        #expect(compass(nil) == nil && compass(.top, accuracy: -1) == nil)
        #expect(compass(.top, age: 5.01) == nil && compass(.top, age: -2) == nil)
        #expect(ToolboxCompassReading.cardinal(359, chinese: true) == "北")
        #expect(ToolboxCompassReading.cardinal(135, chinese: false) == "SE")
        #expect(reading(0, course: 95).courseDegrees == nil && compass(.top) != nil)
    }

    @Test func actualSpeedAndUnits() {
        #expect(reading(0).speed == 0)
        #expect(reading(10).speed == 36)
        #expect(reading(10, unit: .metres).speed == 10)
        #expect(abs((reading(26.8224, unit: .imperial).speed ?? 0) - 60) < 0.00001)
        #expect(reading(10).accuracy == 6)
        #expect(reading(60).ceiling == 200)
        #expect(reading(199.9 / 3.6).dialFraction < reading(200.1 / 3.6).dialFraction)
        #expect(reading(200.1 / 3.6).dialFraction == 1)
        #expect(reading(0).dialFraction == 0)
        #expect(reading(60).speed == 216)
    }

    @Test func noReadingIsNotStationary() {
        #expect(reading(nil).speed == nil)
        #expect(reading(-1).speed == nil)
        #expect(reading(.nan).speed == nil)
        #expect(reading(.infinity).speed == nil)
        #expect(reading(.greatestFiniteMagnitude).speed == nil)
        #expect(reading(10, age: 5).speed == 36)
        #expect(reading(10, age: 5.1).speed == nil)
        #expect(reading(10, age: -2).speed == nil)
        #expect(reading(10, live: false).speed == nil)
        #expect(reading(10, precise: false).speed == nil)
        #expect(reading(10, accuracy: -1).speed == nil)
        #expect(ToolboxSpeedReading(fix: nil, live: true, precise: true, unit: .metric, now: now).speed == nil)
    }

    @Test func elevationAndDirection() {
        let downhill = reading(5, altitude: -25, vertical: 4, course: 45)
        #expect(downhill.altitude == -25)
        #expect(downhill.verticalAccuracy == 4)
        #expect(downhill.courseDegrees == 45)
        #expect(downhill.compassIndex == 1)
        #expect(reading(5, course: 359.9).courseDegrees == 0)
        #expect(reading(5, course: 338).compassIndex == 0)
        #expect(reading(5, course: 315).compassIndex == 7)
        #expect(reading(5, course: 360).courseDegrees == nil)
        #expect(reading(0, course: 75).courseDegrees == nil)
        #expect(reading(0.2, course: 12).courseDegrees == nil)
        #expect(reading(5, altitude: 11, vertical: -1).altitude == nil)
        #expect(reading(5, age: 8, altitude: 3, vertical: 0).altitude == nil)
        #expect(reading(5, live: false, course: 32).courseDegrees == nil)
        #expect(reading(5, precise: false, altitude: 3, vertical: 0).altitude == nil)
        #expect(reading(nil, altitude: 0, vertical: 3).altitude == 0)
        #expect(abs((reading(5, unit: .imperial, altitude: 30.48, vertical: 2).altitude ?? 0) - 100) < 0.0001)
    }
}
#endif
