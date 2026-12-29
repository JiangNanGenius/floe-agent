// SPDX-License-Identifier: MPL-2.0
import Foundation

func navigationText(_ zh: String, _ en: String, _ locale: Locale) -> String {
    locale.language.languageCode?.identifier == "zh" ? zh : en
}

func navigationDistance(_ metres: Double, locale: Locale) -> String {
    Measurement(value: max(0, metres), unit: UnitLength.meters)
        .formatted(.measurement(width: .abbreviated, usage: .road).locale(locale))
}

/// Live estimates always refer to one fix and one destination. Never pair
/// the distance to a waypoint with the time to the end of the trip.
struct ToolboxNavigationReadout: Equatable {
    enum Scope { case trip, nextStop }
    let scope: Scope
    let distance: Double
    let duration: TimeInterval
    let arrival: Date

    init?(sample: Date, distance: Double?, duration: TimeInterval?,
          legDistance: Double?, legDuration: TimeInterval?) {
        if let distance, let duration, Self.valid(distance, duration) {
            scope = .trip
            self.distance = distance
            self.duration = duration
        } else if let legDistance, let legDuration, Self.valid(legDistance, legDuration) {
            scope = .nextStop
            self.distance = legDistance
            self.duration = legDuration
        } else { return nil }
        arrival = sample.addingTimeInterval(self.duration)
    }

    private static func valid(_ distance: Double, _ duration: TimeInterval) -> Bool {
        distance.isFinite && distance >= 0 && duration.isFinite && duration > 0
    }

    static func fresh(_ sample: Date, now: Date) -> Bool {
        (-2...15).contains(now.timeIntervalSince(sample))
    }

    static func arrivalText(_ arrival: Date, now: Date, locale: Locale) -> String {
        let format = Date.FormatStyle.dateTime.hour().minute().locale(locale)
        return arrival.formatted(Calendar.current.isDate(arrival, inSameDayAs: now)
                                   ? format : format.month().day())
    }

    static func durationText(_ seconds: TimeInterval, locale: Locale) -> String {
        guard seconds.isFinite, seconds > 0 else { return navigationText("暂无预估", "No estimate", locale) }
        if seconds < 60 { return navigationText("不足1分钟", "<1 min", locale) }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated,
                                                         maximumUnitCount: 2).locale(locale))
    }
}

/// Only use the direction of travel, never a device compass reading.
/// A stop at a light must not spin the map back to north.
struct ToolboxDrivingCourse: Equatable {
    private(set) var degrees: Double?

    mutating func observe(speed: Double?, course: Double?) {
        guard let speed, speed.isFinite, speed >= 2,
              let course, course.isFinite, (0..<360).contains(course) else { return }
        degrees = course
    }

    func heading(northUp: Bool) -> Double {
        northUp ? 0 : degrees ?? 0
    }

    static func pointer(course: Double, mapHeading: Double) -> Double {
        (course - mapHeading).remainder(dividingBy: 360)
    }
}

/// Ignore callbacks from before the latest fix, including a newer weak fix.
/// Reprojecting the same fix on a newly installed leg is not a driver callback.
struct ToolboxNavigationSignal {
    enum Decision { case ignore, suspend, use }
    private var latest: Date?

    mutating func receive(_ timestamp: Date, usable: Bool, now: Date) -> Decision {
        guard ToolboxNavigationReadout.fresh(timestamp, now: now),
              latest.map({ timestamp > $0 }) ?? true else { return .ignore }
        latest = timestamp
        return usable ? .use : .suspend
    }
}

enum ToolboxRerouteStatus {
    case locating, checking, calculating, offline, coolingDown, ready

    static func resolve(hasFix: Bool, needsRoute: Bool, calculating: Bool,
                        online: Bool, retryAfter: Date, now: Date) -> Self {
        guard hasFix else { return .locating }
        if calculating { return .calculating }
        guard needsRoute else { return .checking }
        guard online else { return .offline }
        return now < retryAfter ? .coolingDown : .ready
    }
}

enum ToolboxNavigationTurn {
    struct FollowOn {
        let symbol: String
        let text: String
        let gap: Double

        init?(ahead: Double, current: Double, following: Double, symbol: String, text: String) {
            // Only link adjacent, closely spaced maneuvers on this leg. Once
            // past the first turn, the spacing is no longer a live distance.
            let gap = following - current
            guard (0...150).contains(ahead), gap > 0, gap <= 100 else { return nil }
            self.symbol = symbol
            self.text = text
            self.gap = gap
        }

        func instruction(_ locale: Locale) -> String {
            let distance = ToolboxNavigationTurn.distanceText(gap, locale: locale)
            return navigationText("随后再行\(distance)，\(text)", "Then in \(distance), \(text)", locale)
        }
    }

    static func distanceText(_ metres: Double, locale: Locale) -> String {
        guard metres > 0 else { return navigationText("现在", "Now", locale) }
        guard metres < 200, locale.measurementSystem == .metric else {
            return navigationDistance(metres, locale: locale)
        }
        // Avoid showing zero before the turn or rounding to a fraction of a kilometre.
        let value = max(1, metres.rounded())
        return Measurement(value: value, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
    }

    static func canSpeak(muted: Bool, onceWhileMuted: Bool, live: Bool) -> Bool {
        live && (!muted || onceWhileMuted)
    }

    static func symbol(incoming a: (x: Double, y: Double)?, outgoing b: (x: Double, y: Double)?) -> String {
        guard let a, let b else { return "location.fill" }
        let turn = atan2(a.x * b.y - a.y * b.x, a.x * b.x + a.y * b.y)
        if abs(turn) > .pi * 0.82 { return turn > 0 ? "arrow.uturn.left" : "arrow.uturn.right" }
        if turn > .pi / 6 { return "arrow.turn.up.left" }
        if turn < -.pi / 6 { return "arrow.turn.up.right" }
        return "arrow.up"
    }

    static func spokenText(_ instruction: String, ahead distance: Double, locale: Locale,
                           followOn: FollowOn? = nil) -> String {
        let amount = distanceText(distance, locale: locale)
        let first = distance > 0 ? navigationText("\(amount) 后，\(instruction)", "In \(amount), \(instruction)", locale) : instruction
        guard let followOn else { return first }
        return first + navigationText("。", ". ", locale) + followOn.instruction(locale)
    }
}

#if canImport(UIKit) && canImport(MapKit)
import AVFoundation
import Combine
import MapKit
import Network
import UIKit
import FloeToolboxUtilities

extension ToolboxTravelMode {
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

struct ToolboxNavigationRoute: Identifiable {
    struct Step {
        let offset: Double
        let text: String
        let symbol: String
        let coordinate: CLLocationCoordinate2D?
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
                // Estimated offsets remain useful for distances, but never pin an inferred turn.
                let anchor = stepCount > 0 ? geometry[0].coordinate : nil
                guidance.append(.init(offset: position, text: instructions,
                                      symbol: ToolboxNavigationTurn.symbol(incoming: lastSegment, outgoing: next),
                                      coordinate: anchor.flatMap { CLLocationCoordinate2DIsValid($0) ? $0 : nil }))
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

