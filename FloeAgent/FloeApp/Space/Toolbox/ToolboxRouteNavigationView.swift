// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import MapKit
import SwiftUI
import FloeToolboxUtilities

@MainActor
struct ToolboxRouteNavigationView: View {
    let places: [ToolboxSavedLocation]

    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var location = LocationServicesCenter.shared
    @State private var owner = UUID()
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var destination: MKMapItem?
    @State private var transport: Transport = .walking
    @State private var camera = MapCameraPosition.automatic
    @State private var following = true
    @State private var route: NavigationRoute?
    @State private var tracker: ToolboxRouteProgress?
    @State private var guidance: ToolboxRouteProgress.Update = .waiting
    @State private var observing = false
    @State private var shouldPlan = false
    @State private var navigating = false
    @State private var arrived = false
    @State private var resumeAfter = Date.distantPast
    @State private var searchID = UUID()
    @State private var routeID = UUID()
    @State private var search: MKLocalSearch?
    @State private var directions: MKDirections?
    @State private var searchError = false
    @State private var routeError = false

    private enum Transport: String, CaseIterable {
        case walking, driving
        var mapKitType: MKDirectionsTransportType { self == .walking ? .walking : .automobile }
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 800
            if wide {
                HStack(spacing: 0) { map; Divider(); controls.frame(width: 330) }
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        map.frame(height: max(220, proxy.size.height * 0.46))
                        controlPanel.padding(.horizontal).padding(.bottom)
                    }
                }
            }
        }
        .navigationTitle(t("路线导航", "Directions"))
        .onAppear { location.refreshAuthorizationStatus() }
        .onDisappear { suspend() }
        .onChange(of: location.foregroundLocation) { _, _ in consumeFix() }
        .onChange(of: camera.positionedByUser) { _, moved in if moved { following = false } }
        .onChange(of: transport) { _, _ in if destination != nil { plan() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                location.refreshAuthorizationStatus()
                if observing { startObservation() }
            } else { suspend() }
        }
    }

    private var map: some View {
        Map(position: $camera) {
            if let route { MapPolyline(route.polyline).stroke(.blue, lineWidth: 6) }
            if let destination {
                Marker(destination.name ?? t("目的地", "Destination"), coordinate: destination.placemark.coordinate)
            }
            if let fix = location.foregroundLocation {
                Marker(t("当前位置", "Current location"), coordinate: coordinate(fix)).tint(.blue)
            }
        }
        .accessibilityIdentifier("toolbox.navigation.map")
        .overlay(alignment: .bottomTrailing) {
            if let fix = location.foregroundLocation {
                Button {
                    following = true
                    focus(fix)
                } label: {
                    Image(systemName: "location.fill").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderedProminent)
                .padding()
                .accessibilityLabel(t("回到我的位置", "Recenter on my location"))
            }
        }
    }

    private var controls: some View {
        ScrollView { controlPanel.padding() }
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if navigating || arrived {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    guidancePanel(now: context.date)
                }
                Button(arrived ? t("完成", "Done") : t("结束导航", "End navigation"), role: .cancel) {
                    endNavigation()
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("toolbox.navigation.stop")
            } else {
                destinationPicker
                if destination != nil { routePreview }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var destinationPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(t("搜索目的地", "Search for a destination"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .onSubmit(runSearch)
                    .accessibilityIdentifier("toolbox.navigation.search")
                Button(t("搜索", "Search"), action: runSearch)
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if search != nil { ProgressView(t("正在搜索…", "Searching…")) }
            if searchError {
                Text(t("没有找到地点。请检查网络或换个名称重试。", "No places found. Check your connection or try another name."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(results.enumerated()), id: \.offset) { _, item in
                Button { select(item) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name ?? t("地点", "Place"))
                        if let address = item.placemark.title { Text(address).font(.caption).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
            if results.isEmpty, !places.isEmpty {
                Menu(t("已保存的地点", "Saved places")) {
                    ForEach(places) { place in
                        Button(place.name) {
                            let coordinate = CLLocationCoordinate2D(latitude: place.fix.latitude, longitude: place.fix.longitude)
                            let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
                            item.name = place.name
                            select(item)
                        }
                    }
                }
            }
        }
    }

    private var routePreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(destination?.name ?? t("目的地", "Destination")).font(.headline)
            Picker(t("出行方式", "Travel mode"), selection: $transport) {
                Text(t("步行", "Walking")).tag(Transport.walking)
                Text(t("驾车", "Driving")).tag(Transport.driving)
            }.pickerStyle(.segmented)
            if let route {
                Text(summary(distance: route.distance, duration: route.duration))
                Button(t("开始导航", "Start guidance")) {
                    guard location.foregroundPrecise, validFix(now: .now, accuracy: 50) != nil else { return }
                    navigating = true
                    guidance = .waiting
                    following = true
                    consumeFix()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!location.foregroundPrecise || validFix(now: .now, accuracy: 50) == nil)
                .accessibilityIdentifier("toolbox.navigation.start")
                if !location.foregroundPrecise {
                    Text(t("开启精确定位后可开始逐步导航。", "Enable Precise Location to start guidance."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else if directions != nil || shouldPlan && !locationDenied {
                ProgressView(directions == nil ? t("正在获取位置…", "Finding your location…")
                             : t("正在规划路线…", "Calculating a route…"))
            } else {
                Button(t("规划路线", "Calculate route"), action: plan).buttonStyle(.borderedProminent)
            }
            if locationDenied { Text(t("无法获取位置。请在系统设置中允许定位。", "Location is unavailable. Allow location access in Settings.")) }
            if routeError { Text(t("路线暂不可用，请检查网络并重试。", "No route is available. Check your connection and try again.")) }
        }
    }

    private func guidancePanel(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if arrived {
                Label(t("已到达目的地", "Arrived at your destination"), systemImage: "checkmark.circle.fill").font(.headline)
            } else if !location.foregroundPrecise || validFix(now: now, accuracy: 50) == nil {
                Label(t("等待精确定位", "Waiting for an accurate location"), systemImage: "location.slash")
            } else if directions != nil {
                ProgressView(t("正在重新规划…", "Recalculating…"))
            } else if routeError {
                Text(t("重算路线失败。", "Couldn't recalculate the route."))
                Button(t("重试", "Retry")) { if let fix = validFix(now: now, accuracy: 50) { requestRoute(from: fix) } }
            } else if guidance == .offRoute || guidance == .reroute {
                Label(t("已偏离路线", "Off the route"), systemImage: "arrow.triangle.turn.up.right.diamond")
            } else if let route, let tracker {
                let progress = route.distance * tracker.travelled / tracker.totalDistance
                let step = route.steps.first { $0.position >= progress - 12 }
                Text(step?.instruction ?? t("继续前往目的地", "Continue to your destination"))
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier("toolbox.navigation.instruction")
                if let step, step.position > progress { Text(distanceText(step.position - progress)) }
                let fraction = tracker.remainingDistance / tracker.totalDistance
                Text(summary(distance: route.distance * fraction, duration: route.duration * fraction))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var locationDenied: Bool {
        switch location.foregroundState {
        case .denied, .servicesDisabled, .unavailable: true
        default: false
        }
    }

    private func validFix(now: Date, accuracy: Double) -> SendableLocation? {
        guard scenePhase == .active, let fix = location.foregroundLocation,
              fix.timestamp >= resumeAfter, (-2...15).contains(now.timeIntervalSince(fix.timestamp)),
              fix.accuracy > 0, fix.accuracy <= accuracy,
              CLLocationCoordinate2DIsValid(coordinate(fix)) else { return nil }
        return fix
    }

    private func select(_ item: MKMapItem) {
        destination = item
        query = item.name ?? query
        results = []
        cancelSearch()
        plan()
    }

    private func runSearch() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, scenePhase == .active else { return }
        cancelSearch()
        searchError = false
        results = []
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = term
        if let fix = location.foregroundLocation {
            request.region = MKCoordinateRegion(center: coordinate(fix), latitudinalMeters: 30_000, longitudinalMeters: 30_000)
        }
        let service = MKLocalSearch(request: request)
        search = service
        let id = searchID
        Task { @MainActor in
            let response = try? await service.start()
            guard searchID == id, scenePhase == .active else { return }
            search = nil
            results = Array((response?.mapItems ?? []).prefix(8))
            searchError = results.isEmpty
        }
    }

    private func plan() {
        guard destination != nil else { return }
        cancelRoute()
        route = nil
        tracker = nil
        routeError = false
        shouldPlan = true
        if !observing { observing = true; startObservation() }
        consumeFix()
    }

    private func requestRoute(from fix: SendableLocation) {
        guard let destination, scenePhase == .active, directions == nil else { return }
        shouldPlan = false
        routeError = false
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: coordinate(fix)))
        request.destination = destination
        request.transportType = transport.mapKitType
        let service = MKDirections(request: request)
        directions = service
        let id = routeID
        Task { @MainActor in
            let response = try? await service.calculate()
            guard routeID == id, scenePhase == .active else { return }
            directions = nil
            guard let result = response?.routes.first, let complete = NavigationRoute(result),
                  let progress = ToolboxRouteProgress(points: complete.points) else {
                routeError = true
                return
            }
            route = complete
            tracker = progress
            guidance = .waiting
            if navigating { consumeFix() }
            else { camera = .rect(result.polyline.boundingMapRect.insetBy(dx: -2000, dy: -2000)) }
        }
    }

    private func consumeFix() {
        if shouldPlan, let fix = validFix(now: .now, accuracy: navigating ? 50 : 5_000) {
            requestRoute(from: fix)
            return
        }
        guard navigating, directions == nil, location.foregroundPrecise,
              let fix = validFix(now: .now, accuracy: 50), let route, var tracker else { return }
        let update = tracker.observe(point: route.point(for: coordinate(fix)), accuracy: fix.accuracy,
                                     speed: fix.speed, timestamp: fix.timestamp)
        self.tracker = tracker
        guard update != .waiting else { return }
        guidance = update
        if following { focus(fix) }
        if update == .arrived {
            arrived = true
            navigating = false
            observing = false
            location.endForegroundObservation(owner: owner)
        } else if update == .reroute { requestRoute(from: fix) }
    }

    private func startObservation() {
        guard scenePhase == .active else { return }
        resumeAfter = .now
        location.beginForegroundObservation(owner: owner)
    }

    private func suspend() {
        cancelSearch()
        if directions != nil { shouldPlan = true }
        cancelRoute()
        tracker?.suspend()
        guidance = .waiting
        resumeAfter = .distantFuture
        location.endForegroundObservation(owner: owner)
    }

    private func endNavigation() {
        navigating = false
        arrived = false
        observing = false
        suspend()
        shouldPlan = false
        route = nil
        tracker = nil
    }

    private func cancelRoute() { routeID = UUID(); directions?.cancel(); directions = nil }
    private func cancelSearch() { searchID = UUID(); search?.cancel(); search = nil }
    private func coordinate(_ fix: SendableLocation) -> CLLocationCoordinate2D {
        .init(latitude: fix.latitude, longitude: fix.longitude)
    }
    private func focus(_ fix: SendableLocation) {
        camera = .region(.init(center: coordinate(fix), latitudinalMeters: 700, longitudinalMeters: 700))
    }
    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
    private func distanceText(_ metres: Double) -> String {
        Measurement(value: metres, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
    }
    private func summary(distance: Double, duration: TimeInterval) -> String {
        let arrival = Date.now.addingTimeInterval(duration).formatted(date: .omitted, time: .shortened)
        return t("\(distanceText(distance)) · 预计 \(arrival) 到达", "\(distanceText(distance)) · ETA \(arrival)")
    }
}

private struct NavigationRoute {
    struct Step {
        let position: Double
        let instruction: String
    }
    let polyline: MKPolyline
    let points: [ToolboxRouteProgress.Point]
    let steps: [Step]
    let distance: Double
    let duration: TimeInterval
    private let origin: CLLocationCoordinate2D

    init?(_ route: MKRoute) {
        guard route.polyline.pointCount >= 2, route.distance.isFinite, route.distance > 0,
              route.expectedTravelTime.isFinite, route.expectedTravelTime >= 0 else { return nil }
        polyline = route.polyline
        distance = route.distance
        duration = route.expectedTravelTime
        let coordinates = route.polyline.points()
        let origin = coordinates[0].coordinate
        self.origin = origin
        points = (0..<route.polyline.pointCount).map { Self.point(for: coordinates[$0].coordinate, from: origin) }
        var position = 0.0
        steps = route.steps.compactMap { step in
            defer { position += step.distance }
            guard !step.instructions.isEmpty else { return nil }
            return Step(position: position, instruction: step.instructions)
        }
    }

    func point(for coordinate: CLLocationCoordinate2D) -> ToolboxRouteProgress.Point {
        Self.point(for: coordinate, from: origin)
    }

    private static func point(for coordinate: CLLocationCoordinate2D, from origin: CLLocationCoordinate2D) -> ToolboxRouteProgress.Point {
        let radians = Double.pi / 180
        let longitude = (coordinate.longitude - origin.longitude) * radians
        let wrapped = atan2(sin(longitude), cos(longitude))
        let latitude = (coordinate.latitude - origin.latitude) * radians
        return .init(x: 6_371_000 * wrapped * cos(origin.latitude * radians), y: 6_371_000 * latitude)
    }
}
#endif
