// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum ToolboxTravelMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case driving, walking, cycling, transit
    public var id: Self { self }
}

public struct ToolboxMapPlace: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let address: String?
    public let latitude: Double?
    public let longitude: Double?
    public let applePlaceID: String?
    public let lookupQuery: String?
    public let userPin: Bool?

    public init(id: String, name: String, address: String? = nil, latitude: Double? = nil, longitude: Double? = nil,
                applePlaceID: String? = nil, lookupQuery: String? = nil, userPin: Bool? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.latitude = latitude
        self.longitude = longitude
        self.applePlaceID = applePlaceID
        self.lookupQuery = lookupQuery
        self.userPin = userPin
    }

    public var isValid: Bool {
        let positionValid = latitude.map { (-90...90).contains($0) } == true
            && longitude.map { (-180...180).contains($0) } == true
        let hasReference = applePlaceID?.isEmpty == false || lookupQuery?.isEmpty == false
        return !id.isEmpty && id.utf8.count <= 512 && !name.isEmpty && name.utf8.count <= 480
            && (address?.utf8.count ?? 0) <= 720
            && (applePlaceID?.utf8.count ?? 0) <= 512 && (lookupQuery?.utf8.count ?? 0) <= 500
            && (positionValid || (latitude == nil && longitude == nil && hasReference))
            && (userPin != true || positionValid)
    }

    public func isSameStop(as other: Self) -> Bool {
        if id == other.id { return true }
        if let applePlaceID, applePlaceID == other.applePlaceID { return true }
        guard let latitude, let longitude, let otherLatitude = other.latitude, let otherLongitude = other.longitude else { return false }
        return abs(latitude - otherLatitude) < 0.00005
            && abs((longitude - otherLongitude).remainder(dividingBy: 360)) < 0.00005
    }

    /// Keep the user's pin or a reference that can be resolved again. A MapKit
    /// result's coordinates, address and old geometry are temporary.
    public var savedReference: Self {
        if userPin == true {
            return Self(id: id, name: name, latitude: latitude, longitude: longitude, userPin: true)
        }
        let query = lookupQuery ?? name
        let key = String(query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).unicodeScalars.prefix(128))
        return Self(id: applePlaceID ?? key,
                    name: name, applePlaceID: applePlaceID, lookupQuery: query)
    }
}

public struct ToolboxTripStop: Codable, Hashable, Identifiable, Sendable {
    public enum Behavior: String, Codable, Sendable { case passThrough, visit }
    public let id: UUID
    public let place: ToolboxMapPlace
    public var behavior: Behavior

    public init(id: UUID = UUID(), place: ToolboxMapPlace, behavior: Behavior) {
        self.id = id
        self.place = place
        self.behavior = behavior
    }
}

/// A stateless preview. `origin == nil` means the device's location is needed
/// when the user opens it. That location and its route geometry are never encoded.
public struct ToolboxTripDraft: Codable, Hashable, Sendable {
    public let origin: ToolboxMapPlace?
    public let stops: [ToolboxTripStop]
    public let mode: ToolboxTravelMode
    public let baseRevision: UUID?

    public init(origin: ToolboxMapPlace?, stops: [ToolboxTripStop], mode: ToolboxTravelMode,
                baseRevision: UUID? = nil) {
        self.origin = origin
        self.stops = stops
        self.mode = mode
        self.baseRevision = baseRevision
    }

    public var isValid: Bool {
        guard origin?.isValid != false, baseRevision == nil || origin == nil,
              Self.validStops(stops) else { return false }
        return origin.map { !$0.isSameStop(as: stops[0].place) } ?? true
    }

    fileprivate static func validStops(_ stops: [ToolboxTripStop]) -> Bool {
        guard !stops.isEmpty, Set(stops.map(\.id)).count == stops.count,
              stops.allSatisfy({ $0.place.isValid }) else { return false }
        return !zip(stops, stops.dropFirst()).contains { $0.0.place.isSameStop(as: $0.1.place) }
    }

    public var savedReferences: Self {
        .init(origin: origin?.savedReference, stops: stops.map {
            .init(id: $0.id, place: $0.place.savedReference, behavior: $0.behavior)
        }, mode: mode, baseRevision: baseRevision)
    }