    func coordinate(at offset: Double) -> CLLocationCoordinate2D? {
        guard let point = progress.point(at: offset) else { return nil }
        let scale = MKMetersPerMapPointAtLatitude(origin.coordinate.latitude)
        let width = MKMapRect.world.width
        let x = (origin.x + point.x / scale + width).truncatingRemainder(dividingBy: width)
        return MKMapPoint(x: x, y: origin.y - point.y / scale).coordinate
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
}

@MainActor
final class ToolboxNavigationSession: ObservableObject {
    enum Phase: Equatable { case idle, locating, planning, preview, guiding, atStop, arrived }
    enum Issue: Equatable { case precise, permission, noLocation, noRoute, connection, couldNotStart, placeUnavailable, throttled }
    enum GuidanceState: Equatable { case locating, following, offRoute, rerouting, disconnected }

    static let shared = ToolboxNavigationSession(location: .shared)

    @Published private(set) var phase = Phase.idle
    @Published private(set) var mode = ToolboxTravelMode.driving
    @Published private(set) var destination: ToolboxMapPlace?
    @Published private(set) var routes: [ToolboxNavigationRoute] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var issue: Issue?
    @Published private(set) var guidanceState = GuidanceState.locating
    @Published private(set) var maneuver: ToolboxManeuverProgress.Guidance?
    @Published private(set) var fix: SendableLocation?
    @Published private(set) var remainingDistance: Double?
    @Published private(set) var remainingDuration: TimeInterval?
    @Published private(set) var muted = false
    @Published private(set) var draft: ToolboxTripDraft?
    @Published private(set) var trip: ToolboxTripProgress?
    @Published private var legWindow: [Int: ToolboxNavigationRoute] = [:]
    @Published private(set) var failedLeg: Int?
    @Published private(set) var nextStopDuration: TimeInterval?
    @Published private(set) var guideEnabled = false
    @Published private(set) var featuredStory: ToolboxGuideStory?
    @Published private(set) var resumeCheckpoint: ToolboxRouteCheckpoint?
    @Published private(set) var recording = false
    @Published private(set) var storageFailed = false
    @Published private(set) var estimatesCalculated = 0
    @Published private(set) var estimating = false
    @Published private(set) var estimatesFailedLeg: Int?
    @Published private(set) var upcomingFailedLeg: Int?
    @Published private(set) var routeName: String?
    @Published private(set) var linkedConversationID: UUID?
    @Published private(set) var routeID = UUID()
    private(set) var savedRevision: UUID?

    var route: ToolboxNavigationRoute? { routes.first { $0.id == selectedID } }
    var legs: [ToolboxNavigationRoute] { legWindow.sorted { $0.key < $1.key }.map(\.value) }
    var active: Bool { phase == .guiding || phase == .atStop }
    var activeJourney: UUID? { active ? activityID : nil }

    var liveFix: SendableLocation? {
        guard phase == .guiding, mode != .transit, let fix, Self.usable(fix, accuracy: 50) else { return nil }
        return fix
    }

    var liveProgress: Double? {
        guard liveFix != nil, guidanceState == .following else { return nil }
        return tracker?.travelled
    }

    var readout: ToolboxNavigationReadout? {
        guard let sample = liveFix, guidanceState == .following, let tracker, let route else { return nil }
        return .init(sample: sample.timestamp, distance: remainingDistance, duration: remainingDuration,
                     legDistance: route.distance * (tracker.remainingDistance / tracker.totalDistance),
                     legDuration: nextStopDuration)
    }

    var routeCalculating: Bool { request != nil }
    var step: ToolboxNavigationRoute.Step? {
        guard let route, let index = maneuver?.index, route.steps.indices.contains(index) else { return nil }
        return route.steps[index]
    }
    var followOn: ToolboxNavigationTurn.FollowOn? {
        guard mode == .driving, let travelled = liveProgress, let route, let index = maneuver?.index,
              let current = step, current.coordinate != nil, route.steps.indices.contains(index + 1) else { return nil }
        let next = route.steps[index + 1]
        guard next.coordinate != nil else { return nil }
        return .init(ahead: current.offset - travelled, current: current.offset, following: next.offset,
                     symbol: next.symbol, text: next.text)
    }

    var rerouteStatus: ToolboxRerouteStatus? {
        guard phase == .guiding, mode != .transit, guidanceState != .following else { return nil }
        return .resolve(hasFix: liveFix != nil, needsRoute: confirmedDeviation || route == nil,
                        calculating: routeCalculating, online: online, retryAfter: nextReroute, now: .now)
    }
    var title: String { destination?.name ?? navigationText("目的地", "Destination", locale) }
    var finalTitle: String { (trip?.stops.last ?? draft?.stops.last)?.place.name ?? title }
    var currentTripLocation: CLLocation? {
        guard active, let fix, Self.usable(fix, accuracy: 50) else { return nil }
        return Self.position(fix)
    }

    var tripSnapshot: ToolboxMapResult.Trip? {
        snapshot(after: nil)
    }

    func snapshot(after: UUID?) -> ToolboxMapResult.Trip? {
        guard active, let trip else { return nil }
        let lower: Int
        if let after {
            guard let index = trip.stops.firstIndex(where: { $0.id == after }), index >= trip.completedCount else { return nil }
            lower = index + 1
        } else { lower = trip.completedCount }
        let upper = min(lower + 10, trip.stops.count)
        let page = Array(trip.stops[lower..<upper])
        let estimatesAvailable = phase == .atStop || liveProgress != nil
        return .init(revision: trip.revision, mode: mode, nextStop: trip.next,
                     remainingStops: page,
                     nextSeconds: estimatesAvailable ? nextStopDuration : nil,
                     remainingSeconds: estimatesAvailable ? remainingDuration : nil,
                     remainingMeters: estimatesAvailable ? remainingDistance : nil,
                     nextInstruction: phase == .guiding && estimatesAvailable ? step?.text : nil,
                     state: phase == .atStop ? "waitingAtStop" : String(describing: guidanceState),
                     remainingCount: trip.stops.count - trip.completedCount,
                     afterStopID: upper < trip.stops.count ? page.last?.id : nil)
    }

    var currentGuidePlace: ToolboxMapPlace? {
        if phase == .atStop || phase == .arrived { return trip?.stops.prefix(trip?.completedCount ?? 0).last?.place }
        return featuredStory?.place ?? trip?.next?.place ?? draft?.stops.last?.place
    }

