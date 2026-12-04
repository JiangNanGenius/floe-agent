// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import Foundation
import UIKit
import MapKit
import FloeCore
import FloeTools
import FloeToolboxUtilities

struct ToolboxMapResult: Codable, Sendable {
    enum Status: String, Codable, Sendable {
        case places, ambiguous, placeNotFound, locationUnavailable, route, transit, legUnavailable, invalidStops
        case staleTrip, trip, noTrip, guide, guideUnavailable, landmarks, editingDraft
    }

    struct Leg: Codable, Sendable {
        let distanceMeters: Double
        let durationSeconds: Double
    }

    struct Trip: Codable, Sendable {
        let revision: UUID
        let mode: ToolboxTravelMode
        let nextStop: ToolboxTripStop?
        let remainingStops: [ToolboxTripStop]
        let nextSeconds: Double?
        let remainingSeconds: Double?
        let remainingMeters: Double?
        let nextInstruction: String?
        let state: String
        var remainingCount: Int? = nil
        var afterStopID: UUID? = nil

        var isValid: Bool {
            guard remainingStops.allSatisfy({ $0.place.isValid }), nextStop?.place.isValid != false else { return false }
            return remainingCount == nil || remainingStops.count <= 10
        }
    }

    struct Route: Codable, Sendable {
        let proposalID: UUID
        let routeID: UUID
        let mode: ToolboxTravelMode
        let stopCount: Int
        let preview: [ToolboxTripStop]
        let destination: String
        let replacement: Bool
    }

    struct Editing: Codable, Sendable {
        struct Stop: Codable, Sendable {
            let id: UUID
            let name: String
            let behavior: ToolboxTripStop.Behavior
        }
        let id: UUID
        let revision: UUID
        let stopCount: Int
        let destinationID: UUID
        let affected: [Stop]
    }

    var mapVersion = 1
    let status: Status
    var places: [ToolboxMapPlace]? = nil
    var field: String? = nil
    var draft: ToolboxTripDraft? = nil
    var legs: [Leg]? = nil
    var failedLeg: Int? = nil
    var trip: Trip? = nil
    var story: ToolboxGuideStory? = nil
    var modelID: UUID? = nil
    var route: Route? = nil
    var editing: Editing? = nil

    func output() throws -> ToolExecutionOutput {
        let data = try JSONEncoder().encode(self)
        return ToolExecutionOutput(digesting: String(decoding: data, as: UTF8.self), maximumSummaryCharacters: 20_000)
    }

    static func fromTool(_ name: String, status: String, summary: String?) -> Self? {
        guard ["ok", "succeeded", "success"].contains(status),
              [AppleMapsSearchTool.name, AppleMapsRouteTool.name, AppleMapsGuideTool.name, AppleMapsActiveTripTool.name].contains(name),
              let summary, summary.utf8.count <= 24_000,
              let result = try? JSONDecoder().decode(Self.self, from: Data(summary.utf8)), [1, 2].contains(result.mapVersion),
              result.status != .editingDraft,
              result.draft?.isValid != false, result.story?.isValid != false, result.trip?.isValid != false,
              (result.places?.count ?? 0) <= 5, result.places?.allSatisfy(\.isValid) != false,
              result.route.map({ $0.stopCount > 0 && $0.preview.count <= min(3, $0.stopCount)
                  && $0.preview.allSatisfy { $0.place.isValid } }) != false else { return nil }
        return result
    }
}

private enum MapToolAccess {
    @MainActor static func foreground(_ context: ToolContext) throws {
        try context.cancellation.throwIfCancelled()
        try Task.checkCancellation()
        guard !context.temporaryReadOnly, !context.publicWebOnly, AppleCapabilityPreferences.isEnabled(.maps),
              UIApplication.shared.applicationState == .active else {
            throw FloeError.validationFailed("Open Floe and enable Maps to use this feature.")
        }
    }

    @MainActor static func currentLocation(_ context: ToolContext) async throws -> CLLocation {
        guard context.mapCurrentLocationRequested, AppleCapabilityPreferences.isEnabled(.location) else {
            throw FloeError.validationFailed("Use an explicit starting place, or ask to use your current location with Location enabled.")
        }
        let value = try await LocationServicesCenter.shared.currentLocation()
        try foreground(context)
        return CLLocation(latitude: value.latitude, longitude: value.longitude)
    }

