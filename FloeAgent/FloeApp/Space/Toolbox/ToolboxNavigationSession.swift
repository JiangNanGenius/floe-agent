// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import AVFoundation
import Combine
import MapKit
import Network
import UIKit
import FloeToolboxUtilities

enum ToolboxTravelMode: String, CaseIterable, Identifiable {
    case driving, walking, cycling, transit
    var id: Self { self }

    var symbol: String {
        switch self {
        case .driving: "car.fill"
        case .walking: "figure.walk"
        case .cycling: "bicycle"
        case .transit: "tram.fill"
        }
    }

    func title(_ locale: Locale) -> String {
        switch self {
        case .driving: navigationText("驾车", "Drive", locale)
        case .walking: navigationText("步行", "Walk", locale)
        case .cycling: navigationText("骑行", "Cycle", locale)
        case .transit: navigationText("公交", "Transit", locale)
        }
    }

    var directions: MKDirectionsTransportType? {
        switch self {
        case .driving: .automobile
        case .walking: .walking
        case .cycling: .cycling
        case .transit: nil
        }
    }

    var mapsMode: String {
        switch self {
        case .driving: MKLaunchOptionsDirectionsModeDriving
        case .walking: MKLaunchOptionsDirectionsModeWalking
        case .cycling: MKLaunchOptionsDirectionsModeCycling
        case .transit: MKLaunchOptionsDirectionsModeTransit
        }
    }

    var guidanceMode: ToolboxManeuverProgress.Mode {
        switch self {
        case .driving: .driving
        case .cycling: .cycling
        case .walking, .transit: .walking
        }
    }
}

func navigationText(_ zh: String, _ en: String, _ locale: Locale) -> String {
    locale.language.languageCode?.identifier == "zh" ? zh : en
}

func navigationDistance(_ metres: Double, locale: Locale) -> String {
    Measurement(value: max(0, metres), unit: UnitLength.meters)
        .formatted(.measurement(width: .abbreviated, usage: .road).locale(locale))
}

struct ToolboxNavigationRoute: Identifiable {
    struct Step {
        let offset: Double
        let text: String
        let symbol: String
    }

    let id = UUID()
    let line: MKPolyline
    let name: String
    let distance: Double
    let duration: TimeInterval
    let start: CLLocation
    let steps: [Step]
    let notices: [String]
    let progress: ToolboxRouteProgress
    private let origin: MKMapPoint

    init?(_ route: MKRoute, start: CLLocation) {
        let count = route.polyline.pointCount
        guard count >= 2, route.distance.isFinite, route.distance > 0,
              route.expectedTravelTime.isFinite, route.expectedTravelTime >= 0 else { return nil }
        let points = route.polyline.points()
        let origin = points[0]
        self.origin = origin
        let routePoints = (0..<count).map { Self.point(points[$0], relativeTo: origin) }
        guard let progress = ToolboxRouteProgress(points: routePoints) else { return nil }
        self.progress = progress
        self.start = start
        line = route.polyline
        name = route.name
        distance = route.distance
        duration = route.expectedTravelTime
        notices = Array((route.advisoryNotices + route.steps.compactMap(\.notice)).filter { !$0.isEmpty }.prefix(5))
        var covered = 0.0
        var minimum = 0.0
        var lastSegment: (x: Double, y: Double)?
        var guidance: [Step] = []
        for step in route.steps {
            let expected = min(progress.totalDistance, covered * progress.totalDistance / route.distance)
            let stepCount = step.polyline.pointCount
            let geometry = step.polyline.points()
            let offset = stepCount > 0
                ? progress.offset(of: Self.point(geometry[0], relativeTo: origin), atOrAfter: minimum, expected: expected)
                : nil
            let next = Self.vector(geometry, count: stepCount, fromStart: true)
            let instructions = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if !instructions.isEmpty {
                let position = max(minimum, offset ?? expected)
                guidance.append(.init(offset: position, text: instructions,
                                      symbol: Self.symbol(incoming: lastSegment, outgoing: next)))
                minimum = position
            }
            lastSegment = Self.vector(geometry, count: stepCount, fromStart: false) ?? lastSegment
            if step.distance.isFinite { covered += max(0, step.distance) }
        }
        steps = guidance
    }