    private let location: LocationServicesCenter
    private let voice = ToolboxNavigationVoice.shared
    private let mapService = ToolboxMapService()
    private var locale = Locale.current
    private let previewOwner = UUID()
    private var liveOwner: UUID?
    private var visiblePlanners: Set<UUID> = []
    private var previewObservation: Bool = false
    private var locationWait: Task<Void, Never>?
    private var signalWatchdog: Task<Void, Never>?
    private var signal = ToolboxNavigationSignal()
    private var request: Task<Void, Never>?
    private var requestID = UUID()
    private var lookahead: Task<Void, Never>?
    private var lookaheadID = UUID()
    private var estimateTask: Task<Void, Never>?
    private var estimateID = UUID()
    private var fullEstimates: [Int: ToolboxMapResult.Leg] = [:]
    private var estimateSuffix: [Int: ToolboxMapResult.Leg] = [:]
    private var nextLookaheadAttempt = Date.distantPast
    private var resumePending: ToolboxRouteCheckpoint?
    private var activityID: UUID?
    private var activityStartedAt = Date.distantPast
    private var activitySequence = 0
    private var journal: Task<Void, Never>?
    private var trackSampler = ToolboxTrackSampler()
    private var trackBuffer: [ToolboxTrackPoint] = []
    private var trackFlush = Date.distantPast
    private var recordingTransition = false
    private let archive = ToolboxRouteLibrary.archive
    private(set) var drivingCourse = ToolboxDrivingCourse()
    private var tracker: ToolboxRouteProgress?
    private var maneuvers: ToolboxManeuverProgress?
    private var observation: Set<AnyCancellable> = []
    private var wantsStart = false
    private var nextReroute = Date.distantPast
    private var confirmedDeviation = false
    @Published private var online = true
    private var network: NWPathMonitor?
    private var guideModel: ToolboxGuideModel?
    private var modelID: UUID?
    private var guideTask: Task<Void, Never>?
    private var guideGeneration = UUID()
    private var nextGuideCheck = Date.distantPast
    private var guidePlayback = ToolboxGuidePlaybackGate()
    private var preparedGuides: [PreparedGuide] = []
    private var guideChoices = Set<String>()
    private var lastReachedStopID: UUID?
    private var storyAudio: ToolboxSpokenAudio?
    private var arrivedGuide: PreparedGuide?

    private struct PreparedGuide {
        let candidate: ToolboxGuideCandidate
        let story: ToolboxGuideStory
        let audio: ToolboxSpokenAudio
        let routeID: UUID
    }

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
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification).sink { [weak self] _ in
            Task { @MainActor in
                self?.guideTask?.cancel()
                self?.cancelEstimate()
                self?.flushTrack()
            }
        }.store(in: &observation)
    }

    func showPlanner(_ id: UUID) {
        visiblePlanners.insert(id)
        refreshAuthorization()
    }