    static func valid(_ input: String) -> Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && input.utf8.count <= 500
    }

    @MainActor static func resolve(_ query: String, field: String) async throws -> ToolboxMapPlace {
        let places = try await ToolboxMapService().search(query)
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let exact = places.filter { place in
            matches(normalized, place: place)
        }
        if exact.count == 1, let place = exact.first { return place }
        let qualified = normalized.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if qualified.count == 2, !qualified[1].isEmpty {
            let matches = places.filter { place in
                place.name.localizedCaseInsensitiveCompare(qualified[0]) == .orderedSame
                    && place.address?.localizedCaseInsensitiveContains(qualified[1]) == true
            }
            if matches.count == 1, let place = matches.first { return place }
        }
        if places.count == 1, let place = places.first { return place }
        throw PlaceIssue(result: .init(status: places.isEmpty ? .placeNotFound : .ambiguous, places: places, field: field))
    }

    static func matches(_ query: String, place: ToolboxMapPlace) -> Bool {
        query == place.id || place.name.localizedCaseInsensitiveCompare(query) == .orderedSame
            || place.address?.localizedCaseInsensitiveCompare(query) == .orderedSame
    }

    static func takeExistingStop(_ query: String, from existing: inout [ToolboxTripStop]) -> ToolboxTripStop? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: query), let index = existing.firstIndex(where: { $0.id == id }) {
            return existing.remove(at: index)
        }
        let matches = existing.indices.filter { Self.matches(query, place: existing[$0].place) }
        guard matches.count == 1, let index = matches.first else { return nil }
        return existing.remove(at: index)
    }

    struct PlaceIssue: Error { let result: ToolboxMapResult }
}

struct AppleMapsSearchTool: AgentTool {
    struct Arguments: Decodable, Sendable {
        let query: String
        let latitude: Double?
        let longitude: Double?
        let nearCurrentLocation: Bool?
    }
    static let name = "apple.maps.search"
    static let toolDescription = "Search Apple Maps for public places by name, address or city. Set nearCurrentLocation only when the user asks for places near them. Returns up to five named places with public map coordinates."
    static let parametersJSON = #"{"type":"object","properties":{"query":{"type":"string"},"latitude":{"type":"number"},"longitude":{"type":"number"},"nearCurrentLocation":{"type":"boolean"}},"required":["query"],"additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = [.networkAccess]
    static let isSideEffecting = false

    func validate(_ args: Arguments) throws {
        let paired = args.latitude != nil && args.longitude != nil
        guard MapToolAccess.valid(args.query), paired || (args.latitude == nil && args.longitude == nil),
              (-90...90).contains(args.latitude ?? 0), (-180...180).contains(args.longitude ?? 0),
              args.nearCurrentLocation != true || !paired else { throw FloeError.validationFailed("Invalid place query or search region.") }
    }

    @MainActor func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        guard AppleCapabilityPreferences.isEnabled(.maps) else { throw FloeError.validationFailed("Maps is disabled.") }
        let temporary = context.temporaryReadOnly || context.publicWebOnly
        var center: CLLocationCoordinate2D?
        if args.nearCurrentLocation == true {
            try MapToolAccess.foreground(context)
            do { center = try await MapToolAccess.currentLocation(context).coordinate }
            catch {
                try context.cancellation.throwIfCancelled()
                try Task.checkCancellation()
                return try ToolboxMapResult(status: .locationUnavailable).output()
            }
        } else if let lat = args.latitude, let lon = args.longitude {
            center = .init(latitude: lat, longitude: lon)
        }
        let places = try await ToolboxMapService().search(args.query, center: center, limit: temporary ? 20 : 5)
        try context.cancellation.throwIfCancelled()
        guard !temporary else {
            let lines = places.compactMap { place -> String? in
                guard let latitude = place.latitude, let longitude = place.longitude else { return nil }
                return "name=\(place.name) address=\(place.address ?? "") latitude=\(latitude) longitude=\(longitude)"
            }
            return ToolExecutionOutput(digesting: "status=ok count=\(lines.count)\n" + lines.joined(separator: "\n"))
        }
        return try ToolboxMapResult(status: places.isEmpty ? .placeNotFound : .places,
                                    places: places, modelID: context.mapModelID).output()
    }
}