    func point(_ coordinate: CLLocationCoordinate2D) -> ToolboxRouteProgress.Point {
        Self.point(MKMapPoint(coordinate), relativeTo: origin)
    }

    private static func point(_ point: MKMapPoint, relativeTo origin: MKMapPoint) -> ToolboxRouteProgress.Point {
        let scale = MKMetersPerMapPointAtLatitude(origin.coordinate.latitude)
        let world = MKMapRect.world.width
        let dx = point.x - origin.x
        let wrappedX = dx > world / 2 ? dx - world : dx < -world / 2 ? dx + world : dx
        return .init(x: wrappedX * scale, y: (origin.y - point.y) * scale)
    }

    private static func vector(_ points: UnsafePointer<MKMapPoint>, count: Int,
                               fromStart: Bool) -> (x: Double, y: Double)? {
        guard count >= 2 else { return nil }
        let anchor = points[fromStart ? 0 : count - 1]
        for i in 1..<count {
            let p = point(points[fromStart ? i : count - 1 - i], relativeTo: anchor)
            if hypot(p.x, p.y) >= 3 { return fromStart ? (p.x, p.y) : (-p.x, -p.y) }
        }
        return nil
    }

    private static func symbol(incoming a: (x: Double, y: Double)?, outgoing b: (x: Double, y: Double)?) -> String {
        guard let a, let b else { return "arrow.up" }
        let turn = atan2(a.x * b.y - a.y * b.x, a.x * b.x + a.y * b.y)
        if abs(turn) > .pi * 0.82 { return turn > 0 ? "arrow.uturn.left" : "arrow.uturn.right" }
        if turn > .pi / 6 { return "arrow.turn.up.left" }
        if turn < -.pi / 6 { return "arrow.turn.up.right" }
        return "arrow.up"
    }
}

@MainActor
final class ToolboxNavigationSession: ObservableObject {
    enum Phase: Equatable { case idle, locating, planning, preview, guiding, arrived }
    enum Issue: Equatable { case precise, permission, noLocation, noRoute, connection, couldNotStart }
    enum GuidanceState: Equatable { case locating, following, offRoute, rerouting, disconnected }

    static let shared = ToolboxNavigationSession(location: .shared)

    @Published private(set) var phase = Phase.idle
    @Published private(set) var mode = ToolboxTravelMode.driving
    @Published private(set) var destination: MKMapItem?
    @Published private(set) var routes: [ToolboxNavigationRoute] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var issue: Issue?
    @Published private(set) var guidanceState = GuidanceState.locating
    @Published private(set) var maneuver: ToolboxManeuverProgress.Guidance?
    @Published private(set) var fix: SendableLocation?
    @Published private(set) var remainingDistance: Double?
    @Published private(set) var remainingDuration: TimeInterval?
    @Published private(set) var muted = false

    var route: ToolboxNavigationRoute? { routes.first { $0.id == selectedID } }
    var active: Bool { phase == .guiding }
    var step: ToolboxNavigationRoute.Step? {
        guard let route, let index = maneuver?.index, route.steps.indices.contains(index) else { return nil }
        return route.steps[index]
    }
    var title: String { destination?.name ?? navigationText("目的地", "Destination", locale) }

    private let location: LocationServicesCenter
    private let voice = ToolboxNavigationVoice()
    private var locale = Locale.current
    private let previewOwner = UUID()
    private var liveOwner: UUID?
    private var visiblePlanners: Set<UUID> = []
    private var previewObservation: Bool = false
    private var locationWait: Task<Void, Never>?
    private var signalWatchdog: Task<Void, Never>?
    private var directions: MKDirections?
    private var request: Task<Void, Never>?
    private var requestID = UUID()
    private var tracker: ToolboxRouteProgress?
    private var maneuvers: ToolboxManeuverProgress?
    private var observation: Set<AnyCancellable> = []
    private var wantsStart = false
    private var nextReroute = Date.distantPast
    private var confirmedDeviation = false
    private var online = true
    private var network: NWPathMonitor?

    init(location: LocationServicesCenter) {
        self.location = location
        location.$foregroundLocation.sink { [weak self] value in
            Task { @MainActor in
                guard let self else { return }
                self.consumePreview(value)
            }
        }.store(in: &observation)
        location.$foregroundState.sink { [weak self] state in
            Task { @MainActor in
                guard let self, self.previewObservation else { return }
                if state == .denied || state == .servicesDisabled || state == .unavailable {
                    self.previewFailed(.permission)
                }
            }
        }.store(in: &observation)
    }

