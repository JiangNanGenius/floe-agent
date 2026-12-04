// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import Foundation
@preconcurrency import MapKit
import FloeCore
import FloeToolboxUtilities

extension ToolboxMapPlace {
    init?(item: MKMapItem, query: String? = nil, userPin: Bool = false) {
        let coordinate = item.location.coordinate
        let address = item.addressRepresentations?.fullAddress(includingRegion: true, singleLine: true)
        guard let name = item.name ?? address, !name.isEmpty, CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        let title = String(name.prefix(112))
        let key = "\(title.lowercased())|\(Int((coordinate.latitude * 100_000).rounded()))|\(Int((coordinate.longitude * 100_000).rounded()))"
        let identifier = item.identifier?.rawValue
        let reference = identifier == nil ? (address ?? query ?? name) : (query ?? address ?? name)
        self.init(id: identifier ?? key, name: title, address: address.map { String($0.prefix(170)) },
                  latitude: coordinate.latitude, longitude: coordinate.longitude,
                  applePlaceID: identifier, lookupQuery: String(reference.unicodeScalars.prefix(125)), userPin: userPin ? true : nil)
        guard isValid else { return nil }
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return .init(latitude: latitude, longitude: longitude)
    }

    @MainActor var item: MKMapItem? {
        guard let coordinate else { return nil }
        let item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
        item.name = name
        return item
    }
}

@MainActor
struct ToolboxMapService {
    enum Issue: Error {
        case noRoute(leg: Int)
        case unavailable(leg: Int)
        case placeUnavailable(leg: Int)
        case throttled(leg: Int)

        var index: Int {
            switch self {
            case .noRoute(let leg), .unavailable(let leg), .placeUnavailable(let leg), .throttled(let leg): leg
            }
        }
    }

    private static var throttledUntil = Date.distantPast

    func search(_ query: String, center: CLLocationCoordinate2D? = nil, limit: Int = 5) async throws -> [ToolboxMapPlace] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let center {
            request.region = .init(center: center, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        }
        return Array(try await places(using: MKLocalSearch(request: request), query: query).prefix(limit))
    }

    func landmarks(near coordinate: CLLocationCoordinate2D, radius: Double) async throws -> [ToolboxMapPlace] {
        let request = MKLocalPointsOfInterestRequest(center: coordinate, radius: radius)
        request.pointOfInterestFilter = .init(including: [.museum, .nationalPark, .park, .theater, .castle, .landmark])
        return Array(try await places(using: MKLocalSearch(request: request)).prefix(12))
    }

    private func places(using search: MKLocalSearch, query: String? = nil) async throws -> [ToolboxMapPlace] {
        try Task.checkCancellation()
        let response = try await withTaskCancellationHandler {
            try await search.start()
        } onCancel: {
            Task { @MainActor in search.cancel() }
        }
        try Task.checkCancellation()
        var places: [ToolboxMapPlace] = []
        for place in response.mapItems.compactMap({ ToolboxMapPlace(item: $0, query: query) })
            where !places.contains(where: { $0.isSameStop(as: place) }) {
            places.append(place)
        }
        return places
    }

    func resolve(_ place: ToolboxMapPlace, index: Int) async throws -> MKMapItem {
        try Task.checkCancellation()
        if let item = place.item { return item }
        if let raw = place.applePlaceID, let id = MKMapItem.Identifier(rawValue: raw) {
            let request = MKMapItemRequest(mapItemIdentifier: id)
            if let item = try? await request.mapItem {
                try Task.checkCancellation()
                return item
            }
        }
        try Task.checkCancellation()
        let matches: [ToolboxMapPlace]
        do { matches = try await search(place.lookupQuery ?? place.name) }
        catch { throw try classify(error, leg: index) }
        let exact = matches.filter { $0.name.localizedCaseInsensitiveCompare(place.name) == .orderedSame }
        if exact.count == 1, let item = exact.first?.item { return item }
        if matches.count == 1, let match = matches.first, let query = place.lookupQuery,
           (match.address?.localizedCaseInsensitiveCompare(query) == .orderedSame
               || (place.applePlaceID == nil && place.name == String(query.prefix(110)))),
           let item = match.item { return item }
        throw Issue.placeUnavailable(leg: index)
    }

    func leg(from start: CLLocation, to destination: ToolboxMapPlace, mode: ToolboxTravelMode,
             alternatives: Bool = false, index: Int = 0) async throws -> [ToolboxNavigationRoute] {
        let request = try await directions(from: start, to: destination, mode: mode, index: index)
        request.requestsAlternateRoutes = alternatives
        let service = MKDirections(request: request)
        let response: MKDirections.Response
        do {
            response = try await withTaskCancellationHandler {
                try await service.calculate()
            } onCancel: {
                Task { @MainActor in service.cancel() }
            }
        } catch {
            throw try classify(error, leg: index)
        }
        try Task.checkCancellation()
        let routes = response.routes.compactMap { ToolboxNavigationRoute($0, start: start) }.sorted {
            $0.duration == $1.duration ? $0.distance < $1.distance : $0.duration < $1.duration
        }
        guard !routes.isEmpty else { throw Issue.noRoute(leg: index) }
        return Array(routes.prefix(alternatives ? 3 : 1))
    }

    func estimate(from start: CLLocation, to destination: ToolboxMapPlace, mode: ToolboxTravelMode,
                  index: Int) async throws -> ToolboxMapResult.Leg {
        let request = try await directions(from: start, to: destination, mode: mode, index: index)
        let service = MKDirections(request: request)
        do {
            let eta = try await withTaskCancellationHandler {
                try await service.calculateETA()
            } onCancel: {
                Task { @MainActor in service.cancel() }
            }
            try Task.checkCancellation()
            return .init(distanceMeters: eta.distance, durationSeconds: eta.expectedTravelTime)
        } catch {
            throw try classify(error, leg: index)
        }
    }

    private func directions(from start: CLLocation, to destination: ToolboxMapPlace,
                            mode: ToolboxTravelMode, index: Int) async throws -> MKDirections.Request {
        guard let transport = mode.directions else { throw Issue.noRoute(leg: index) }
        guard Date.now >= Self.throttledUntil else { throw Issue.throttled(leg: index) }
        let target = try await resolve(destination, index: index)
        try Task.checkCancellation()
        let request = MKDirections.Request()
        request.source = MKMapItem(location: start, address: nil)
        request.destination = target
        request.transportType = transport
        return request
    }

    private func classify(_ error: any Error, leg: Int) throws -> Issue {
        try Task.checkCancellation()
        switch (error as? MKError)?.code {
        case .directionsNotFound: return .noRoute(leg: leg)
        case .loadingThrottled:
            Self.throttledUntil = .now.addingTimeInterval(20)
            return .throttled(leg: leg)
        default: return .unavailable(leg: leg)
        }
    }
}
#endif
