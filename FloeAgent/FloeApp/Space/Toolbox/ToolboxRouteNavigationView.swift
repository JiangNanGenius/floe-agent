// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import MapKit
import SwiftUI
import UIKit
import FloeToolboxUtilities

@MainActor
struct ToolboxRouteNavigationView: View {
    @ObservedObject var session: ToolboxNavigationSession
    @ObservedObject private var places = ToolboxSavedPlacesCenter.shared
    @StateObject private var search = ToolboxNavigationSearch()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @FocusState private var searching: Bool
    @State private var planner = UUID()
    @State private var query = ""
    @State private var camera = MapCameraPosition.automatic
    @State private var following = true
    @State private var showingSteps = false
    @State private var mapsFailed = false

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 780 && geometry.size.height >= 540 {
                HStack(spacing: 0) {
                    map
                    Divider()
                    ScrollView { panel.padding() }
                        .frame(width: 350)
                        .background(.background)
                }
            } else {
                map.safeAreaInset(edge: .top, spacing: 0) {
                    if session.active { maneuverCard.padding(10) }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if session.active {
                        compactPanel
                    } else {
                        ViewThatFits(in: .vertical) {
                            compactPanel
                            ScrollView { compactPanel }.background(.regularMaterial)
                        }
                        .frame(maxHeight: max(110, geometry.size.height * 0.56))
                    }
                }
            }
        }
        .navigationTitle(t("路线导航", "Directions"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(session.active ? t("收起地图", "Hide map") : t("关闭地图", "Close map"),
                       systemImage: session.active ? "chevron.down" : "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("toolbox.navigation.close")
            }
        }
        .task { await places.load() }
        .onAppear {
            session.showPlanner(planner)
            query = session.destination?.name ?? ""
            syncCamera()
        }
        .onDisappear { session.hidePlanner(planner); search.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.refreshAuthorization() }
        }
        .onChange(of: query) { _, value in
            guard searching else { return }
            search.suggest(value, near: session.fix)
        }
        .onChange(of: session.selectedID) { _, _ in syncCamera() }
        .onChange(of: session.phase) { _, phase in
            if phase == .guiding {
                searching = false
                following = true
            }
            syncCamera()
        }
        .onChange(of: session.fix) { _, sample in
            if session.active, following, let sample { follow(sample) }
        }
        .onChange(of: camera.positionedByUser) { _, moved in if moved { following = false } }
        .sheet(isPresented: $showingSteps) { stepsSheet }
        .alert(t("无法打开 Apple 地图", "Couldn't open Apple Maps"), isPresented: $mapsFailed) {
            Button(t("好", "OK"), role: .cancel) {}
        }
    }

    private var compactPanel: some View {
        Group {
            if session.active { guidanceControls }
            else { panel }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    private var map: some View {
        Map(position: $camera) {
            if !session.active {
                ForEach(session.routes.filter { $0.id != session.selectedID }) { route in
                    MapPolyline(route.line).stroke(.blue.opacity(0.35), lineWidth: 5)
                }
            }
            if let route = session.route { MapPolyline(route.line).stroke(.blue, lineWidth: 7) }
            if let destination = session.destination {
                Marker(session.title, coordinate: destination.location.coordinate)
            }
            if let fix = session.fix {
                Annotation(t("当前位置", "Current location"), coordinate: coordinate(fix), anchor: .center) {
                    Image(systemName: "location.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .blue)
                        .rotationEffect(.degrees((fix.course ?? 0) + 45 - (session.active && following ? heading(fix) : 0)))
                }
            }
        }
        .mapStyle(.standard(elevation: .flat))
        .accessibilityIdentifier("toolbox.navigation.map")
        .overlay(alignment: .bottomTrailing) {
            if let fix = session.fix {
                Button {
                    following = true
                    follow(fix)
                } label: {
                    Image(systemName: following ? "location.fill" : "location")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderedProminent)
                .padding(12)
                .accessibilityLabel(t("回到当前位置", "Recenter"))
                .accessibilityIdentifier("toolbox.navigation.recenter")
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.active {
                maneuverCard
                guidanceControls
            } else if session.phase == .arrived {
                Label(t("已到达目的地", "Arrived at your destination"), systemImage: "checkmark.circle.fill")
                    .font(.title2.bold())
                    .accessibilityIdentifier("toolbox.navigation.arrived")
                Text(session.title).foregroundStyle(.secondary)
                Button(t("完成", "Done")) { session.clearDestination(); query = ""; dismiss() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("toolbox.navigation.done")
            } else {
                if !searching { modePicker }
                searchBar
                if searching || !search.results.isEmpty || !search.completions.isEmpty { searchOptions }
                else if session.destination == nil { savedPlaces }
                else { routePreview }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(t("搜索地址或地点", "Search addresses or places"), text: $query)
                .focused($searching)
                .submitLabel(.search)
                .onSubmit { search.search(query, near: session.fix) }
                .accessibilityIdentifier("toolbox.navigation.search")
            if !query.isEmpty {
                Button(t("清空搜索", "Clear search"), systemImage: "xmark.circle.fill") {
                    query = ""
                    search.cancel()
                    session.clearDestination()
                    searching = true
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var searchOptions: some View {
        if search.loading { ProgressView(t("正在搜索…", "Searching…")) }
        if search.failed {
            Text(t("未找到地点。请检查网络或换个名称。", "No places found. Check your connection or try another name."))
                .font(.callout).foregroundStyle(.secondary)
        }
        if !search.results.isEmpty {
            ForEach(Array(search.results.enumerated()), id: \.offset) { _, item in
                placeRow(item.name ?? t("地点", "Place"), subtitle: item.address?.fullAddress) { select(item) }
            }
        } else if !search.completions.isEmpty {
            ForEach(Array(search.completions.enumerated()), id: \.offset) { _, completion in
                placeRow(completion.title, subtitle: completion.subtitle) {
                    search.resolve(completion, near: session.fix) { select($0) }
                }
            }
        } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            savedPlaces
        }
    }

    @ViewBuilder private var savedPlaces: some View {
        if !places.places.isEmpty {
            Text(t("已保存的地点", "Saved places")).font(.headline)
            ForEach(places.places.prefix(6)) { place in
                placeRow(place.name, subtitle: nil) { select(place.navigationMapItem) }
            }
        }
    }

    private func placeRow(_ title: String, subtitle: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: "mappin.circle").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var routePreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue = session.issue { issueLabel(issue) }
            if session.mode == .transit {
                mapsButton(title: t("在 Apple 地图查看公交路线", "Transit in Apple Maps"))
            } else if session.phase == .locating || session.phase == .planning {
                ProgressView(session.phase == .locating
                             ? t("正在获取位置…", "Finding your location…")
                             : t("正在规划路线…", "Calculating routes…"))
                Button(t("取消", "Cancel")) { session.end() }.frame(minHeight: 44)
            } else if let route = session.route {
                if session.routes.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(Array(session.routes.enumerated()), id: \.element.id) { index, option in
                                Button {
                                    session.selectRoute(option.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(option.name.isEmpty ? routeLabel(index) : option.name).font(.caption)
                                        Text(duration(option.duration)).font(.subheadline.bold())
                                    }
                                    .padding(.horizontal, 10).frame(minHeight: 48)
                                    .background(option.id == route.id ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(option.id == route.id ? .isSelected : [])
                            }
                        }
                    }.scrollIndicators(.hidden)
                }
                Text(summary(route.distance, route.duration)).font(.headline)
                Button(t("开始导航", "Start navigation"), systemImage: "location.fill") { session.start(locale: locale) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("toolbox.navigation.start")
                Text(t("导航期间，锁屏后仍可定位和播报。", "Location and voice guidance continue while the screen is locked."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button(t("规划路线", "Calculate route")) { session.calculate() }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                if session.issue == .noRoute || session.issue == .connection {
                    mapsButton(title: t("在 Apple 地图打开", "Open in Apple Maps"))
                }
            }
        }
    }

    private var modePicker: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { modeButtons }.fixedSize(horizontal: true, vertical: false)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94))], spacing: 4) { modeButtons }
        }
    }

    private var modeButtons: some View {
        ForEach(ToolboxTravelMode.allCases) { mode in
            Button {
                session.setMode(mode)
            } label: {
                Label(mode.title(locale), systemImage: mode.symbol)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .background(session.mode == mode ? Color.accentColor.opacity(0.15) : .clear, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(session.mode == mode ? .isSelected : [])
            .accessibilityIdentifier("toolbox.navigation.mode.\(mode.rawValue)")
        }
    }

    private var maneuverCard: some View {
        let instruction: (symbol: String, title: String) = switch session.guidanceState {
        case .locating: ("location.slash", t("等待精确定位", "Waiting for an accurate location"))
        case .offRoute: ("arrow.triangle.turn.up.right.diamond", t("已偏离路线", "Off the route"))
        case .rerouting: ("arrow.trianglehead.clockwise", t("正在重算路线…", "Recalculating…"))
        case .disconnected: ("wifi.slash", t("暂时无法重算路线", "Can't recalculate the route right now"))
        case .following: (session.step?.symbol ?? "arrow.up", session.step?.text ?? t("继续前往目的地", "Continue to your destination"))
        }
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: instruction.symbol).font(.system(size: 35, weight: .semibold))
                .foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if session.guidanceState == .following, let maneuver = session.maneuver {
                    Text(navigationDistance(maneuver.distance, locale: locale))
                        .font(.title.bold()).monospacedDigit()
                }
                Text(instruction.title)
                    .font(session.mode == .driving ? .title3.bold() : .headline)
                    .accessibilityIdentifier("toolbox.navigation.instruction")
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var guidanceControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let distance = session.remainingDistance, let time = session.remainingDuration {
                Text(summary(distance, time)).font(.headline).monospacedDigit()
                    .accessibilityIdentifier("toolbox.navigation.summary")
            }
            if session.guidanceState == .disconnected {
                Button(t("重试重算", "Retry route")) { session.retryReroute() }.frame(minHeight: 44)
            }
            HStack(spacing: 12) {
                Button(session.muted ? t("打开语音", "Unmute") : t("静音", "Mute"),
                       systemImage: session.muted ? "speaker.slash" : "speaker.wave.2") { session.toggleMute() }
                    .accessibilityIdentifier("toolbox.navigation.mute")
                Button(t("查看全程", "Route overview"), systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                    following = false
                    showWholeRoute()
                    showingSteps = true
                }
                .accessibilityIdentifier("toolbox.navigation.overview")
                Spacer(minLength: 0)
                Button(t("结束导航", "End navigation"), systemImage: "xmark.circle", role: .destructive) {
                    session.clearActiveNavigation()
                    query = ""
                }
                .foregroundStyle(.red)
                .accessibilityIdentifier("toolbox.navigation.stop")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(NavigationControlStyle())
        }
    }

    private var stepsSheet: some View {
        NavigationStack {
            List {
                if let route = session.route {
                    ForEach(Array(route.steps.enumerated()), id: \.offset) { _, step in
                        Label(step.text, systemImage: step.symbol)
                    }
                    if !route.notices.isEmpty {
                        Section(t("路线提示", "Route notices")) {
                            ForEach(Array(route.notices.enumerated()), id: \.offset) { _, notice in Text(notice) }
                        }
                    }
                }
            }
            .navigationTitle(t("路线步骤", "Route steps"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("完成", "Done")) { showingSteps = false }
                }
            }
        }
    }

    private func issueLabel(_ issue: ToolboxNavigationSession.Issue) -> some View {
        let copy = switch issue {
        case .precise: t("请开启精确定位以开始引导。", "Turn on Precise Location to start guidance.")
        case .permission: t("请在系统设置中允许定位。", "Allow location access in Settings.")
        case .noLocation: t("暂时无法获取位置，请重试。", "Couldn't get your location. Try again.")
        case .noRoute: t("没有找到适合此出行方式的路线。", "No route was found for this travel mode.")
        case .connection: t("路线暂不可用，请检查网络并重试。", "Check your connection and try again.")
        case .couldNotStart: t("暂时无法开始导航，请重试。", "Couldn't start navigation. Try again.")
        }
        return VStack(alignment: .leading, spacing: 4) {
            Label(copy, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
            if issue == .precise || issue == .permission {
                Button(t("打开设置", "Open Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.frame(minHeight: 44)
            }
        }
    }

    private func mapsButton(title: String) -> some View {
        Button(title, systemImage: "arrow.up.right.square") { mapsFailed = !session.openInMaps() }
            .buttonStyle(.borderedProminent)
            .frame(minHeight: 44)
            .accessibilityIdentifier("toolbox.navigation.openMaps")
    }

    private func select(_ item: MKMapItem) {
        searching = false
        query = item.name ?? query
        search.cancel()
        session.prepare(item)
    }

    private func coordinate(_ fix: SendableLocation) -> CLLocationCoordinate2D {
        .init(latitude: fix.latitude, longitude: fix.longitude)
    }

    private func heading(_ fix: SendableLocation) -> Double { (fix.speed ?? 0) >= 2 ? fix.course ?? 0 : 0 }

    private func follow(_ fix: SendableLocation) {
        let driving = session.mode == .driving
        let distance = driving ? max(220, min(680, (fix.speed ?? 0) * 18)) : 240
        camera = .camera(.init(centerCoordinate: coordinate(fix), distance: distance,
                               heading: heading(fix), pitch: driving && session.active ? 32 : 0))
    }

    private func showWholeRoute() {
        guard let line = session.route?.line else { return }
        let rect = line.boundingMapRect
        camera = .rect(rect.insetBy(dx: -max(rect.width * 0.16, 350), dy: -max(rect.height * 0.16, 350)))
    }

    private func syncCamera() {
        if session.active, following, let sample = session.fix { follow(sample) }
        else if !session.active { showWholeRoute() }
    }

    private func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds)).formatted(.units(allowed: [.hours, .minutes],
                                                           width: .abbreviated, maximumUnitCount: 2).locale(locale))
    }

    private func summary(_ distance: Double, _ time: TimeInterval) -> String {
        let arrival = Date.now.addingTimeInterval(time).formatted(.dateTime.hour().minute().locale(locale))
        return "\(navigationDistance(distance, locale: locale)) · \(duration(time)) · \(arrival)"
    }

    private func routeLabel(_ index: Int) -> String {
        index == 0 ? t("推荐路线", "Recommended") : t("备选路线 \(index)", "Option \(index + 1)")
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}

private struct NavigationControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(minWidth: 48, minHeight: 48)
            .background(.quaternary, in: Circle())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

@MainActor
final class ToolboxNavigationSearch: NSObject, ObservableObject, @preconcurrency MKLocalSearchCompleterDelegate {
    @Published private(set) var completions: [MKLocalSearchCompletion] = []
    @Published private(set) var results: [MKMapItem] = []
    @Published private(set) var loading = false
    @Published private(set) var failed = false

    private var completer: MKLocalSearchCompleter?
    private var provider: MKLocalSearch?
    private var request: Task<Void, Never>?
    private var generation = UUID()

    func suggest(_ query: String, near fix: SendableLocation?) {
        cancel()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let completer = MKLocalSearchCompleter()
        self.completer = completer
        completer.delegate = self
        if let region = Self.region(fix) { completer.region = region }
        completer.queryFragment = query
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard self.completer === completer else { return }
        completions = Array(completer.results.prefix(6))
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        guard self.completer === completer else { return }
        failed = true
    }

    func search(_ query: String, near fix: SendableLocation?) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let options = MKLocalSearch.Request()
        options.naturalLanguageQuery = query
        begin(options, near: fix)
    }

    func resolve(_ completion: MKLocalSearchCompletion, near fix: SendableLocation?,
                 select: @escaping @MainActor (MKMapItem) -> Void) {
        begin(MKLocalSearch.Request(completion: completion), near: fix, select: select)
    }

    private func begin(_ options: MKLocalSearch.Request, near fix: SendableLocation?,
                       select: (@MainActor (MKMapItem) -> Void)? = nil) {
        cancel()
        if let region = Self.region(fix) { options.region = region }
        let provider = MKLocalSearch(request: options)
        self.provider = provider
        let generation = generation
        loading = true
        request = Task { [weak self] in
            let response = try? await provider.start()
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.provider = nil
            self.request = nil
            self.loading = false
            self.results = Array((response?.mapItems ?? []).prefix(8))
            self.failed = self.results.isEmpty
            if let first = self.results.first, let select { select(first) }
        }
    }

    func cancel() {
        generation = UUID()
        completer?.delegate = nil
        completer?.cancel()
        completer = nil
        provider?.cancel()
        request?.cancel()
        provider = nil
        request = nil
        completions = []
        results = []
        loading = false
        failed = false
    }

    private static func region(_ fix: SendableLocation?) -> MKCoordinateRegion? {
        guard let fix, ToolboxNavigationSession.usable(fix, accuracy: 5_000) else { return nil }
        return .init(center: .init(latitude: fix.latitude, longitude: fix.longitude),
                     latitudinalMeters: 30_000, longitudinalMeters: 30_000)
    }
}

extension ToolboxSavedLocation {
    var navigationMapItem: MKMapItem {
        let item = MKMapItem(location: CLLocation(latitude: fix.latitude, longitude: fix.longitude), address: nil)
        item.name = name
        return item
    }
}

private struct OpenToolboxNavigationKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var openToolboxNavigation: @MainActor () -> Void {
        get { self[OpenToolboxNavigationKey.self] }
        set { self[OpenToolboxNavigationKey.self] = newValue }
    }
}

struct ToolboxNavigationPresenter: ViewModifier {
    @ObservedObject private var session = ToolboxNavigationSession.shared
    @Environment(\.locale) private var locale
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .environment(\.openToolboxNavigation, { showing = true })
            .safeAreaInset(edge: .top, spacing: 0) {
                if session.active && !showing {
                    Button { showing = true } label: {
                        Label(session.title, systemImage: "location.fill")
                        Spacer()
                        Text(navigationText("返回导航", "Return to navigation", locale))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(.regularMaterial)
                    .accessibilityIdentifier("toolbox.navigation.resume")
                }
            }
            .fullScreenCover(isPresented: $showing) {
                NavigationStack { ToolboxRouteNavigationView(session: session) }
            }
    }
}
#endif