    func showPlanner(_ id: UUID) {
        visiblePlanners.insert(id)
        location.refreshAuthorizationStatus()
    }

    func hidePlanner(_ id: UUID) {
        visiblePlanners.remove(id)
        guard visiblePlanners.isEmpty, !active else { return }
        stopPreview()
        cancelRoute()
        wantsStart = false
        if phase == .arrived { clearDestination() }
        else if phase == .planning || phase == .locating { phase = route == nil ? .idle : .preview }
    }

    func refreshAuthorization() { location.refreshAuthorizationStatus() }

    func prepare(_ item: MKMapItem, mode newMode: ToolboxTravelMode? = nil) {
        guard !active else { return }
        cancelRoute()
        stopPreview()
        destination = item
        if let newMode { mode = newMode }
        routes = []
        selectedID = nil
        issue = nil
        phase = .idle
        calculate()
    }

    func setMode(_ value: ToolboxTravelMode) {
        guard !active, mode != value else { return }
        if let destination { prepare(destination, mode: value) }
        else { mode = value }
    }

    func selectRoute(_ id: UUID) {
        guard !active, routes.contains(where: { $0.id == id }) else { return }
        selectedID = id
    }

    func calculate() {
        guard !active, destination != nil, mode.directions != nil else { return }
        wantsStart = false
        locateForPreview()
    }

    func start(locale: Locale) {
        guard phase == .preview, route != nil, destination != nil, mode.directions != nil else { return }
        self.locale = locale
        wantsStart = true
        locateForPreview()
    }

    func toggleMute() {
        muted.toggle()
        if muted { voice.stop() }
    }