    public static func appleMapsURL(from source: ToolboxMapPlace?, to destination: ToolboxMapPlace,
                                    mode: ToolboxTravelMode) -> URL? {
        guard source?.isValid != false, destination.isValid else { return nil }
        func query(_ place: ToolboxMapPlace) -> String {
            if let latitude = place.latitude, let longitude = place.longitude { return "\(latitude),\(longitude)" }
            return place.lookupQuery ?? place.name
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.path = "/directions"
        var items = source.map { [URLQueryItem(name: "source", value: query($0))] } ?? []
        if let id = source?.applePlaceID { items.append(.init(name: "source-place-id", value: id)) }
        items += [.init(name: "destination", value: query(destination)), .init(name: "mode", value: mode.rawValue)]
        if let id = destination.applePlaceID { items.append(.init(name: "destination-place-id", value: id)) }
        components.queryItems = items
        return components.url
    }
}

/// Stop completion belongs to the trip, rather than to a replaceable leg calculation.
public struct ToolboxTripProgress: Sendable, Equatable {
    public enum Arrival: Sendable, Equatable { case advance, pause, finish }
    public private(set) var stops: [ToolboxTripStop]
    public private(set) var completedCount = 0
    public private(set) var waitingAtStop = false
    public private(set) var revision = UUID()

    public init(stops: [ToolboxTripStop]) { self.stops = stops }

    public init?(stops: [ToolboxTripStop], completedCount: Int, waitingAtStop: Bool, revision: UUID) {
        guard ToolboxTripDraft.validStops(stops), (0...stops.count).contains(completedCount),
              !waitingAtStop || (completedCount > 0 && completedCount < stops.count && stops[completedCount - 1].behavior == .visit) else { return nil }
        self.stops = stops
        self.completedCount = completedCount
        self.waitingAtStop = waitingAtStop
        self.revision = revision
    }

    public var next: ToolboxTripStop? { stops.dropFirst(completedCount).first }

    public var upcomingLegs: Range<Int> { completedCount..<min(completedCount + 3, stops.count) }

    public mutating func arrive(at stopID: UUID) -> Arrival? {
        guard !waitingAtStop, let stop = next, stop.id == stopID else { return nil }
        completedCount += 1
        revision = UUID()
        if next == nil { return .finish }
        waitingAtStop = stop.behavior == .visit
        return waitingAtStop ? .pause : .advance
    }

    public mutating func continueFromStop() {
        guard waitingAtStop else { return }
        waitingAtStop = false
        revision = UUID()
    }

    public func canReplaceRemaining(with replacement: [ToolboxTripStop], revision expected: UUID) -> Bool {
        expected == revision && next != nil && !replacement.isEmpty
            && ToolboxTripDraft.validStops(Array(stops.prefix(completedCount)) + replacement)
    }

    public mutating func replaceRemaining(with replacement: [ToolboxTripStop], revision expected: UUID) -> Bool {
        guard canReplaceRemaining(with: replacement, revision: expected) else { return false }
        stops = Array(stops.prefix(completedCount)) + replacement
        revision = UUID()
        return true
    }
}

public struct ToolboxGuideStory: Codable, Hashable, Sendable {
    public struct Source: Codable, Hashable, Sendable {
        public let title: String
        public let url: URL
        public init(title: String, url: URL) { self.title = title; self.url = url }
    }

    public enum Cue: String, Codable, Sendable { case approaching, arrival }
    public let place: ToolboxMapPlace
    public let text: String
    public let sources: [Source]
    public let cue: Cue

    public init(place: ToolboxMapPlace, text: String, sources: [Source], cue: Cue) {
        self.place = place
        self.text = text
        self.sources = sources
        self.cue = cue
    }

    public var isValid: Bool {
        place.isValid && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= 1_800 && (1...3).contains(sources.count)
            && sources.allSatisfy { $0.url.scheme == "https" && $0.url.host != nil
                && $0.url.user == nil && $0.url.password == nil && $0.url.absoluteString.utf8.count <= 1024 }
    }
}

/// Scope-limited admission for speech already chosen by the model.
public struct ToolboxGuidePlaybackGate: Sendable {
    private var played = Set<String>()
    private var lastStart: Date?

    public init() {}

    public func canPlay(_ id: String, at now: Date) -> Bool {
        !played.contains(id) && (lastStart.map { now.timeIntervalSince($0) >= 90 } ?? true)
    }

    public mutating func started(_ id: String, at now: Date) {
        played.insert(id)
        lastStart = now
    }
}