    func loadRecovery() async {
        guard !active, activityID == nil, resumePending == nil else { return }
        do {
            let value = try await archive.active()
            if !active, activityID == nil { resumeCheckpoint = value }
        } catch { storageFailed = true }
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

    func refreshAuthorization() {
        // A blank planner has no location consumer. Avoid creating a location
        // manager and doing synchronous service checks while mounting the map.
        // Starting a preview or live observation always revalidates permission.
        if phase == .idle, draft == nil, trip == nil, destination == nil,
           resumeCheckpoint == nil, resumePending == nil, activityID == nil,
           liveOwner == nil, !previewObservation, !wantsStart, fix == nil { return }
        location.refreshAuthorizationStatus()
    }

    func prepare(_ item: MKMapItem, mode newMode: ToolboxTravelMode? = nil, query: String? = nil, userPin: Bool = false) {
        guard let place = ToolboxMapPlace(item: item, query: query, userPin: userPin) else { return }
        prepare(.init(origin: nil, stops: [.init(place: place, behavior: .visit)], mode: newMode ?? mode))
    }

    func prepare(_ proposal: ToolboxTripDraft, modelID: UUID? = nil, routeID: UUID = UUID(),
                 conversationID: UUID? = nil, revision: UUID? = nil, name: String? = nil) {
        guard !active, activityID == nil, proposal.baseRevision == nil, proposal.isValid else { return }
        cancelRoute()
        stopPreview()
        resetGuide()
        self.modelID = modelID
        self.routeID = routeID
        linkedConversationID = conversationID
        savedRevision = revision
        routeName = name
        draft = proposal
        trip = nil
        clearLegs()
        destination = proposal.stops.first?.place
        mode = proposal.mode
        routes = []
        selectedID = nil
        issue = nil
        failedLeg = nil
        phase = mode == .transit ? .preview : .idle
        calculate()
    }

    func setMode(_ value: ToolboxTravelMode) {
        guard !active, mode != value else { return }
        guard let draft else { mode = value; return }
        let wasEnabled = guideEnabled
        prepare(.init(origin: draft.origin, stops: draft.stops, mode: value), modelID: modelID,
                routeID: routeID, conversationID: linkedConversationID, revision: savedRevision, name: routeName)
        guideEnabled = wasEnabled && value != .transit
    }

    func editStops(_ stops: [ToolboxTripStop]) {
        guard !active, let draft else { return }
        let enabled = guideEnabled
        let change = ToolboxTripDraft(origin: draft.origin, stops: stops, mode: draft.mode)
        guard change.isValid else { return }
        prepare(change, modelID: modelID, routeID: routeID, conversationID: linkedConversationID,
                revision: savedRevision, name: routeName)
        guideEnabled = enabled
    }

    func selectRoute(_ id: UUID) {
        guard phase == .preview, let selection = routes.first(where: { $0.id == id }) else { return }
        selectedID = id
        legWindow[0] = selection
        updateEstimates(distance: selection.distance, duration: selection.duration)
    }

    func calculate() {
        guard !active, let draft, mode.directions != nil else { return }
        wantsStart = false
        if let origin = draft.origin { requestRoute(from: nil, source: origin) }
        else { locateForPreview() }
    }

    func start(locale: Locale) {
        guard (phase == .preview || (phase == .idle && mode == .transit)), destination != nil, resumeCheckpoint == nil,
              mode == .transit || route != nil else { return }
        self.locale = locale
        if mode == .transit { activate(nil, at: nil); return }
        wantsStart = true
        locateForPreview()
    }

    func repeatInstruction(onceWhileMuted: Bool = false) {
        guard ToolboxNavigationTurn.canSpeak(muted: muted, onceWhileMuted: onceWhileMuted, live: liveProgress != nil),
              let maneuver, let step else { return }
        speak(step.text, ahead: maneuver.distance, followOn: followOn)
    }

    private func speak(_ instruction: String, ahead distance: Double, followOn: ToolboxNavigationTurn.FollowOn?) {
        voice.say(ToolboxNavigationTurn.spokenText(instruction, ahead: distance, locale: locale, followOn: followOn), locale: locale)
    }

    func toggleMute() {
        muted.toggle()
        if muted { voice.stop() }
    }

    func openInMaps() async -> Bool {
        let index = trip?.completedCount ?? 0
        guard let draft else { return false }
        let stops = trip?.stops ?? draft.stops
        guard stops.indices.contains(index) else { return false }
        let source = index > 0 ? stops[index - 1].place : draft.origin
        guard let url = ToolboxTripDraft.appleMapsURL(from: source, to: stops[index].place, mode: mode) else { return false }
        return await UIApplication.shared.open(url)
    }

    func replacementDraft(_ proposed: ToolboxTripDraft) -> ToolboxTripDraft? {
        guard active, let trip, proposed.mode == mode,
              trip.canReplaceRemaining(with: proposed.stops, revision: proposed.baseRevision ?? trip.revision) else { return nil }
        return ToolboxTripDraft(origin: nil, stops: proposed.stops, mode: mode, baseRevision: trip.revision)
    }

    func previewReplacement(_ proposal: ToolboxTripDraft) async throws -> [ToolboxNavigationRoute] {
        guard let revision = proposal.baseRevision, let trip,
              trip.canReplaceRemaining(with: proposal.stops, revision: revision),
              let first = proposal.stops.first else { throw ReplacementIssue.stale }
        if mode == .transit { return [] }
        guard let start = currentTripLocation else { throw ReplacementIssue.stale }
        let options = try await mapService.leg(from: start, to: first.place, mode: mode, index: trip.completedCount)
        guard revision == self.trip?.revision else { throw ReplacementIssue.stale }
        return options
    }

    enum ReplacementIssue: Error { case stale }

    func replaceRemaining(_ proposal: ToolboxTripDraft, preview: [ToolboxNavigationRoute], modelID: UUID?) async throws {
        guard active, let revision = proposal.baseRevision, revision == trip?.revision else { throw ReplacementIssue.stale }
        let replacement: [ToolboxNavigationRoute]
        if mode == .transit {
            replacement = []
        } else if let position = currentTripLocation, let first = preview.first, first.start.distance(from: position) <= 50 {
            replacement = preview
        } else {
            replacement = try await previewReplacement(proposal)
        }
        try Task.checkCancellation()
        let first = replacement.first
        guard active, var current = trip,
              UIApplication.shared.applicationState == .active,
              mode == .transit || (currentTripLocation.map { first?.start.distance(from: $0) ?? .infinity } ?? .infinity) <= 120,
              current.replaceRemaining(with: proposal.stops, revision: revision) else { throw ReplacementIssue.stale }
        cancelRoute()
        clearLegs()
        voice.stop()
        arrivedGuide = nil
        self.modelID = modelID ?? self.modelID
        draft = .init(origin: draft?.origin, stops: current.stops, mode: mode)
        trip = current
        destination = current.next?.place
        routes = replacement
        selectedID = first?.id
        if let first { install(first, index: current.completedCount) }
        phase = current.waitingAtStop ? .atStop : .guiding
        persistCheckpoint()
        if let fix { consumeLive(.fix(fix)) }
    }

    func continueToNextStop() {
        guard phase == .atStop, let next = trip?.next else { return }
        if mode == .transit {
            trip?.continueFromStop()
            phase = .guiding
            destination = next.place
            persistCheckpoint()
            return
        }
        guard let start = currentTripLocation else { issue = .noLocation; return }
        requestRoute(from: start, continuing: next)
    }

    func clearDestination() {
        guard !active else { return }
        end()
        draft = nil
        destination = nil
        routes = []
        clearLegs()
        selectedID = nil
        phase = .idle
    }

    func clearActiveNavigation() {
        if active { finishActivity(.ended) }
        end()
        clearDestination()
    }

    func end() {
        stopTracking()
        stopPreview()
        cancelRoute()
        wantsStart = false
        trip = nil
        resetGuide()
        if let draft, let first = draft.stops.first, destination?.name != first.place.name {
            destination = first.place
            routes = []
            selectedID = nil
            clearLegs()
        }
        phase = route == nil ? .idle : .preview
        issue = nil
        failedLeg = nil
        fix = nil
        resumePending = nil
    }

    private func locateForPreview() {
        guard request == nil else { return }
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
        if wantsStart, resumePending?.waitingAtStop == true {
            activate(nil, at: sample)
        } else if wantsStart, let route, route.start.distance(from: Self.position(sample)) <= max(80, sample.accuracy * 2),
           route.progress.offset(of: route.point(Self.position(sample).coordinate), atOrAfter: 0, expected: 0) ?? .infinity <= 150 {
            activate(route, at: sample)
        } else {
            requestRoute(from: Self.position(sample), startFix: sample)
        }
    }

    private func previewFailed(_ error: Issue) {
        stopPreview()
        wantsStart = false
        issue = error
        phase = route == nil ? .idle : .preview
    }

    private func requestRoute(from start: CLLocation?, source: ToolboxMapPlace? = nil, startFix: SendableLocation? = nil,
                              replacing: Bool = false, continuing: ToolboxTripStop? = nil) {
        guard request == nil, let draft, mode.directions != nil else { return }
        let index = trip?.completedCount ?? resumePending?.completedCount ?? 0
        guard draft.stops.indices.contains(index) else { return }
        let stop = continuing ?? trip?.next ?? draft.stops[index]
        cancelLookahead()
        cancelEstimate()
        let id = UUID()
        requestID = id
        let travel = mode
        if replacing {
            guidanceState = .rerouting
            nextReroute = .now.addingTimeInterval(20)
        } else if continuing == nil {
            phase = .planning
        }
        issue = nil
        failedLeg = nil
        request = Task { [weak self] in
            guard let self else { return }
            do {
                let position: CLLocation
                if let start { position = start }
                else if let source { position = try await self.mapService.resolve(source, index: index).location }
                else { throw ToolboxMapService.Issue.placeUnavailable(leg: index) }
                let choices = try await self.mapService.leg(from: position, to: stop.place, mode: travel,
                    alternatives: !self.active && self.resumePending == nil && draft.stops.count == 1, index: index)
                guard self.requestID == id, !Task.isCancelled, let first = choices.first else { return }
                self.request = nil
                self.routes = choices
                self.selectedID = first.id
                self.legWindow[index] = first
                if self.active {
                    guard self.trip?.next?.id == stop.id else { return }
                    self.destination = stop.place
                    if continuing != nil {
                        self.arrivedGuide = nil
                        self.voice.stopGuide()
                        self.trip?.continueFromStop()
                        self.phase = .guiding
                        self.persistCheckpoint()
                    }
                    self.install(first, index: index)
                    if let fix = self.fix, Self.usable(fix, accuracy: 50) { self.consumeLive(.fix(fix)) }
                } else if self.wantsStart {
                    if let startFix, Self.usable(startFix, accuracy: 50) { self.activate(first, at: startFix) }
                    else { self.locateForPreview() }
                } else {
                    self.phase = .preview
                    self.prepareUpcomingLegs()
                }
            } catch {
                guard self.requestID == id, !Task.isCancelled else { return }
                self.request = nil
                let issue = self.reportLegFailure(error, fallback: index)
                if continuing != nil { self.issue = issue }
                else { self.routeFailed(issue, replacing: replacing) }
            }
        }
    }

    @discardableResult
    private func reportLegFailure(_ error: any Error, fallback: Int) -> Issue {
        failedLeg = ((error as? ToolboxMapService.Issue)?.index ?? fallback) + 1
        switch error {
        case ToolboxMapService.Issue.noRoute: return .noRoute
        case ToolboxMapService.Issue.placeUnavailable: return .placeUnavailable
        case ToolboxMapService.Issue.throttled: return .throttled
        default: return .connection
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

    private func activate(_ route: ToolboxNavigationRoute?, at sample: SendableLocation?) {
        guard UIApplication.shared.applicationState == .active, let draft, !active, request == nil else {
            previewFailed(.couldNotStart)
            return
        }
        let recovery = resumePending
        let progress = recovery?.progress ?? ToolboxTripProgress(stops: draft.stops)
        guard mode == .transit || (sample != nil && (route != nil || progress.waitingAtStop)) else {
            previewFailed(.couldNotStart)
            return
        }
        let id = UUID()
        requestID = id
        let checkpoint = recovery ?? ToolboxRouteCheckpoint(id: UUID(), routeID: routeID, planRevision: savedRevision,
            conversationID: linkedConversationID, draft: draft, progress: progress, recording: false, sequence: 0, startedAt: .now)
        let previous = journal
        phase = .planning
        request = Task { [weak self] in
            guard let self else { return }
            await previous?.value
            guard self.requestID == id, !Task.isCancelled else { return }
            do {
                if recovery == nil {
                    try await self.archive.writeCheckpoint(checkpoint, starting: true)
                } else if try await self.archive.active()?.id != checkpoint.id {
                    throw ToolboxRouteArchive.Issue.stale
                }
            } catch {
                guard self.requestID == id else { return }
                self.request = nil
                self.storageFailed = true
                self.resumePending = nil
                self.previewFailed(.couldNotStart)
                await self.loadRecovery()
                return
            }
            guard self.requestID == id, !Task.isCancelled else {
                await self.loadRecovery()
                return
            }
            self.request = nil
            self.wantsStart = false
            self.resumePending = nil
            guard UIApplication.shared.applicationState == .active,
                  self.mode == .transit || self.beginLiveLocation() else {
                self.resumeCheckpoint = checkpoint
                self.previewFailed(.couldNotStart)
                return
            }
            self.resumeCheckpoint = nil
            self.storageFailed = false
            self.activityID = checkpoint.id
            self.activityStartedAt = checkpoint.startedAt
            self.activitySequence = checkpoint.sequence
            self.trip = progress
            self.destination = progress.next?.place
            self.recording = checkpoint.recording
            self.trackSampler.interrupt()
            self.phase = progress.waitingAtStop ? .atStop : .guiding
            if let route { self.install(route, index: progress.completedCount) }
            if self.mode != .transit { self.monitorNetwork() }
            else if self.recording && !self.beginLiveLocation() {
                self.recording = false
                self.issue = .permission
                self.persistCheckpoint()
            }
            if let sample { self.consumeLive(.fix(sample)) }
        }
    }

    private func beginLiveLocation() -> Bool {
        if liveOwner != nil { return true }
        let owner = UUID()
        guard location.beginNavigationObservation(owner: owner, driving: mode == .driving, receive: { [weak self] event in
            guard let self, self.liveOwner == owner else { return }
            if self.phase == .guiding, self.mode != .transit, case .fix(let sample) = event {
                if let current = self.fix, sample.timestamp < current.timestamp { return }
                switch self.signal.receive(sample.timestamp, usable: Self.usable(sample, accuracy: 50), now: .now) {
                case .ignore: return
                case .suspend:
                    if self.fix != nil || self.guidanceState != .locating { self.loseSignal() }
                    return
                case .use: break
                }
            }
            self.consumeLive(event)
        }) else { return false }
        liveOwner = owner
        return true
    }

    private func install(_ route: ToolboxNavigationRoute, index: Int) {
        legWindow[index] = route
        legWindow = legWindow.filter { index <= $0.key && $0.key <= index + 2 }
        invalidateGuideWindow()
        tracker = route.progress
        maneuvers = .init(offsets: route.steps.map(\.offset), mode: mode.guidanceMode)
        maneuver = nil
        confirmedDeviation = false
        guidanceState = .locating
        updateEstimates(distance: route.distance, duration: route.duration)
        prepareUpcomingLegs()
    }

    private func updateEstimates(distance: Double, duration: Double) {
        let index = trip?.completedCount ?? 0
        let count = trip?.stops.count ?? draft?.stops.count ?? 0
        nextStopDuration = duration
        let last = count - 1
        let futureStart = index + 1
        if futureStart > last {
            remainingDistance = distance
            remainingDuration = duration
            return
        }
        if let tail = estimateSuffix[futureStart] {
            remainingDistance = distance + tail.distanceMeters
            remainingDuration = duration + tail.durationSeconds
            return
        }
        guard last - futureStart < 2 else { remainingDistance = nil; remainingDuration = nil; return }
        let future = (futureStart...last).compactMap { legWindow[$0] }
        guard future.count == last - index else { remainingDistance = nil; remainingDuration = nil; return }
        remainingDistance = future.reduce(distance) { $0 + $1.distance }
        remainingDuration = future.reduce(duration) { $0 + $1.duration }
    }

    private func consumeLive(_ event: NavigationLocationEvent) {
        guard active else { return }
        switch event {
        case .permissionLost:
            liveOwner = nil
            breakTrack()
            if mode == .transit {
                recording = false
                persistCheckpoint()
                issue = .permission
            } else {
                resumeCheckpoint = persistCheckpoint()
                activityID = nil
                recording = false
                end()
                issue = .permission
            }
        case .waiting:
            if phase == .guiding, mode != .transit { loseSignal() }
            else { breakTrack() }
        case .fix(let sample):
            guard Self.usable(sample, accuracy: 50) else { return }
            if let previous = fix, sample.timestamp < previous.timestamp { return }
            if mode == .driving { drivingCourse.observe(speed: sample.speed, course: sample.course) }
            if fix != sample { fix = sample }
            if phase == .guiding, recording { record(sample) }
            if phase == .atStop {
                playArrivedGuide()
                return
            }
            guard mode != .transit else { return }
            armWatchdog(sample.timestamp)
            if request != nil {
                if guidanceState != .rerouting { guidanceState = .rerouting }
                return
            }
            guard let route, var tracker else {
                guidanceState = .disconnected
                retryReroute()
                return
            }
            let previousRemaining = tracker.remainingDistance
            let result = tracker.observe(point: route.point(Self.position(sample).coordinate), accuracy: sample.accuracy,
                                         speed: sample.speed, timestamp: sample.timestamp, course: sample.course)
            guard result != .waiting else { return }
            self.tracker = tracker
            if result == .arrived || passedWaypoint(sample, previousRemaining: previousRemaining) {
                arrive(at: sample)
                return
            }
            switch result {
            case .onRoute:
                guidanceState = .following
                issue = nil
                confirmedDeviation = false
                let fraction = tracker.remainingDistance / tracker.totalDistance
                updateEstimates(distance: route.distance * fraction, duration: route.duration * fraction)
                let previousIndex = maneuver?.index
                maneuver = maneuvers?.observe(travelled: tracker.travelled, speed: sample.speed)
                if previousIndex != nil, previousIndex != maneuver?.index { voice.stop() }
                if !muted, let next = maneuver, let prompt = next.prompt, let step {
                    speak(step.text, ahead: prompt == .upcoming ? next.distance : 0,
                          followOn: prompt == .upcoming ? followOn : nil)
                }
                prepareUpcomingLegs()
                updateGuide(route: route, travelled: tracker.travelled, speed: sample.speed)
            case .offRoute, .reroute:
                voice.stop()
                maneuver = nil
                invalidateGuideWindow()
                if result == .reroute { confirmedDeviation = true }
                let lostRoute = guidanceState == .disconnected
                guidanceState = lostRoute || !online ? .disconnected : .offRoute
                if result == .reroute, online, Date.now >= nextReroute { requestRoute(from: Self.position(sample), replacing: true) }
            case .arrived, .waiting:
                break
            }
        }
    }

    private func passedWaypoint(_ sample: SendableLocation, previousRemaining: Double) -> Bool {
        guard let trip, trip.next?.behavior == .passThrough, (sample.speed ?? 0) >= 2,
              previousRemaining <= max(65, (sample.speed ?? 0) * 3),
              let nextLeg = legWindow[trip.completedCount + 1] else { return false }
        let window = min(nextLeg.progress.totalDistance, max(65, (sample.speed ?? 0) * 4))
        let position = nextLeg.point(Self.position(sample).coordinate)
        guard let offset = nextLeg.progress.corridorOffset(of: position, between: 0...window, maxDistance: max(12, sample.accuracy)),
              offset > max(12, sample.accuracy) else { return false }
        // The next leg can initially overlap the current one (a U-turn).
        // Position alone cannot disambiguate that crossing.
        guard let course = sample.course, course >= 0,
              let near = nextLeg.coordinate(at: offset), let ahead = nextLeg.coordinate(at: min(nextLeg.progress.totalDistance, offset + 15)) else { return false }
        let a = MKMapPoint(near), b = MKMapPoint(ahead)
        guard a.x != b.x || a.y != b.y else { return false }
        let bearing = atan2(b.x - a.x, a.y - b.y) * 180 / .pi
        return abs((bearing - course).remainder(dividingBy: 360)) < 55
    }

    func completeTransitLeg() {
        guard mode == .transit, phase == .guiding else { return }
        arrive(at: nil)
    }

    private func arrive(at sample: SendableLocation?) {
        guard var progress = trip, let stop = progress.next,
              let outcome = progress.arrive(at: stop.id) else { return }
        trip = progress
        cancelLookahead()
        cancelEstimate()
        legWindow = legWindow.filter { progress.upcomingLegs.contains($0.key) }
        lastReachedStopID = stop.id
        arrivedGuide = outcome == .advance ? nil : preparedGuides.first { $0.candidate.stopID == stop.id && $0.story.cue == .arrival }
        invalidateGuideWindow()
        switch outcome {
        case .advance:
            destination = progress.next?.place
            persistCheckpoint()
            guard mode != .transit else { return }
            if let nextLeg = legWindow[progress.completedCount] {
                routes = [nextLeg]
                selectedID = nextLeg.id
                install(nextLeg, index: progress.completedCount)
                if let sample { consumeLive(.fix(sample)) }
            } else {
                routes = []
                selectedID = nil
                tracker = nil
                maneuver = nil
                nextStopDuration = nil
                remainingDuration = nil
                remainingDistance = nil
                guidanceState = .disconnected
                nextReroute = .distantPast
                retryReroute()
            }
        case .pause:
            phase = .atStop
            breakTrack()
            persistCheckpoint()
            tracker = nil
            maneuver = nil
            if let nextLeg = legWindow[progress.completedCount] {
                updateEstimates(distance: nextLeg.distance, duration: nextLeg.duration)
            } else {
                nextStopDuration = nil
                remainingDistance = nil
                remainingDuration = nil
            }
            announceArrival(stop.place.name)
        case .finish:
            destination = stop.place
            finishActivity(.completed)
            stopTracking()
            fix = nil
            routes = []
            selectedID = nil
            phase = .arrived
            announceArrival(stop.place.name)
        }
    }

    private func announceArrival(_ name: String) {
        guard !muted else { return }
        voice.say(navigationText("已到达\(name)", "You've arrived at \(name)", locale), locale: locale) { [weak self] in
            self?.playArrivedGuide()
        }
    }

    func retryReroute() {
        guard rerouteStatus == .ready, let fix = liveFix else { return }
        requestRoute(from: Self.position(fix), replacing: true)
    }

    private func monitorNetwork() {
        let monitor = NWPathMonitor()
        let owner = liveOwner
        network = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.active, self.liveOwner == owner else { return }
                if self.online != available { self.online = available }
                if !available && self.guidanceState == .offRoute {
                    self.guidanceState = .disconnected
                } else if available { self.retryReroute() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.floeagent.navigation.network"))
    }

    private func armWatchdog(_ timestamp: Date) {
        signalWatchdog?.cancel()
        signalWatchdog = Task { [weak self] in
            let lifetime = max(0, timestamp.addingTimeInterval(15).timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled, let self, self.phase == .guiding, self.fix?.timestamp == timestamp else { return }
            self.loseSignal()
        }
    }

    private func loseSignal() {
        fix = nil
        maneuver = nil
        breakTrack()
        guidanceState = .locating
        confirmedDeviation = false
        tracker?.suspend()
        invalidateGuideWindow()
        voice.stop()
    }

    private func stopTracking() {
        drivingCourse = .init()
        signal = .init()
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
        nextStopDuration = nil
        cancelLookahead()
        cancelEstimate()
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
        request?.cancel()
        request = nil
        cancelLookahead()
        cancelEstimate()
    }

    private static func position(_ fix: SendableLocation) -> CLLocation {
        .init(latitude: fix.latitude, longitude: fix.longitude)
    }

    static func usable(_ fix: SendableLocation, accuracy: Double) -> Bool {
        ToolboxNavigationReadout.fresh(fix.timestamp, now: .now) && fix.accuracy > 0 && fix.accuracy <= accuracy
            && CLLocationCoordinate2DIsValid(position(fix).coordinate)
    }
}

extension ToolboxNavigationSession {
    func coordinate(for stop: ToolboxTripStop, at index: Int) -> CLLocationCoordinate2D? {
        if let leg = legWindow[index] { return leg.coordinate(at: leg.progress.totalDistance) }
        return stop.place.coordinate
    }

    private func clearLegs() {
        cancelLookahead()
        cancelEstimate()
        legWindow = [:]
        fullEstimates = [:]
        estimateSuffix = [:]
        estimatesCalculated = 0
        upcomingFailedLeg = nil
        estimatesFailedLeg = nil
        nextLookaheadAttempt = .distantPast
    }

    private func cancelLookahead() {
        lookaheadID = UUID()
        lookahead?.cancel()
        lookahead = nil
    }

    private func cancelEstimate() {
        estimateID = UUID()
        estimateTask?.cancel()
        estimateTask = nil
        estimating = false
    }

    private func prepareUpcomingLegs() {
        guard mode.directions != nil, request == nil, lookahead == nil, estimateTask == nil,
              Date.now >= nextLookaheadAttempt, active || phase == .preview,
              let stops = trip?.stops ?? draft?.stops else { return }
        let current = trip?.completedCount ?? 0
        let upper = min(current + 3, stops.count)
        guard current + 1 < upper else { return }
        let wanted = ((current + 1)..<upper).filter { legWindow[$0] == nil }
        guard let first = wanted.first else { return }
        let token = UUID()
        lookaheadID = token
        let travel = mode
        lookahead = Task { [weak self] in
            guard let self else { return }
            defer { if self.lookaheadID == token { self.lookahead = nil } }
            do {
                for index in wanted {
                    try Task.checkCancellation()
                    let start = try await self.legOrigin(index: index, stops: stops)
                    let next = try await self.mapService.leg(from: start, to: stops[index].place, mode: travel, index: index)
                    guard self.lookaheadID == token, !Task.isCancelled else { return }
                    self.legWindow[index] = next.first
                }
                self.upcomingFailedLeg = nil
                self.refreshEstimates()
            } catch {
                guard self.lookaheadID == token, !Task.isCancelled else { return }
                self.upcomingFailedLeg = ((error as? ToolboxMapService.Issue)?.index ?? first) + 1
                self.nextLookaheadAttempt = .now.addingTimeInterval(25)
            }
        }
    }

    func estimateWholeRoute() {
        guard let stops = trip?.stops ?? draft?.stops, let route, request == nil, estimateTask == nil,
              mode.directions != nil else { return }
        let first = trip?.completedCount ?? 0
        guard first + 1 < stops.count else { return }
        cancelLookahead()
        let token = UUID()
        estimateID = token
        let travel = mode
        estimating = true
        estimatesFailedLeg = nil
        fullEstimates[first] = .init(distanceMeters: route.distance, durationSeconds: route.duration)
        estimateTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.estimateID == token {
                    self.estimateTask = nil
                    self.estimating = false
                    self.prepareUpcomingLegs()
                }
            }
            for index in (first + 1)..<stops.count {
                if self.fullEstimates[index] == nil {
                    do {
                        let estimate: ToolboxMapResult.Leg
                        if let leg = self.legWindow[index] {
                            estimate = .init(distanceMeters: leg.distance, durationSeconds: leg.duration)
                        } else {
                            try await Task.sleep(for: .milliseconds(500))
                            let start = try await self.legOrigin(index: index, stops: stops)
                            estimate = try await self.mapService.estimate(from: start, to: stops[index].place, mode: travel, index: index)
                        }
                        guard self.estimateID == token, !Task.isCancelled else { return }
                        self.fullEstimates[index] = estimate
                    } catch {
                        guard self.estimateID == token, !Task.isCancelled else { return }
                        self.estimatesFailedLeg = index + 1
                        return
                    }
                }
                self.estimatesCalculated = index - first + 1
            }
            var distance = 0.0
            var duration = 0.0
            for index in (first..<stops.count).reversed() {
                guard let estimate = self.fullEstimates[index] else { break }
                distance += estimate.distanceMeters
                duration += estimate.durationSeconds
                self.estimateSuffix[index] = .init(distanceMeters: distance, durationSeconds: duration)
            }
            self.refreshEstimates()
        }
    }

    private func legOrigin(index: Int, stops: [ToolboxTripStop]) async throws -> CLLocation {
        if let previous = legWindow[index - 1], let end = previous.coordinate(at: previous.progress.totalDistance) {
            return CLLocation(latitude: end.latitude, longitude: end.longitude)
        }
        return try await mapService.resolve(stops[index - 1].place, index: index).location
    }

    private func refreshEstimates() {
        let index = trip?.completedCount ?? 0
        guard let current = phase == .atStop ? legWindow[index] : route else { return }
        let fraction = tracker.map { $0.remainingDistance / $0.totalDistance } ?? 1
        updateEstimates(distance: current.distance * fraction, duration: current.duration * fraction)
    }
}

extension ToolboxNavigationSession {
    func saveRoute(named name: String) async throws {
        guard let draft else { throw ToolboxRouteArchive.Issue.unavailable }
        let saved = try await archive.save(.init(routeID: routeID, previousRevision: savedRevision,
            conversationID: linkedConversationID, name: name, draft: draft))
        guard routeID == saved.routeID else { return }
        savedRevision = saved.id
        routeName = saved.name
        NotificationCenter.default.post(name: .floeSavedRoutesChanged, object: nil)
        persistCheckpoint()
    }

    func detachConversation(_ id: UUID) async {
        if linkedConversationID == id {
            linkedConversationID = nil
            persistCheckpoint()
        }
        do {
            try await archive.discardProposals(for: id)
            if resumeCheckpoint?.conversationID == id { await loadRecovery() }
            NotificationCenter.default.post(name: .floeSavedRoutesChanged, object: nil)
        } catch { storageFailed = true }
    }

    func resume(locale: Locale) {
        guard !active, request == nil, let checkpoint = resumeCheckpoint, checkpoint.progress?.next != nil else { return }
        cancelRoute()
        stopPreview()
        clearLegs()
        resetGuide()
        self.locale = locale
        routeID = checkpoint.routeID
        savedRevision = checkpoint.planRevision
        linkedConversationID = checkpoint.conversationID
        draft = checkpoint.draft
        destination = checkpoint.progress?.next?.place
        mode = checkpoint.draft.mode
        routes = []
        selectedID = nil
        resumePending = checkpoint
        issue = nil
        if mode == .transit { activate(nil, at: nil) }
        else { wantsStart = true; locateForPreview() }
    }

    func discardRecovery() async {
        guard let value = resumeCheckpoint, let progress = value.progress, request == nil else { return }
        let stopped = ToolboxRouteCheckpoint(id: value.id, routeID: value.routeID, planRevision: value.planRevision,
            conversationID: value.conversationID, draft: value.draft, progress: progress, recording: false,
            sequence: value.sequence + 1, startedAt: value.startedAt, state: .ended)
        await journal?.value
        do {
            guard try await archive.writeCheckpoint(stopped) else { throw ToolboxRouteArchive.Issue.stale }
            if resumeCheckpoint?.id == value.id { resumeCheckpoint = nil }
        } catch { storageFailed = true }
    }

    func toggleTrackRecording() {
        guard active, let activityID, !recordingTransition else { return }
        if recording {
            recording = false
            breakTrack()
            if mode == .transit, let liveOwner {
                location.endNavigationObservation(owner: liveOwner)
                self.liveOwner = nil
            }
            persistCheckpoint()
            return
        }
        if liveOwner != nil {
            recording = true
            trackSampler.interrupt()
            persistCheckpoint()
            return
        }
        recordingTransition = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.recordingTransition = false }
            _ = try? await self.location.currentLocation()
            guard self.active, self.activityID == activityID else { return }
            guard self.beginLiveLocation() else { self.issue = .permission; return }
            self.recording = true
            self.trackSampler.interrupt()
            self.persistCheckpoint()
        }
    }

    @discardableResult
    private func persistCheckpoint(_ state: ToolboxRouteCheckpoint.State = .active) -> ToolboxRouteCheckpoint? {
        guard let activityID, let draft, let trip else { return nil }
        activitySequence += 1
        let value = ToolboxRouteCheckpoint(id: activityID, routeID: routeID, planRevision: savedRevision,
            conversationID: linkedConversationID, draft: draft, progress: trip, recording: recording,
            sequence: activitySequence, startedAt: activityStartedAt, state: state)
        enqueueArchiveWrite {
            guard try await ToolboxRouteLibrary.archive.writeCheckpoint(value) else { throw ToolboxRouteArchive.Issue.stale }
        }
        return value
    }

    private func finishActivity(_ state: ToolboxRouteCheckpoint.State) {
        breakTrack()
        recording = false
        persistCheckpoint(state)
        activityID = nil
        resumeCheckpoint = nil
    }

    private func record(_ sample: SendableLocation) {
        if let point = trackSampler.sample(latitude: sample.latitude, longitude: sample.longitude, accuracy: sample.accuracy, at: sample.timestamp) {
            trackBuffer.append(point)
            if trackBuffer.count >= 8 || Date.now.timeIntervalSince(trackFlush) >= 8 { flushTrack() }
        }
    }

    private func breakTrack() {
        flushTrack()
        trackSampler.interrupt()
    }

    private func flushTrack() {
        guard let activityID, !trackBuffer.isEmpty else { return }
        let points = trackBuffer
        let batch = UUID()
        trackBuffer.removeAll(keepingCapacity: true)
        trackFlush = .now
        enqueueArchiveWrite { try await ToolboxRouteLibrary.archive.appendTrack(points, activityID: activityID, batch: batch) }
    }

    private func enqueueArchiveWrite(_ write: @escaping @Sendable () async throws -> Void) {
        let previous = journal
        journal = Task { [weak self] in
            await previous?.value
            do { try await write() }
            catch { self?.storageFailed = true }
        }
    }
}

extension ToolboxNavigationSession {
    func installGuideModel(_ model: ToolboxGuideModel) { guideModel = model }