    @discardableResult
    func openInMaps() -> Bool {
        guard !active, let destination else { return false }
        return destination.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: mode.mapsMode])
    }

    func clearDestination() {
        guard !active else { return }
        end()
        destination = nil
        routes = []
        selectedID = nil
        phase = .idle
    }

    func clearActiveNavigation() {
        end()
        clearDestination()
    }

    func end() {
        stopTracking()
        stopPreview()
        cancelRoute()
        wantsStart = false
        phase = route == nil ? .idle : .preview
        issue = nil
        fix = nil
    }

    private func locateForPreview() {
        guard directions == nil else { return }
        phase = .locating
        issue = nil
        if !previewObservation {
            previewObservation = true
            location.beginForegroundObservation(owner: previewOwner)
        }
        locationWait?.cancel()
        locationWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self, self.previewObservation else { return }
            self.previewFailed(self.wantsStart && !self.location.foregroundPrecise ? .precise : .noLocation)
        }
        consumePreview(location.foregroundLocation)
    }

    private func consumePreview(_ sample: SendableLocation?) {
        guard previewObservation, let sample, Self.usable(sample, accuracy: wantsStart ? 50 : 5_000) else { return }
        if wantsStart && !location.foregroundPrecise { previewFailed(.precise); return }
        fix = sample
        stopPreview()
        if wantsStart, let route, route.start.distance(from: Self.position(sample)) <= max(80, sample.accuracy * 2),
           route.progress.offset(of: route.point(Self.position(sample).coordinate), atOrAfter: 0, expected: 0) ?? .infinity <= 150 {
            activate(route, at: sample)
        } else {
            requestRoute(from: sample, replacing: false)
        }
    }

    private func previewFailed(_ error: Issue) {
        stopPreview()
        wantsStart = false
        issue = error
        phase = route == nil ? .idle : .preview
    }

    private func requestRoute(from sample: SendableLocation, replacing: Bool) {
        guard directions == nil, let destination, let transport = mode.directions else { return }
        let start = Self.position(sample)
        let settings = MKDirections.Request()
        settings.source = MKMapItem(location: start, address: nil)
        settings.destination = destination
        settings.transportType = transport
        settings.requestsAlternateRoutes = !replacing
        let service = MKDirections(request: settings)
        directions = service
        let id = requestID
        if replacing {
            guidanceState = .rerouting
            nextReroute = .now.addingTimeInterval(20)
        } else {
            phase = .planning
        }
        issue = nil
        request = Task { [weak self] in
            do {
                let result = try await service.calculate()
                guard let self, self.requestID == id, !Task.isCancelled else { return }
                self.directions = nil
                self.request = nil
                let routes = Array(result.routes.compactMap { ToolboxNavigationRoute($0, start: start) }
                    .sorted { $0.duration == $1.duration ? $0.distance < $1.distance : $0.duration < $1.duration }.prefix(3))
                guard let first = routes.first else { self.routeFailed(.noRoute, replacing: replacing); return }
                self.routes = routes
                self.selectedID = first.id
                if replacing {
                    self.install(first)
                    self.guidanceState = .locating
                    if let fix = self.fix, Self.usable(fix, accuracy: 50) { self.consumeLive(.fix(fix)) }
                } else if self.wantsStart {
                    // A slow calculation cannot start a trip using stale coordinates.
                    if Self.usable(sample, accuracy: 50) { self.activate(first, at: sample) }
                    else { self.locateForPreview() }
                } else {
                    self.phase = .preview
                }
            } catch {
                guard let self, self.requestID == id, !Task.isCancelled else { return }
                self.directions = nil
                self.request = nil
                let unavailable = (error as? MKError)?.code == .directionsNotFound
                self.routeFailed(unavailable ? .noRoute : .connection, replacing: replacing)
            }
        }
    }

    private func routeFailed(_ error: Issue, replacing: Bool) {
        if replacing {
            guidanceState = .disconnected
            issue = error
            nextReroute = .now.addingTimeInterval(20)
            tracker?.suspend()
        } else {
            previewFailed(error)
        }
    }

    private func activate(_ route: ToolboxNavigationRoute, at sample: SendableLocation) {
        guard UIApplication.shared.applicationState != .background else {
            previewFailed(.couldNotStart)
            return
        }
        let owner = UUID()
        guard liveOwner == nil, location.beginNavigationObservation(owner: owner, driving: mode == .driving, receive: { [weak self] event in
            guard let self, self.liveOwner == owner else { return }
            self.consumeLive(event)
        }) else {
            previewFailed(location.foregroundPrecise ? .couldNotStart : .precise)
            return
        }
        liveOwner = owner
        wantsStart = false
        install(route)
        phase = .guiding
        monitorNetwork()
        consumeLive(.fix(sample))
    }

    private func install(_ route: ToolboxNavigationRoute) {
        tracker = route.progress
        maneuvers = .init(offsets: route.steps.map(\.offset), mode: mode.guidanceMode)
        maneuver = nil
        confirmedDeviation = false
        guidanceState = .locating
        remainingDistance = route.distance
        remainingDuration = route.duration
    }

    private func consumeLive(_ event: NavigationLocationEvent) {
        guard active else { return }
        switch event {
        case .permissionLost:
            end()
            fix = nil
            issue = .permission
        case .waiting:
            loseSignal()
        case .fix(let sample):
            guard Self.usable(sample, accuracy: 50), let route, var tracker else { return }
            let result = tracker.observe(point: route.point(Self.position(sample).coordinate), accuracy: sample.accuracy,
                                         speed: sample.speed, timestamp: sample.timestamp, course: sample.course)
            guard result != .waiting else { return }
            fix = sample
            armWatchdog()
            guard directions == nil else { return }
            self.tracker = tracker
            switch result {
            case .onRoute:
                guidanceState = .following
                issue = nil
                confirmedDeviation = false
                let fraction = tracker.remainingDistance / tracker.totalDistance
                remainingDistance = route.distance * fraction
                remainingDuration = route.duration * fraction
                maneuver = maneuvers?.observe(travelled: tracker.travelled, speed: sample.speed)
                if !muted, let next = maneuver, let prompt = next.prompt, let step {
                    let text = prompt == .upcoming
                        ? navigationText("\(navigationDistance(next.distance, locale: locale)) 后，\(step.text)",
                                         "In \(navigationDistance(next.distance, locale: locale)), \(step.text)", locale)
                        : step.text
                    voice.say(text, locale: locale)
                }
            case .offRoute, .reroute:
                voice.stop()
                if result == .reroute { confirmedDeviation = true }
                let lostRoute = guidanceState == .disconnected
                guidanceState = lostRoute || !online ? .disconnected : .offRoute
                if result == .reroute, online, Date.now >= nextReroute { requestRoute(from: sample, replacing: true) }
            case .arrived:
                stopTracking()
                fix = nil
                routes = []
                selectedID = nil
                phase = .arrived
                if !muted {
                    voice.say(navigationText("已到达目的地", "You have arrived", locale), locale: locale)
                }
            case .waiting:
                break
            }
        }
    }

    func retryReroute() {
        guard active, confirmedDeviation, guidanceState == .disconnected || guidanceState == .offRoute, online,
              let fix, Self.usable(fix, accuracy: 50), Date.now >= nextReroute else { return }
        requestRoute(from: fix, replacing: true)
    }

    private func monitorNetwork() {
        let monitor = NWPathMonitor()
        let owner = liveOwner
        network = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.active, self.liveOwner == owner else { return }
                self.online = available
                if !available && self.guidanceState == .offRoute {
                    self.guidanceState = .disconnected
                } else if available { self.retryReroute() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.floeagent.navigation.network"))
    }

    private func armWatchdog() {
        signalWatchdog?.cancel()
        signalWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.loseSignal()
        }
    }

    private func loseSignal() {
        guidanceState = .locating
        confirmedDeviation = false
        tracker?.suspend()
        voice.stop()
    }

    private func stopTracking() {
        if let owner = liveOwner { location.endNavigationObservation(owner: owner) }
        liveOwner = nil
        signalWatchdog?.cancel()
        signalWatchdog = nil
        network?.cancel()
        network = nil
        online = true
        nextReroute = .distantPast
        tracker = nil
        maneuvers = nil
        maneuver = nil
        remainingDistance = nil
        remainingDuration = nil
        voice.stop()
    }

    private func stopPreview() {
        if previewObservation { location.endForegroundObservation(owner: previewOwner) }
        previewObservation = false
        locationWait?.cancel()
        locationWait = nil
    }

    private func cancelRoute() {
        requestID = UUID()
        directions?.cancel()
        request?.cancel()
        directions = nil
        request = nil
    }

    private static func position(_ fix: SendableLocation) -> CLLocation {
        .init(latitude: fix.latitude, longitude: fix.longitude)
    }

    static func usable(_ fix: SendableLocation, accuracy: Double) -> Bool {
        (-2...15).contains(Date.now.timeIntervalSince(fix.timestamp)) && fix.accuracy > 0 && fix.accuracy <= accuracy
            && CLLocationCoordinate2DIsValid(position(fix).coordinate)
    }
}