struct AppleMapsRouteTool: AgentTool {
    struct Arguments: Decodable, Sendable {
        enum Action: String, Decodable, Sendable { case begin, edit, preview }
        struct Waypoint: Decodable, Sendable { let place: String; let behavior: ToolboxTripStop.Behavior? }
        struct Edit: Decodable, Sendable {
            enum Operation: String, Decodable, Sendable { case insert, move, remove, setBehavior, destination }
            let operation: Operation
            let stopID: UUID?
            let beforeStopID: UUID?
            let place: String?
            let behavior: ToolboxTripStop.Behavior?
        }
        let action: Action?
        let draftID: UUID?
        let draftRevision: UUID?
        let edits: [Edit]?
        let origin: String?
        let useCurrentLocation: Bool?
        let destination: String?
        let mode: ToolboxTravelMode?
        let waypoints: [Waypoint]?
        let baseTripRevision: UUID?
    }
    static let name = "apple.maps.route"
    static let toolDescription = "Preview an ordered itinerary for user confirmation. For long routes, begin a draft with a destination, use edit in repeated batches with draftID and draftRevision, and preview the finished draft. For a live trip, begin with baseTripRevision to copy its entire remaining itinerary. Use stop IDs when editing. Estimates initially cover the first leg. Transit opens Apple Maps one leg at a time."
    static let parametersJSON = #"""
    {"type":"object","properties":{
    "action":{"type":"string","enum":["begin","edit","preview"]},"draftID":{"type":"string"},"draftRevision":{"type":"string"},
    "origin":{"type":"string"},"useCurrentLocation":{"type":"boolean"},"destination":{"type":"string"},
    "mode":{"type":"string","enum":["driving","walking","cycling","transit"]},"baseTripRevision":{"type":"string"},
    "waypoints":{"type":"array","items":{"type":"object","properties":{"place":{"type":"string"},"behavior":{"type":"string","enum":["passThrough","visit"]}},"required":["place"],"additionalProperties":false}},
    "edits":{"type":"array","maxItems":20,"items":{"type":"object","properties":{
      "operation":{"type":"string","enum":["insert","move","remove","setBehavior","destination"]},
      "stopID":{"type":"string"},"beforeStopID":{"type":"string","description":"An omitted anchor means just before the destination."},
      "place":{"type":"string"},"behavior":{"type":"string","enum":["passThrough","visit"]}},"required":["operation"],"additionalProperties":false}}
    },"additionalProperties":false}
    """#
    static let riskLabels: Set<RiskLabel> = [.networkAccess]
    static let isSideEffecting = false

    func validate(_ args: Arguments) throws {
        let draftRequest = args.action == .edit || args.action == .preview
        let validDraftIdentity = draftRequest ? args.draftID != nil && args.draftRevision != nil
            : args.draftID == nil && args.draftRevision == nil
        guard validDraftIdentity, (args.waypoints ?? []).allSatisfy({ MapToolAccess.valid($0.place) }),
              args.destination.map(MapToolAccess.valid) != false, args.origin.map(MapToolAccess.valid) != false,
              args.useCurrentLocation != true || args.origin == nil,
              args.baseTripRevision == nil || (args.origin == nil && args.useCurrentLocation != true),
              draftRequest || args.destination != nil || args.baseTripRevision != nil,
              !draftRequest || (args.origin == nil && args.destination == nil && args.waypoints == nil
                              && args.mode == nil && args.baseTripRevision == nil),
              args.action == .edit ? (1...20).contains(args.edits?.count ?? 0) : args.edits == nil else {
            throw FloeError.validationFailed("Give an itinerary or a valid draft and its current revision.")
        }
        for edit in args.edits ?? [] {
            guard edit.place.map(MapToolAccess.valid) != false else { throw ToolboxRouteArchive.Issue.invalid }
            switch edit.operation {
            case .insert: guard edit.place != nil, edit.stopID == nil else { throw ToolboxRouteArchive.Issue.invalid }
            case .move: guard edit.stopID != nil, edit.place == nil, edit.behavior == nil else { throw ToolboxRouteArchive.Issue.invalid }
            case .remove: guard edit.stopID != nil, edit.place == nil, edit.beforeStopID == nil, edit.behavior == nil else { throw ToolboxRouteArchive.Issue.invalid }
            case .setBehavior: guard edit.stopID != nil, edit.behavior != nil, edit.place == nil, edit.beforeStopID == nil else { throw ToolboxRouteArchive.Issue.invalid }
            case .destination: guard edit.place != nil, edit.stopID == nil, edit.beforeStopID == nil, edit.behavior == nil else { throw ToolboxRouteArchive.Issue.invalid }
            }
        }
    }

    @MainActor func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try MapToolAccess.foreground(context)
        let session = ToolboxNavigationSession.shared
        let archive = ToolboxRouteLibrary.archive
        if let id = args.draftID, let revision = args.draftRevision {
            let current = try await archive.ownedProposal(id, runID: context.runID, conversationID: context.conversationID)
            guard current.revision == revision, !current.published else {
                throw FloeError.validationFailed("The route draft has changed. Use its latest revision.")
            }
            if args.action == .edit {
                let changes = try Self.apply(args.edits ?? [], to: current.draft)
                try MapToolAccess.foreground(context)
                let updated = try await archive.updateProposal(current, draft: changes.draft, publish: false)
                return try Self.editing(updated, affected: changes.affected)
            }
            return try await preview(current.draft, staged: current, routeID: current.routeID,
                                     useCurrentLocation: args.useCurrentLocation == true, context: context)
        }

        let base: ToolboxTripProgress?
        if let revision = args.baseTripRevision {
            guard session.active, session.trip?.revision == revision else {
                return try ToolboxMapResult(status: .staleTrip).output()
            }
            base = session.trip
        } else {
            base = nil
        }
        let mode = args.mode ?? (base == nil ? .driving : session.mode)
        guard base == nil || mode == session.mode else {
            throw FloeError.validationFailed("Keep the current travel mode when changing an active trip.")
        }
        var existing = base.map { Array($0.stops.dropFirst($0.completedCount)) } ?? []
        var stops: [ToolboxTripStop]
        if args.waypoints == nil, let base {
            stops = Array(base.stops.dropFirst(base.completedCount))
            if let destination = args.destination, !stops.isEmpty {
                stops[stops.count - 1] = Self.stop(destination, behavior: .visit, existing: &existing)
            }
        } else {
            stops = (args.waypoints ?? []).map {
                Self.stop($0.place, behavior: $0.behavior, existing: &existing)
            }
            if let query = args.destination ?? base?.stops.last?.id.uuidString {
                stops.append(Self.stop(query, behavior: .visit, existing: &existing))
            }
        }
        let plan = ToolboxTripDraft(origin: args.origin.map(Self.place), stops: stops, mode: mode, baseRevision: args.baseTripRevision)
        guard plan.isValid else { return try ToolboxMapResult(status: .invalidStops).output() }
        let routeID: UUID? = base == nil ? nil : session.routeID
        if args.action == .begin {
            let value = try await archive.createProposal(.init(routeID: routeID, runID: context.runID,
                                                               conversationID: context.conversationID, draft: plan))
            return try Self.editing(value, affected: Array(value.draft.stops.prefix(5)))
        }
        return try await preview(plan, staged: nil, routeID: routeID, useCurrentLocation: args.useCurrentLocation == true, context: context)
    }

    @MainActor private func preview(_ plan: ToolboxTripDraft, staged: ToolboxRouteProposal?, routeID: UUID?,
                                   useCurrentLocation: Bool, context: ToolContext) async throws -> ToolExecutionOutput {
        let session = ToolboxNavigationSession.shared
        var plan = plan
        var index = 0
        var source: CLLocation?
        let maps = ToolboxMapService()
        if let revision = plan.baseRevision {
            guard session.active, let trip = session.trip, trip.revision == revision, session.routeID == routeID else {
                return try ToolboxMapResult(status: .staleTrip).output()
            }
            guard trip.canReplaceRemaining(with: plan.stops, revision: revision) else {
                return try ToolboxMapResult(status: .invalidStops).output()
            }
            index = trip.completedCount
            source = AppleCapabilityPreferences.isEnabled(.location) ? session.currentTripLocation : nil
        }
        var status: ToolboxMapResult.Status = plan.mode == .transit ? .transit : .locationUnavailable
        var estimates: [ToolboxMapResult.Leg]?
        var failedLeg: Int?
        if plan.mode != .transit {
            do {
                if let origin = plan.origin, origin.applePlaceID == nil, origin.coordinate == nil {
                    let resolved = try await MapToolAccess.resolve(origin.lookupQuery ?? origin.name, field: "origin")
                    plan = .init(origin: resolved, stops: plan.stops, mode: plan.mode, baseRevision: plan.baseRevision)
                }
                if let origin = plan.origin { source = try await maps.resolve(origin, index: index).location }
                else if useCurrentLocation, source == nil { source = try? await MapToolAccess.currentLocation(context) }
                if let first = plan.stops.first, first.place.applePlaceID == nil, first.place.coordinate == nil {
                    let resolved = try await MapToolAccess.resolve(first.place.lookupQuery ?? first.place.name,
                                                                   field: plan.stops.count == 1 ? "destination" : "waypoint_1")
                    var stops = plan.stops
                    stops[0] = .init(id: first.id, place: resolved, behavior: first.behavior)
                    plan = .init(origin: plan.origin, stops: stops, mode: plan.mode, baseRevision: plan.baseRevision)
                }
                if let source, let first = plan.stops.first {
                    let routes = try await maps.leg(from: source, to: first.place, mode: plan.mode, index: index)
                    estimates = routes.map { .init(distanceMeters: $0.distance, durationSeconds: $0.duration) }
                    status = .route
                }
            } catch let error as MapToolAccess.PlaceIssue {
                return try error.result.output()
            } catch let error as ToolboxMapService.Issue {
                status = .legUnavailable
                failedLeg = error.index + 1
            }
        }
        try MapToolAccess.foreground(context)
        if let revision = plan.baseRevision, revision != session.trip?.revision {
            return try ToolboxMapResult(status: .staleTrip).output()
        }
        guard plan.isValid, let last = plan.stops.last else { return try ToolboxMapResult(status: .invalidStops).output() }
        let archive = ToolboxRouteLibrary.archive
        let stored: ToolboxRouteProposal
        if let staged { stored = try await archive.updateProposal(staged, draft: plan, publish: true) }
        else { stored = try await archive.createProposal(.init(routeID: routeID, runID: context.runID,
            conversationID: context.conversationID, draft: plan, published: true)) }
        return try ToolboxMapResult(mapVersion: 2, status: status, legs: estimates, failedLeg: failedLeg,
            modelID: context.mapModelID, route: .init(proposalID: stored.id, routeID: stored.routeID, mode: plan.mode,
                stopCount: plan.stops.count, preview: Array(plan.stops.prefix(2)), destination: last.place.name,
                replacement: plan.baseRevision != nil)).output()
    }

    private static func place(_ query: String) -> ToolboxMapPlace {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(id: value.lowercased(), name: String(value.prefix(110)), lookupQuery: value)
    }

    private static func stop(_ query: String, behavior: ToolboxTripStop.Behavior?,
                             existing: inout [ToolboxTripStop]) -> ToolboxTripStop {
        if var previous = MapToolAccess.takeExistingStop(query, from: &existing) {
            if let behavior { previous.behavior = behavior }
            return previous
        }
        return .init(place: place(query), behavior: behavior ?? .passThrough)
    }

    private static func editing(_ proposal: ToolboxRouteProposal, affected: [ToolboxTripStop]) throws -> ToolExecutionOutput {
        guard let last = proposal.draft.stops.last else { throw ToolboxRouteArchive.Issue.invalid }
        return try ToolboxMapResult(mapVersion: 2, status: .editingDraft, editing: .init(id: proposal.id,
            revision: proposal.revision, stopCount: proposal.draft.stops.count,
            destinationID: last.id, affected: affected.map { .init(id: $0.id, name: $0.place.name, behavior: $0.behavior) })).output()
    }

    private static func apply(_ edits: [Arguments.Edit], to draft: ToolboxTripDraft) throws
        -> (draft: ToolboxTripDraft, affected: [ToolboxTripStop]) {
        var stops = draft.stops
        var affected: [ToolboxTripStop] = []
        for edit in edits {
            let location = edit.stopID.flatMap { id in stops.firstIndex { $0.id == id } }
            switch edit.operation {
            case .insert, .move:
                let value: ToolboxTripStop
                if edit.operation == .insert, let query = edit.place {
                    value = .init(place: place(query), behavior: edit.behavior ?? .passThrough)
                } else if let location, location < stops.count - 1 {
                    value = stops.remove(at: location)
                } else { throw ToolboxRouteArchive.Issue.invalid }
                let position: Int
                if let anchor = edit.beforeStopID {
                    guard let found = stops.firstIndex(where: { $0.id == anchor }) else { throw ToolboxRouteArchive.Issue.stale }
                    position = found
                } else { position = stops.count - 1 }
                stops.insert(value, at: position)
                affected.append(value)
            case .remove:
                guard let location, location < stops.count - 1 else { throw ToolboxRouteArchive.Issue.invalid }
                stops.remove(at: location)
            case .setBehavior:
                guard let location, location < stops.count - 1, let behavior = edit.behavior else { throw ToolboxRouteArchive.Issue.invalid }
                stops[location].behavior = behavior
                affected.append(stops[location])
            case .destination:
                guard let query = edit.place else { throw ToolboxRouteArchive.Issue.invalid }
                stops[stops.count - 1] = .init(place: place(query), behavior: .visit)
                affected.append(stops[stops.count - 1])
            }
        }
        return (.init(origin: draft.origin, stops: stops, mode: draft.mode, baseRevision: draft.baseRevision), affected)
    }
}

struct AppleMapsActiveTripTool: AgentTool {
    struct Arguments: Decodable, Sendable {
        let afterStopID: UUID?
        let revision: UUID?
    }
    static let name = "apple.maps.activeTrip"
    static let toolDescription = "Read the live Floe navigation status and an ordered page of remaining stops. To read the next page, pass afterStopID and the current revision. Use the revision to propose edits."
    static let parametersJSON = #"{"type":"object","properties":{"afterStopID":{"type":"string"},"revision":{"type":"string"}},"additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = []
    static let isSideEffecting = false
    func validate(_ args: Arguments) throws {
        if (args.afterStopID == nil) != (args.revision == nil) {
            throw FloeError.validationFailed("Provide both the stop cursor and the trip revision.")
        }
    }

    @MainActor func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try MapToolAccess.foreground(context)
        let session = ToolboxNavigationSession.shared
        if let revision = args.revision, revision != session.trip?.revision {
            return try ToolboxMapResult(status: .staleTrip).output()
        }
        let trip = session.snapshot(after: args.afterStopID)
        if args.afterStopID != nil, trip == nil { return try ToolboxMapResult(status: .staleTrip).output() }
        return try ToolboxMapResult(status: trip == nil ? .noTrip : .trip, trip: trip).output()
    }
}

struct AppleMapsGuideTool: AgentTool {
    struct Arguments: Decodable, Sendable { let place: String?; let alongRoute: Bool? }
    let guide: ToolboxGuideModel?
    static let name = "apple.maps.guide"
    static let toolDescription = "Get a sourced short AI explanation of a named landmark, or list landmarks ahead on the active route with alongRoute=true. For 'tell me about this place' during navigation, omit both fields to use the current or next landmark."
    static let parametersJSON = #"{"type":"object","properties":{"place":{"type":"string"},"alongRoute":{"type":"boolean"}},"additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = [.networkAccess]
    static let isSideEffecting = false

    func validate(_ args: Arguments) throws {
        guard args.place.map(MapToolAccess.valid) != false, args.place == nil || args.alongRoute != true else {
            throw FloeError.validationFailed("Choose one named place or the landmarks ahead.")
        }
    }

    @MainActor func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try MapToolAccess.foreground(context)
        let session = ToolboxNavigationSession.shared
        if args.alongRoute == true {
            let places = try await session.guideCandidates().map(\.place)
            try MapToolAccess.foreground(context)
            return try ToolboxMapResult(status: places.isEmpty ? .placeNotFound : .landmarks, places: Array(places.prefix(5))).output()
        }
        let place: ToolboxMapPlace
        do {
            if let query = args.place { place = try await MapToolAccess.resolve(query, field: "landmark") }
            else if let selected = session.currentGuidePlace { place = selected }
            else { return try ToolboxMapResult(status: .placeNotFound).output() }
        } catch let error as MapToolAccess.PlaceIssue {
            return try error.result.output()
        }
        try MapToolAccess.foreground(context)
        let story = try await guide?.explain(place, modelID: context.mapModelID, locale: .current)
        try MapToolAccess.foreground(context)
        return try ToolboxMapResult(status: story == nil ? .guideUnavailable : .guide,
                                    places: [place], story: story).output()
    }
}
#endif