    func toggleGuide() {
        guard mode != .transit, AppleCapabilityPreferences.isEnabled(.maps) else { return }
        guideEnabled.toggle()
        if !guideEnabled {
            invalidateGuideWindow()
            arrivedGuide = nil
            voice.stopGuide()
        } else if let route, let tracker, phase == .guiding, guidanceState == .following {
            updateGuide(route: route, travelled: tracker.travelled, speed: fix?.speed)
        }
    }

    func previewGuide(_ place: ToolboxMapPlace, language: Locale) async throws -> ToolboxGuideStory? {
        try await guideModel?.explain(place, modelID: modelID, locale: language)
    }

    func replayGuide() {
        guard !muted, let storyAudio else { return }
        _ = voice.playGuide(storyAudio, manual: true)
    }

    func skipGuide() {
        voice.stopGuide()
    }

    func guideCandidates() async throws -> [ToolboxGuideCandidate] {
        guard phase == .guiding, guidanceState == .following, let route, let tracker,
              UIApplication.shared.applicationState == .active else { return [] }
        let start = tracker.travelled
        let speed = guideSpeed(fix?.speed)
        let end = min(tracker.totalDistance, start + speed * 300)
        guard end > start else { return [] }
        // A geographic query returns a bounding area. Project each result
        // back onto the forward slice so parallel roads and earlier legs do
        // not qualify merely because they fall inside the search circle.
        let anchors = [start + (end - start) * 0.28, start + (end - start) * 0.75]
        let radius = max(350, min(2_000, (end - start) * 0.3 + 300))
        var candidates: [ToolboxGuideCandidate] = []
        if end == tracker.totalDistance, let stop = trip?.next, stop.behavior == .visit {
            candidates.append(.init(place: stop.place, offset: end, stopID: stop.id))
        }
        for offset in anchors {
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState == .active, self.route?.id == route.id,
                  let location = route.coordinate(at: offset) else { break }
            for place in try await mapService.landmarks(near: location, radius: radius) {
                guard !candidates.contains(where: { $0.place.isSameStop(as: place) }),
                      let coordinate = place.coordinate,
                      let position = route.progress.corridorOffset(of: route.point(coordinate),
                                                                   between: start...end, maxDistance: 180),
                      position >= start + min(35, speed * 10) else { continue }
                candidates.append(.init(place: place, offset: position, stopID: nil))
            }
        }
        guard self.route?.id == route.id, let current = self.tracker?.travelled else { return [] }
        return candidates.filter { $0.offset >= current }.sorted { $0.offset < $1.offset }
    }