@MainActor
private final class ToolboxNavigationVoice: NSObject, AVSpeechSynthesizerDelegate {
    private let ownership = UUID()
    private let player = AVSpeechSynthesizer()
    private var current: ObjectIdentifier?
    private var interruptions: AnyCancellable?
    private var interrupted = false

    override init() {
        super.init()
        player.delegate = self
        interruptions = NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .sink { [weak self] notification in
                guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                Task { @MainActor in
                    guard let self else { return }
                    self.interrupted = value == AVAudioSession.InterruptionType.began.rawValue
                    if self.interrupted { self.stop() }
                }
            }
    }

    func say(_ text: String, locale: Locale) {
        guard !interrupted else { return }
        stop()
        let session = AVAudioSession.sharedInstance()
        // Never reconfigure a session used by Floe's microphone or media.
        guard FloeAudioSessionOwnership.claim(ownership) == 0 else {
            _ = FloeAudioSessionOwnership.release(ownership)
            return
        }
        do {
            try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
        } catch {
            _ = FloeAudioSessionOwnership.release(ownership)
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        if let language = locale.language.languageCode?.identifier {
            utterance.voice = AVSpeechSynthesisVoice(language: locale.identifier.replacingOccurrences(of: "_", with: "-"))
                ?? AVSpeechSynthesisVoice.speechVoices().first { $0.language.hasPrefix(language + "-") }
        }
        current = ObjectIdentifier(utterance)
        player.speak(utterance)
    }

    func stop() {
        let wasSpeaking = current != nil
        current = nil
        if player.isSpeaking { player.stopSpeaking(at: .immediate) }
        if wasSpeaking { releaseAudio() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finish(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finish(ObjectIdentifier(utterance))
    }

    nonisolated private func finish(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self, self.current == id else { return }
            self.current = nil
            self.releaseAudio()
        }
    }

    private func releaseAudio() {
        FloeAudioSessionOwnership.releaseAndDeactivateLast(ownership) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
#endif