    private func guideSpeed(_ value: Double?) -> Double {
        if let value, value >= 1, value.isFinite { return min(40, value) }
        switch mode {
        case .driving: return 13
        case .cycling: return 4
        case .walking, .transit: return 1.4
        }
    }

    private func updateGuide(route: ToolboxNavigationRoute, travelled: Double, speed: Double?) {
        guard guideEnabled, !muted, AppleCapabilityPreferences.isEnabled(.maps) else { return }
        let now = Date.now
        let approach = guideSpeed(speed) * 35
        preparedGuides.removeAll { $0.routeID != route.id || $0.candidate.offset < travelled }
        if (maneuver?.distance ?? .infinity) >= guideSpeed(speed) * 12,
           let index = preparedGuides.firstIndex(where: {
               $0.story.cue == .approaching && $0.candidate.offset <= travelled + approach
                   && guidePlayback.canPlay($0.story.place.id, at: now)
           }), play(preparedGuides[index], at: now) {
            preparedGuides.remove(at: index)
        }
        guard now >= nextGuideCheck, preparedGuides.count < 3, guideTask == nil, let guideModel,
              UIApplication.shared.applicationState == .active else { return }
        nextGuideCheck = now.addingTimeInterval(60)
        let generation = guideGeneration
        guideTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.guideGeneration == generation { self.guideTask = nil } }
            do {
                let candidates = try await self.guideCandidates().filter { !self.guideChoices.contains($0.place.id) }
                guard !candidates.isEmpty, self.guideGeneration == generation else { return }
                // Give a planned visit a slot in the batch even in a dense city.
                var options = Array(candidates.filter { $0.stopID == nil }.prefix(2))
                if let visit = candidates.first(where: { $0.stopID != nil }) { options.append(visit) }
                else if candidates.count > 2 { options.append(candidates[2]) }
                let choice = try await guideModel.decide(options, modelID: self.modelID, locale: self.locale)
                try Task.checkCancellation()
                guard self.guideGeneration == generation, self.guideEnabled else { return }
                self.guideChoices.formUnion(options.map(\.place.id))
                guard let choice, let candidate = options.first(where: { $0.place.id == choice.place.id }),
                      let audio = try await ToolboxSpokenAudio.render(choice.text, locale: self.locale, maximumSeconds: 40),
                      self.guideGeneration == generation, self.guideEnabled, self.route?.id == route.id,
                      candidate.offset >= (self.tracker?.travelled ?? .infinity) else { return }
                self.preparedGuides.append(.init(candidate: candidate, story: choice, audio: audio, routeID: route.id))
            } catch {
                // A failed provider or lost connection never affects guidance.
            }
        }
    }

    private func playArrivedGuide() {
        guard let entry = arrivedGuide, guideEnabled, !muted, entry.candidate.stopID == lastReachedStopID,
              phase == .atStop || phase == .arrived, guidePlayback.canPlay(entry.story.place.id, at: .now) else { return }
        if play(entry, at: .now) { arrivedGuide = nil }
    }

    private func play(_ entry: PreparedGuide, at now: Date) -> Bool {
        guard voice.playGuide(entry.audio, manual: false) else { return false }
        guidePlayback.started(entry.story.place.id, at: now)
        featuredStory = entry.story
        storyAudio = entry.audio
        return true
    }

    private func invalidateGuideWindow() {
        guideGeneration = UUID()
        guideTask?.cancel()
        guideTask = nil
        preparedGuides = []
        guideChoices = []
        nextGuideCheck = .distantPast
    }

    private func resetGuide() {
        invalidateGuideWindow()
        arrivedGuide = nil
        lastReachedStopID = nil
        guidePlayback = .init()
        featuredStory = nil
        storyAudio = nil
        guideEnabled = false
        voice.stopGuide()
    }
}

#endif
