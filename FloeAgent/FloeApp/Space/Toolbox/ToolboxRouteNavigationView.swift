// SPDX-License-Identifier: MPL-2.0
import Foundation

enum ToolboxNavigationViewMode: Equatable {
    case following, overview, browsing
    case inspecting(route: UUID, step: Int)

    func inspectedStep(route: UUID?, count: Int) -> Int? {
        guard case let .inspecting(id, index) = self, id == route,
              index >= 0, index < count else { return nil }
        return index
    }

    /// Only offer steps with a real map location. Keep the original list numbering.
    func adjacentStep(route: UUID, count: Int, forward: Bool, hasPoint: (Int) -> Bool) -> Int? {
        guard let index = inspectedStep(route: route, count: count) else { return nil }
        let direction = forward ? 1 : -1
        return stride(from: index + direction, to: forward ? count : -1, by: direction).first(where: hasPoint)
    }

    var receivesFixes: Bool { self == .following }

    func acceptsUpdate(positionedByUser: Bool) -> Bool {
        receivesFixes && !positionedByUser
    }

    static func sidebar(width: CGFloat, height: CGFloat) -> CGFloat? {
        guard width >= 780 || (width >= 560 && width > height) || (width >= 500 && height < 380) else { return nil }
        return min(370, max(280, width * 0.44))
    }

    static func plannerWidth(width: CGFloat, compactHeight: Bool, tablet: Bool) -> CGFloat? {
        if tablet { return width >= 780 ? 350 : nil }
        // Keep the search field mounted when the keyboard changes the map height.
        guard compactHeight, width >= 500 else { return nil }
        return min(368, max(280, width * 0.48))
    }

    static func compactMapActions(width: CGFloat, height: CGFloat) -> Bool {
        width < 440 || height < 220
    }

    static func canEnd(requested: UUID?, active: UUID?) -> Bool {
        requested != nil && requested == active
    }
}

#if canImport(UIKit) && canImport(MapKit)
import MapKit
import FloeCore
import SwiftUI
import UIKit
import FloeToolboxUtilities

@MainActor
struct ToolboxRouteNavigationView: View {
    @ObservedObject var session: ToolboxNavigationSession
    @ObservedObject private var places = ToolboxSavedPlacesCenter.shared
    @StateObject private var search = ToolboxNavigationSearch()
    @Environment(\.toolboxNavigationPresentation) private var presentation
    @Environment(\.continuousVoiceActive) private var voiceActive
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @FocusState private var searching: Bool
    @State private var planner = UUID()
    @State private var recordedLayout = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var query = ""
    @State private var camera = MapCameraPosition.automatic
    @State private var viewMode = ToolboxNavigationViewMode.following
    @State private var simpleDriving = false
    @State private var northUp = false
    @State private var mapBearing = NavigationMapBearing()
    @State private var endingJourney: UUID?
    @State private var showingSteps = false
    @State private var mapsFailed = false
    @State private var editingStops: EditRequest?
    @State private var editedDraft: ToolboxTripDraft?
    @State private var stopDraft: ToolboxTripDraft?
    @State private var editingQuery = false
    @State private var invalidStop = false
    @State private var showingLibrary = false
    @State private var namingRoute = false
    @State private var routeName = ""
    @State private var routeSaveFailed = false
    @State private var savingRoute = false
    @State private var discardRecovery = false

    private struct EditRequest: Identifiable {
        let id = UUID()
        let value: ToolboxTripDraft
    }

    var body: some View {
        GeometryReader { geometry in
            if turnByTurn {
                cockpit(size: geometry.size)
            } else if let panelWidth = ToolboxNavigationViewMode.plannerWidth(
                width: geometry.size.width, compactHeight: verticalSizeClass == .compact,
                tablet: UIDevice.current.userInterfaceIdiom == .pad) {
                HStack(spacing: 0) {
                    map
                    Divider()
                    VStack(spacing: 0) {
                        if showsPlaceSearch { searchBar.padding(12) }
                        ScrollView { panel().padding(12) }
                            .scrollDismissesKeyboard(.interactively)
                    }
                        .frame(width: panelWidth)
                        .background(.background)
                }
            } else {
                VStack(spacing: 0) {
                    map
                    if session.active {
                        ScrollView { panel().padding(12) }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(maxHeight: geometry.size.height * 0.58)
                    } else {
                        compactPlanner(height: geometry.size.height)
                    }
                }
            }
        }
        .navigationTitle(t("路线导航", "Directions"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(session.active ? t("收起地图", "Hide map") : t("关闭地图", "Close map"),
                       systemImage: session.active || voiceActive ? "chevron.down" : "xmark") { presentation?.close() }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("toolbox.navigation.close")
            }
            if session.active, !voiceActive, let presentation {
                ToolbarItem(placement: .primaryAction) {
                    Button(t("语音聊天", "Voice chat"), systemImage: "waveform") { presentation.openVoice() }
                        .accessibilityIdentifier("toolbox.navigation.voiceChat")
                }
            }
            ToolbarItemGroup(placement: .secondaryAction) {
                Button(t("我的路线", "My routes"), systemImage: "bookmark") {
                    cancelSearch()
                    showingLibrary = true
                }
                    .accessibilityIdentifier("toolbox.navigation.library")
                if session.draft != nil {
                    Button(t("保存路线", "Save route"), systemImage: "bookmark.fill") {
                        routeName = session.routeName ?? session.finalTitle
                        namingRoute = true
                    }.disabled(savingRoute)
                    if session.linkedConversationID != nil {
                        Button(t("返回原会话", "Return to original chat"), systemImage: "bubble.left") {
                            presentation?.returnToConversation()
                        }
                        .accessibilityIdentifier("toolbox.navigation.originalChat")
                    }
                }
                if session.active {
                    Button(t("编辑剩余站点", "Edit remaining stops"), systemImage: "list.bullet") { openEditor() }
                }
            }
        }
        .task { await places.load() }
        .onAppear {
            FloeLogger(category: .app).info("directions appear")
            session.showPlanner(planner)
            query = destinationName
            if !session.active || viewMode != .browsing { syncCamera() }
        }
        .onDisappear {
            FloeLogger(category: .app).info("directions disappear")
            session.hidePlanner(planner)
            cancelSearch()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.refreshAuthorization() }
        }
        .onChange(of: session.routeID) { _, _ in cancelSearch() }
        .onChange(of: session.draft) { _, _ in cancelSearch() }
        .onChange(of: session.selectedID) { _, _ in
            if case .inspecting = viewMode {
                viewMode = turnByTurn ? (camera.positionedByUser ? .browsing : .following) : .overview
            }
            if !turnByTurn || !camera.positionedByUser { syncCamera() }
        }
        .onChange(of: session.legs.map(\.id)) { _, _ in
            if case .inspecting = viewMode { return }
            if (viewMode == .overview || session.phase == .preview) && !camera.positionedByUser { showWholeRoute() }
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .guiding {
                cancelSearch()
                viewMode = .following
            }
            if !session.active {
                simpleDriving = false
                northUp = false
                endingJourney = nil
            }
            syncCamera()
        }
        .onChange(of: session.fix) { _, sample in
            if turnByTurn, viewMode.acceptsUpdate(positionedByUser: camera.positionedByUser),
               let sample, session.liveFix != nil { follow(sample) }
        }
        .onChange(of: camera.positionedByUser) { _, moved in
            if moved {
                // Keep the inspected turn marked while the user zooms or pans around it.
                if case .inspecting = viewMode { return }
                viewMode = .browsing
            }
        }
        .alert(t("结束导航？", "End navigation?"), isPresented: Binding(
            get: { endingJourney != nil }, set: { if !$0 { endingJourney = nil } }
        ), presenting: endingJourney) { requested in
            Button(t("结束导航", "End navigation"), role: .destructive) {
                guard ToolboxNavigationViewMode.canEnd(requested: requested, active: session.activeJourney) else { return }
                session.clearActiveNavigation()
                query = ""
            }.accessibilityIdentifier("toolbox.navigation.confirmEnd")
            Button(t("继续导航", "Keep navigating"), role: .cancel) {}
        } message: { _ in
            Text(t("只想收起地图？点左上角即可保留导航。", "To keep guidance active, hide the map with the top-left button."))
        }
        .sheet(isPresented: $showingSteps) { stepsSheet }
        .sheet(item: $editingStops, onDismiss: applyEditor) { edit in
            ToolboxWaypointEditor(stops: edit.value.stops, mode: edit.value.mode, origin: edit.value.origin) {
                editedDraft = .init(origin: edit.value.origin, stops: $0, mode: edit.value.mode, baseRevision: edit.value.baseRevision)
            }
        }
        .sheet(isPresented: $showingLibrary) {
            ToolboxRouteLibraryView { presentation?.open($0) }
        }
        .alert(t("保存路线", "Save route"), isPresented: $namingRoute) {
            TextField(t("路线名称", "Route name"), text: $routeName)
            Button(t("保存", "Save")) { saveRoute() }
                .disabled(routeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(t("取消", "Cancel"), role: .cancel) {}
        } message: {
            if session.linkedConversationID != nil {
                Text(t("这条路线可随已授权的会话同步到配对设备。", "This route can sync to paired devices with the shared chat."))
            }
        }
        .alert(t("未能保存路线", "Couldn't save the route"), isPresented: $routeSaveFailed) {
            Button(t("关闭", "Close"), role: .cancel) {}
        }
        .confirmationDialog(t("结束上次行程", "End previous trip"), isPresented: $discardRecovery) {
            Button(t("结束行程", "End trip"), role: .destructive) { Task { await session.discardRecovery() } }
        }
        .alert(t("无法打开 Apple 地图", "Couldn't open Apple Maps"), isPresented: $mapsFailed) {
            Button(t("好", "OK"), role: .cancel) {}
        }
    }

    private func compactPlanner(height: CGFloat) -> some View {
        let focused = showsSearchOptions && showsPlaceSearch
        let simple = showsPlaceSearch && !focused && session.destination == nil
            && places.places.isEmpty && search.results.isEmpty && search.completions.isEmpty
            && !session.storageFailed && !typeSize.isAccessibilitySize && height >= 410
        return VStack(spacing: 0) {
            // Keep one field mounted as focus and keyboard geometry change.
            if showsPlaceSearch { searchBar.padding(12) }
            if simple {
                modePicker.padding(.horizontal, 12).padding(.bottom, 12)
            } else {
                ScrollView { panel().padding(12) }
                    .scrollDismissesKeyboard(.interactively)
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(maxHeight: simple ? nil : (focused ? max(118, height * 0.78) : max(110, height * 0.56)))
        .background(.regularMaterial)
    }

    private var turnByTurn: Bool { session.phase == .guiding && session.mode != .transit }

    private var simple: Bool { simpleDriving && session.mode == .driving }

    private var map: some View {
        Map(position: $camera) {
            if !session.active {
                ForEach(session.routes.filter { $0.id != session.selectedID }) { route in
                    MapPolyline(route.line).stroke(.blue.opacity(0.35), lineWidth: 5)
                }
            }
            if let route = session.route {
                MapPolyline(route.line).stroke(turnByTurn && session.liveProgress == nil ? Color.secondary : .blue, lineWidth: 7)
                if let index = viewMode.inspectedStep(route: route.id, count: route.steps.count),
                   let point = route.steps[index].coordinate {
                    Marker(route.steps[index].text, systemImage: route.steps[index].symbol, coordinate: point)
                        .tint(.indigo)
                }
            }
            ForEach(session.legs.filter { $0.id != session.selectedID }) { leg in
                MapPolyline(leg.line).stroke(.blue.opacity(0.5), lineWidth: 4)
            }
            if let stops = session.trip?.stops ?? session.draft?.stops {
                let start = min(session.trip?.completedCount ?? 0, stops.count)
                let visible = stops[start..<min(start + 24, stops.count)]
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, stop in
                    if let coordinate = session.coordinate(for: stop, at: start + index) {
                        Marker("\(start + index + 1). \(stop.place.name)", coordinate: coordinate)
                    }
                }
            }
            if let fix = turnByTurn ? session.liveFix : session.fix {
                Annotation(t("当前位置", "Current location"), coordinate: coordinate(fix), anchor: .center) {
                    NavigationPointer(course: turnByTurn && session.mode == .driving
                                      ? session.drivingCourse.degrees : fix.course, bearing: mapBearing)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(t("当前位置", "Current location"))
                }
            }
        }
        .mapStyle(.standard(elevation: .flat))
        .onMapCameraChange(frequency: .continuous) { context in
            mapBearing.update(context.camera.heading)
        }
        .accessibilityIdentifier("toolbox.navigation.map")
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width > 0 && geometry.size.height > 0
        } action: { visible in
            guard visible, !recordedLayout else { return }
            recordedLayout = true
            FloeLogger(category: .app).info("directions firstLayout")
        }
        .overlay(alignment: .topLeading) {
            if session.phase == .preview, !showsSearchOptions, let route = session.route,
               let index = viewMode.inspectedStep(route: route.id, count: route.steps.count) {
                stepBrowser(route, index: index).padding(10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if turnByTurn {
                GeometryReader { proxy in
                    mapActions(size: proxy.size)
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            } else {
                HStack(spacing: 8) {
                    if session.route != nil && viewMode != .overview {
                        Button {
                            viewMode = .overview
                            showWholeRoute()
                        } label: {
                            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: Circle())
                        }
                        .accessibilityLabel(t("查看已规划路线", "Show planned route"))
                        .accessibilityIdentifier("toolbox.navigation.overview")
                    }
                    if let fix = session.fix {
                        Button {
                            viewMode = .following
                            follow(fix)
                        } label: {
                            Image(systemName: viewMode.receivesFixes ? "location.fill" : "location")
                                .frame(width: 44, height: 44)
                                .foregroundStyle(.white).background(Color.indigo, in: Circle())
                        }
                        .accessibilityLabel(t("回到当前位置", "Recenter"))
                        .accessibilityIdentifier("toolbox.navigation.recenter")
                    }
                }
                .buttonStyle(.plain)
                .padding(12)
            }
        }
    }

    private func inspect(_ route: ToolboxNavigationRoute, index: Int) {
        guard session.route?.id == route.id, route.steps.indices.contains(index),
              let point = route.steps[index].coordinate else { return }
        showingSteps = false
        viewMode = .inspecting(route: route.id, step: index)
        camera = .camera(.init(centerCoordinate: point, distance: 550, heading: 0, pitch: 0))
    }

    private func stepBrowser(_ route: ToolboxNavigationRoute, index: Int) -> some View {
        let count = route.steps.count
        func arrow(forward: Bool) -> some View {
            let target = viewMode.adjacentStep(route: route.id, count: count, forward: forward) {
                route.steps[$0].coordinate != nil
            }
            return Button {
                if let target { inspect(route, index: target) }
            } label: {
                Image(systemName: forward ? "chevron.forward" : "chevron.backward")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(target == nil)
            .accessibilityLabel(forward ? t("下一个转向点", "Next direction") : t("上一个转向点", "Previous direction"))
            .accessibilityIdentifier(forward ? "toolbox.navigation.nextStep" : "toolbox.navigation.previousStep")
        }
        return HStack(spacing: 0) {
            arrow(forward: false)
            Button { inspect(route, index: index) } label: {
                Text("\(index + 1) / \(count)")
                    .font(.subheadline.bold().monospacedDigit())
                    .lineLimit(1)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(t("回到第 \(index + 1) 步", "Center on step \(index + 1)"))
            .accessibilityValue(route.steps[index].text)
            arrow(forward: true)
        }
        .buttonStyle(.borderless)
        .background(.regularMaterial, in: Capsule())
    }

    private var showsPlaceSearch: Bool { !session.active && session.phase != .arrived && session.resumeCheckpoint == nil }

    private func panel() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let checkpoint = session.resumeCheckpoint, !session.active {
                Label(checkpoint.draft.stops.last?.place.name ?? t("上次行程", "Previous trip"), systemImage: "location.circle")
                    .font(.headline)
                if let next = checkpoint.progress?.next { Text(t("下一站 \(next.place.name)", "Next stop \(next.place.name)")) }
                if let issue = session.issue { issueLabel(issue) }
                if session.phase == .locating || session.routeCalculating { ProgressView() }
                Button(t("继续导航", "Resume navigation"), systemImage: "play.fill") { session.resume(locale: locale) }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.phase == .locating || session.routeCalculating)
                    .accessibilityIdentifier("toolbox.navigation.resumeSaved")
                Button(t("结束上次行程", "End previous trip"), role: .destructive) { discardRecovery = true }
            } else if session.phase == .guiding {
                transitControls
            } else if session.phase == .atStop {
                let reached = session.currentGuidePlace?.name ?? session.title
                Label(t("已到达\(reached)", "Arrived at \(reached)"), systemImage: "mappin.circle.fill").font(.headline)
                if let next = session.trip?.next {
                    Text(t("下一站：\(next.place.name)", "Next stop: \(next.place.name)"))
                }
                if let issue = session.issue { issueLabel(issue) }
                HStack {
                    Button(t("继续下一站", "Continue to next stop"), systemImage: "arrow.right.circle") { session.continueToNextStop() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("toolbox.navigation.nextStop")
                    Button(t("结束导航", "End navigation"), role: .destructive) { endNavigation() }
                }
                guideControls
                recordingControl
            } else if session.phase == .arrived {
                Label(t("已到达目的地", "Arrived at your destination"), systemImage: "checkmark.circle.fill")
                    .font(.title2.bold())
                    .accessibilityIdentifier("toolbox.navigation.arrived")
                Text(session.title).foregroundStyle(.secondary)
                guideControls
                Button(t("完成", "Done")) { session.clearDestination(); query = ""; presentation?.close() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("toolbox.navigation.done")
            } else {
                if !showsSearchOptions { modePicker }
                if showsSearchOptions { searchOptions }
                else if session.destination == nil { savedPlaces }
                else { routePreview }
            }
            if session.storageFailed {
                Label(t("最近的进度或轨迹未能保存", "Recent progress or track points couldn't be saved"), systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var destinationName: String { session.draft?.stops.last?.place.name ?? session.destination?.name ?? "" }

    private var showsSearchOptions: Bool {
        searching || editingQuery || stopDraft != nil || search.loading || search.failed
            || !search.results.isEmpty || !search.completions.isEmpty
    }

    private func cancelSearch() {
        search.cancel()
        searching = false
        editingQuery = false
        stopDraft = nil
        invalidStop = false
        query = destinationName
    }

    private var searchBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(stopDraft == nil ? t("搜索地址或地点", "Search addresses or places") : t("搜索途经点", "Search for a stop"),
                      text: Binding(get: { query }, set: { value in
                          query = value
                          editingQuery = true
                          invalidStop = false
                          search.suggest(value, near: session.fix)
                      }))
                .focused($searching)
                .submitLabel(.search)
                .onSubmit {
                    invalidStop = false
                    search.search(query, near: session.fix)
                }
                .accessibilityIdentifier("toolbox.navigation.search")
            if !query.isEmpty {
                Button(t("清空搜索", "Clear search"), systemImage: "xmark.circle.fill") {
                    query = ""
                    editingQuery = true
                    invalidStop = false
                    search.cancel()
                    searching = true
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
            }
            if showsSearchOptions {
                Button(t("取消", "Cancel")) { cancelSearch() }
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.trailing, 8)
                    .accessibilityIdentifier("toolbox.navigation.cancelSearch")
            }
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var searchOptions: some View {
        if let stopDraft, let destination = stopDraft.stops.last?.place.name {
            Label(t("在到达\(destination)前添加途经点", "Add a stop before \(destination)"), systemImage: "plus.circle")
                .font(.subheadline.weight(.medium))
        }
        if invalidStop {
            Text(t("无法添加此站，请选择与相邻站点不同的地点。", "Choose a different location from the stops immediately before and after it."))
                .font(.callout).foregroundStyle(.secondary)
        }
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
                placeRow(place.name, subtitle: nil) { select(place.navigationMapItem, userPin: true) }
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
            if let draft = session.draft {
                ToolboxStopList(stops: draft.stops, origin: draft.origin, completed: 0)
                HStack {
                    Button(t("添加途经点", "Add stop"), systemImage: "plus") {
                        stopDraft = draft
                        query = ""
                        searching = true
                    }
                    .accessibilityIdentifier("toolbox.navigation.addStop")
                    Button(t("编辑站序", "Edit stops")) { openEditor() }
                }
            }
            if let issue = session.issue { issueLabel(issue) }
            if session.mode == .transit {
                Button(t("开始公交行程", "Start transit trip"), systemImage: "bus") { session.start(locale: locale) }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.routeCalculating)
                    .accessibilityIdentifier("toolbox.navigation.start")
            } else if session.phase == .locating || session.phase == .planning {
                ProgressView(session.phase == .locating
                             ? t("正在获取位置…", "Finding your location…")
                             : t("正在规划路线…", "Calculating routes…"))
                Button(t("取消", "Cancel")) { session.end() }.frame(minHeight: 44)
            } else if let route = session.route {
                HStack {
                    Text(t("路线预览", "Route preview")).font(.headline)
                    Spacer()
                    stepsButton
                }
                if session.routes.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(Array(session.routes.enumerated()), id: \.element.id) { index, option in
                                Button {
                                    session.selectRoute(option.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            if option.id == route.id {
                                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).accessibilityHidden(true)
                                            }
                                            Text(duration(option.duration)).font(.headline)
                                        }
                                        Text(navigationDistance(option.distance, locale: locale)).font(.subheadline.monospacedDigit())
                                        Text(option.name.isEmpty ? routeLabel(index) : option.name)
                                            .font(.caption).lineLimit(2).frame(maxWidth: 190, alignment: .leading)
                                    }
                                    .padding(12).frame(minWidth: 122, alignment: .leading)
                                    .background(option.id == route.id ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("toolbox.navigation.route.\(index)")
                                .accessibilityAddTraits(option.id == route.id ? .isSelected : [])
                            }
                        }
                    }.scrollIndicators(.hidden)
                }
                if session.routes.count == 1, !route.name.isEmpty {
                    Text(route.name).font(.subheadline).foregroundStyle(.secondary)
                }
                if let distance = session.remainingDistance, let time = session.remainingDuration {
                    Text(summary(distance, time)).font(.headline)
                } else if session.draft?.stops.count ?? 0 > 1 {
                    Text(t("首段 \(summary(route.distance, route.duration))", "First leg \(summary(route.distance, route.duration))")).font(.headline)
                } else {
                    Text(summary(route.distance, route.duration)).font(.headline)
                }
                if session.draft?.stops.count ?? 0 > 1 { estimateControl }
                Button(session.draft?.origin == nil ? t("开始导航", "Start navigation") : t("从当前位置导航", "Navigate from here"),
                       systemImage: "location.fill") { session.start(locale: locale) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("toolbox.navigation.start")
                guideControls
            } else {
                Button(t("规划路线", "Calculate route")) { session.calculate() }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                if session.issue == .noRoute || session.issue == .connection || session.issue == .throttled {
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

    @ViewBuilder private func cockpit(size: CGSize) -> some View {
        if let width = ToolboxNavigationViewMode.sidebar(width: size.width, height: size.height) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(spacing: 12) {
                            maneuverCard
                            tripDetails
                        }.padding(12)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    Divider()
                    drivingActions.padding(.horizontal, 12)
                }
                .frame(width: width)
                .background(.background)
                map
            }
        } else {
            VStack(spacing: 0) {
                NavigationShelf(height: size.height * 0.29) { maneuverCard.padding(8) }
                map
                NavigationShelf(height: size.height * 0.25) {
                    tripDetails.padding(.horizontal, 14).padding(.top, 10)
                }
                drivingActions.padding(.horizontal, 12)
            }
        }
    }

    private func mapActions(size: CGSize) -> some View {
        let compact = ToolboxNavigationViewMode.compactMapActions(width: size.width, height: size.height)
        let layout = size.height < 180 ? AnyLayout(HStackLayout(spacing: 8)) :
            AnyLayout(VStackLayout(alignment: .trailing, spacing: 8))
        let canShowRoute = session.route != nil
        let remaining = (session.trip?.stops.count ?? 0) - (session.trip?.completedCount ?? 0)
        let overview = session.legs.count < remaining ? t("已规划路段", "Planned legs") : t("全程", "Overview")
        let followLabel = session.mode == .driving ? t("回到跟车", "Resume follow") : t("回到当前位置", "Recenter")
        return layout {
            if viewMode.receivesFixes, session.mode == .driving {
                Button {
                    guard viewMode.acceptsUpdate(positionedByUser: camera.positionedByUser) else { return }
                    northUp.toggle()
                    if let fix = session.liveFix { follow(fix) }
                } label: {
                    Image(systemName: northUp ? "n.circle.fill" : "location.north.fill")
                        .font(.title3).frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(northUp ? t("切换为车头朝上", "Switch to course up") : t("切换为正北朝上", "Switch to north up"))
                .accessibilityValue(northUp ? t("正北朝上", "North up") : t("车头朝上", "Course up"))
                .accessibilityIdentifier("toolbox.navigation.orientation")
            }
            if viewMode != .overview, canShowRoute {
                Button {
                    viewMode = .overview
                    showWholeRoute()
                } label: {
                    mapActionLabel(overview, symbol: "point.topleft.down.to.point.bottomright.curvepath", compact: compact)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("toolbox.navigation.overview")
            }
            if !viewMode.receivesFixes {
                Button {
                    viewMode = .following
                    if let sample = session.liveFix { follow(sample) }
                    else { camera = .automatic }
                } label: {
                    mapActionLabel(followLabel, symbol: "location.fill", compact: compact)
                        .foregroundStyle(.white).background(Color.indigo, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("toolbox.navigation.recenter")
            }
        }
        .font(.subheadline.bold())
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder private func mapActionLabel(_ title: String, symbol: String, compact: Bool) -> some View {
        if compact {
            Label(title, systemImage: symbol).labelStyle(.iconOnly).font(.title3)
                .frame(width: 44, height: 44).contentShape(Circle())
        } else {
            Label(title, systemImage: symbol)
                .padding(.horizontal, 12).frame(minHeight: 44)
        }
    }

    private var maneuverCard: some View {
        let live = session.liveProgress != nil
        let instruction: (symbol: String, title: String) = switch session.rerouteStatus {
        case .checking: ("location.magnifyingglass", t("正在确认是否偏航", "Checking your position on the route"))
        case .calculating: ("arrow.trianglehead.clockwise", t("正在重算路线…", "Recalculating…"))
        case .offline: ("wifi.slash", t("网络已断开，等待重算", "Offline · Waiting to reroute"))
        case .coolingDown: ("clock", t("重算未成功，请稍后重试", "Couldn't reroute. Try again shortly."))
        case .ready: ("arrow.triangle.turn.up.right.diamond", t("需要重新规划路线", "New route needed"))
        case nil where live: (session.step?.symbol ?? "location.fill", session.step?.text ?? t("继续前往目的地", "Continue to your destination"))
        default: ("location.slash", t("等待精确定位", "Waiting for an accurate location"))
        }
        let next: (symbol: String, text: String)? = {
            if let close = session.followOn { return (close.symbol, close.instruction(locale)) }
            guard !simple, live, let route = session.route, let index = session.maneuver?.index,
                  route.steps.indices.contains(index + 1) else { return nil }
            let following = route.steps[index + 1]
            return (following.symbol, t("随后 · \(following.text)", "Then · \(following.text)"))
        }()
        return NavigationTurnBanner(instruction: instruction, distance: live ? session.maneuver?.distance : nil,
                                    next: next, simple: simple, live: live, locale: locale)
    }

    private var tripDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let estimate = session.readout {
                if let next = session.trip?.next, (session.trip?.stops.count ?? 0) > 1 {
                    if estimate.scope == .nextStop {
                        Text(t("仅至下一站 · \(next.place.name)", "To next stop only · \(next.place.name)"))
                    } else if !simple, let time = session.nextStopDuration, time > 0 {
                        Text(t("下一站 · \(next.place.name) · \(duration(time))", "Next stop · \(next.place.name) · \(duration(time))"))
                            .font(.subheadline).lineLimit(2)
                    }
                }
                NavigationTripMetrics(estimate: estimate, locale: locale)
            } else if session.rerouteStatus == .ready {
                Button(t("重试重算", "Retry route")) { session.retryReroute() }.frame(minHeight: 44)
                if let issue = session.issue { issueLabel(issue) }
            } else {
                Text(session.title).font(.headline).lineLimit(2)
            }
            if let index = session.upcomingFailedLeg {
                Text(t("第 \(index) 段暂不可用", "Leg \(index) is unavailable")).font(.caption).foregroundStyle(.secondary)
            }
            if session.storageFailed {
                Label(t("最近的进度或轨迹未能保存", "Recent progress or track points couldn't be saved"), systemImage: "exclamationmark.circle")
                    .font(.footnote)
            }
            if !simple, let fix = session.liveFix {
                NavigationInstruments(fix: fix)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stepsButton: some View {
        Button(turnByTurn ? t("步骤", "Steps") : t("路线步骤", "Route steps"), systemImage: "list.bullet") {
            showingSteps = true
        }
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(t("路线步骤", "Route steps"))
        .accessibilityIdentifier("toolbox.navigation.steps")
    }

    private var drivingActions: some View {
        HStack(spacing: 0) {
            muteButton
            let once = session.muted
            Button(once ? t("播一次", "Play once") : t("重播", "Repeat"), systemImage: "arrow.counterclockwise") {
                session.repeatInstruction(onceWhileMuted: once)
            }
            .disabled(session.liveProgress == nil || session.step == nil)
            .accessibilityLabel(once ? t("播报下一步一次，保持静音", "Play direction once and stay muted") : t("重播下一步", "Repeat direction"))
            .accessibilityIdentifier("toolbox.navigation.repeat")
            stepsButton
            if session.mode == .driving {
                Button(simple ? t("详情", "Details") : t("简洁", "Simple"),
                       systemImage: simple ? "rectangle.grid.2x2" : "rectangle") {
                    simpleDriving.toggle()
                }
                .accessibilityLabel(simple ? t("显示详情", "Show details") : t("简洁导航", "Simple guidance"))
                .accessibilityIdentifier("toolbox.navigation.simple")
            }
            stopButton
        }
        .labelStyle(NavigationActionLabel())
        .buttonStyle(NavigationControlStyle())
        .padding(.vertical, 6)
    }

    private var muteButton: some View {
        Button(session.muted ? t("开声音", "Unmute") : t("静音", "Mute"),
               systemImage: session.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") { session.toggleMute() }
            .accessibilityValue(session.muted ? t("语音已关闭", "Voice off") : t("语音已开启", "Voice on"))
            .accessibilityIdentifier("toolbox.navigation.mute")
    }

    private var stopButton: some View {
        Button(t("结束", "End"), systemImage: "xmark.circle.fill", role: .destructive, action: endNavigation)
            .accessibilityLabel(t("结束导航", "End navigation"))
            .foregroundStyle(.red)
            .accessibilityIdentifier("toolbox.navigation.stop")
    }

    private var transitControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let next = session.trip?.next { Label(next.place.name, systemImage: "bus").font(.headline) }
            mapsButton(title: t("在 Apple 地图打开本段", "Open this leg in Apple Maps"))
            Button(t("本段已完成", "Complete leg")) { session.completeTransitLeg() }.buttonStyle(.bordered)
            if let issue = session.issue { issueLabel(issue) }
            HStack {
                muteButton
                stepsButton
                Spacer()
                stopButton
            }.buttonStyle(.bordered)
            guideControls
            recordingControl
        }
    }

    private var estimateControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            if session.estimating {
                ProgressView(t("正在计算全程预估 · 已算 \(session.estimatesCalculated) 段",
                               "Estimating trip · \(session.estimatesCalculated) legs calculated"))
            } else {
                Button(t("查看全程预估", "Estimate full trip"), action: session.estimateWholeRoute)
                    .disabled(session.route == nil)
            }
            if let index = session.estimatesFailedLeg {
                Text(t("第 \(index) 段暂不可用，可重试。", "Leg \(index) is unavailable. Try again.")).font(.caption)
            }
        }
    }

    private var recordingControl: some View {
        Button(session.recording ? t("停止记录", "Stop recording") : t("记录轨迹", "Record track"),
               systemImage: session.recording ? "record.circle.fill" : "record.circle") {
            session.toggleTrackRecording()
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("toolbox.navigation.recordTrack")
    }

    private var guideControls: some View {
        ToolboxGuideControls(session: session)
    }

    private var stepsSheet: some View {
        NavigationStack {
            List {
                if turnByTurn {
                    Section(t("沿途服务", "On the way")) {
                        ScrollView(.horizontal) { guideControls }
                        recordingControl
                    }
                }
                if let trip = session.trip {
                    ToolboxStopList(stops: trip.stops, origin: session.draft?.origin, completed: trip.completedCount)
                    if session.mode != .transit, trip.stops.count - trip.completedCount > 1 { estimateControl }
                }
                if let route = session.route {
                    Section(session.active ? t("本段路线", "Current leg") : t("路线预览", "Route preview")) {
                        if !route.name.isEmpty { Text(route.name).font(.headline) }
                        if route.steps.isEmpty { Text(t("暂无转向指引", "No turn directions available")) }
                        ForEach(route.steps.indices, id: \.self) { index in
                            let step = route.steps[index]
                            if step.coordinate != nil {
                                Button {
                                    inspect(route, index: index)
                                } label: {
                                    HStack {
                                        stepRow(step, at: index)
                                        Spacer(minLength: 8)
                                        Image(systemName: "map").foregroundStyle(.tint).accessibilityHidden(true)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint(t("在地图上查看这一步", "Show this step on the map"))
                                .accessibilityIdentifier("toolbox.navigation.step.\(index)")
                            } else {
                                stepRow(step, at: index)
                            }
                        }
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

    private func stepRow(_ step: ToolboxNavigationRoute.Step, at index: Int) -> some View {
        let current = session.liveProgress != nil && index == session.maneuver?.index
        return VStack(alignment: .leading, spacing: 5) {
            if current {
                Text(t("下一步", "Next")).font(.caption.bold()).foregroundStyle(.tint)
            }
            Label(step.text, systemImage: step.symbol).font(current ? .headline : .body)
            if let travelled = session.liveProgress, let next = session.maneuver, index >= next.index {
                Text(navigationDistance(step.offset - travelled, locale: locale))
                    .font(.subheadline.monospacedDigit())
            } else if session.phase == .preview {
                let distance = navigationDistance(step.offset, locale: locale)
                Text(t("距起点 \(distance)", "\(distance) from start")).font(.caption)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private func issueLabel(_ issue: ToolboxNavigationSession.Issue) -> some View {
        let copy = switch issue {
        case .precise: t("请开启精确定位以开始引导。", "Turn on Precise Location to start guidance.")
        case .permission: t("请在系统设置中允许定位。", "Allow location access in Settings.")
        case .noLocation: t("暂时无法获取位置，请重试。", "Couldn't get your location. Try again.")
        case .noRoute: t("没有找到适合此出行方式的路线。", "No route was found for this travel mode.")
        case .connection: t("路线暂不可用，请检查网络并重试。", "Check your connection and try again.")
        case .couldNotStart: t("暂时无法开始导航，请重试。", "Couldn't start navigation. Try again.")
        case .placeUnavailable: t("找不到这一站，请重新选择地点。", "This stop is unavailable. Choose the place again.")
        case .throttled: t("地图服务暂时繁忙，请稍后重试。", "Maps is busy. Try again shortly.")
        }
        return VStack(alignment: .leading, spacing: 4) {
            Label(copy, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.secondary)
            if let leg = session.failedLeg {
                Text(t("第 \(leg) 段路线暂不可用。", "Leg \(leg) is unavailable.")).font(.caption)
            }
            if issue == .precise || issue == .permission {
                Button(t("打开设置", "Open Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.frame(minHeight: 44)
            }
        }
    }

    private func mapsButton(title: String) -> some View {
        Button(title, systemImage: "arrow.up.right.square") { Task { mapsFailed = !(await session.openInMaps()) } }
            .buttonStyle(.borderedProminent)
            .frame(minHeight: 44)
            .accessibilityIdentifier("toolbox.navigation.openMaps")
    }

    private func select(_ item: MKMapItem, userPin: Bool = false) {
        let lookup = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard showsPlaceSearch else { cancelSearch(); return }
        if let stopDraft {
            guard stopDraft == session.draft, !stopDraft.stops.isEmpty else { cancelSearch(); return }
            guard let place = ToolboxMapPlace(item: item, query: lookup.isEmpty ? nil : lookup, userPin: userPin) else {
                invalidStop = true
                return
            }
            var stops = stopDraft.stops
            stops.insert(.init(place: place, behavior: .passThrough), at: stops.count - 1)
            guard ToolboxTripDraft(origin: stopDraft.origin, stops: stops, mode: stopDraft.mode).isValid else {
                invalidStop = true
                return
            }
            session.editStops(stops)
        } else {
            session.prepare(item, query: lookup.isEmpty ? nil : lookup, userPin: userPin)
        }
        cancelSearch()
    }

    private func openEditor() {
        guard let draft = session.draft else { return }
        if session.active, let trip = session.trip {
            editingStops = .init(value: .init(origin: nil, stops: Array(trip.stops.dropFirst(trip.completedCount)),
                                             mode: draft.mode, baseRevision: trip.revision))
        } else { editingStops = .init(value: draft) }
    }

    private func applyEditor() {
        guard let edited = editedDraft else { return }
        editedDraft = nil
        if edited.baseRevision != nil {
            presentation?.open(edited, modelID: nil, conversationID: session.linkedConversationID, routeID: session.routeID)
        } else { session.editStops(edited.stops) }
    }

    private func saveRoute() {
        guard !savingRoute else { return }
        savingRoute = true
        Task {
            defer { savingRoute = false }
            do { try await session.saveRoute(named: routeName) }
            catch { routeSaveFailed = true }
        }
    }

    private func coordinate(_ fix: SendableLocation) -> CLLocationCoordinate2D {
        .init(latitude: fix.latitude, longitude: fix.longitude)
    }

    private func endNavigation() {
        endingJourney = session.activeJourney
    }

    private func heading(_ fix: SendableLocation) -> Double {
        if turnByTurn && session.mode == .driving {
            return session.drivingCourse.heading(northUp: northUp)
        }
        return (fix.speed ?? 0) >= 2 ? fix.course ?? 0 : 0
    }

    private func follow(_ fix: SendableLocation) {
        let driving = session.mode == .driving
        let distance = driving ? max(220, min(680, (fix.speed ?? 0) * 18)) : 240
        camera = .camera(.init(centerCoordinate: coordinate(fix), distance: distance,
                               heading: heading(fix), pitch: driving && session.active ? 32 : 0))
    }

    private func showWholeRoute() {
        guard let line = session.route?.line else { return }
        var rect = session.legs.reduce(line.boundingMapRect) { $0.union($1.line.boundingMapRect) }
        if turnByTurn, let fix = session.liveFix {
            rect = rect.union(MKMapRect(origin: MKMapPoint(coordinate(fix)), size: .init(width: 1, height: 1)))
        }
        camera = .rect(rect.insetBy(dx: -max(rect.width * 0.16, 350), dy: -max(rect.height * 0.16, 350)))
    }

    private func syncCamera() {
        if case .inspecting = viewMode { return }
        if session.active && viewMode == .browsing { return }
        if !session.active || viewMode == .overview {
            showWholeRoute()
        } else if viewMode.receivesFixes, let sample = session.liveFix {
            follow(sample)
        }
    }

    private func duration(_ seconds: TimeInterval) -> String {
        ToolboxNavigationReadout.durationText(seconds, locale: locale)
    }

    private func summary(_ distance: Double, _ time: TimeInterval) -> String {
        let length = navigationDistance(distance, locale: locale)
        guard time > 0 else { return length }
        let now = Date.now
        let arrival = ToolboxNavigationReadout.arrivalText(now.addingTimeInterval(time), now: now, locale: locale)
        return "\(length) · \(duration(time)) · " + t("预计 \(arrival) 到达", "Arrive around \(arrival)")
    }

    private func routeLabel(_ index: Int) -> String {
        t("路线 \(index + 1)", "Route \(index + 1)")
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}

/// A manual rotation changes the actual camera bearing even when tracking
/// is off. Only the marker observes this value, not the entire route or HUD.
@MainActor
private final class NavigationMapBearing: ObservableObject {
    @Published private(set) var heading: Double = 0

    func update(_ value: Double) {
        if value.isFinite && heading != value { heading = value }
    }
}

private struct NavigationPointer: View {
    let course: Double?
    @ObservedObject var bearing: NavigationMapBearing

    var body: some View {
        ZStack {
            Circle().fill(.blue).stroke(.white, lineWidth: 2)
            if let course {
                Image(systemName: "location.north.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .rotationEffect(.degrees(ToolboxDrivingCourse.pointer(course: course, mapHeading: bearing.heading)))
            }
        }
        .frame(width: course == nil ? 18 : 34, height: course == nil ? 18 : 34)
        .shadow(radius: 2)
    }
}

private struct NavigationShelf<Content: View>: View {
    let height: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxHeight: height)
    }
}

private struct NavigationTurnBanner: View {
    let instruction: (symbol: String, title: String)
    let distance: Double?
    let next: (symbol: String, text: String)?
    let simple: Bool
    let live: Bool
    let locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Image(systemName: instruction.symbol).font(.system(size: simple ? 44 : 36, weight: .bold))
                    .frame(width: 50).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if let distance {
                        Text(ToolboxNavigationTurn.distanceText(distance, locale: locale))
                            .font(.largeTitle.bold()).monospacedDigit()
                            .accessibilityIdentifier("toolbox.navigation.turnDistance")
                    }
                    Text(instruction.title)
                        .font(simple ? .title2.bold() : .title3.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("toolbox.navigation.instruction")
                }
            }
            .accessibilityElement(children: .combine)
            if let next {
                Divider().overlay(.white.opacity(0.35))
                Label(next.text, systemImage: next.symbol)
                    .font(.subheadline.weight(.medium)).lineLimit(2)
                    .accessibilityIdentifier("toolbox.navigation.followOn")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background(live ? Color(red: 0.02, green: 0.34, blue: 0.26) : Color(red: 0.21, green: 0.26, blue: 0.33),
                    in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct NavigationTripMetrics: View {
    let estimate: ToolboxNavigationReadout
    let locale: Locale

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                columns(horizontal: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                columns(horizontal: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("toolbox.navigation.summary")
    }

    @ViewBuilder private func columns(horizontal: Bool) -> some View {
        metric(navigationText("预计到达", "Arrival", locale),
               ToolboxNavigationReadout.arrivalText(estimate.arrival, now: .now, locale: locale), horizontal)
        if horizontal { Spacer(minLength: 0) }
        metric(navigationText("剩余时间", "Time left", locale),
               ToolboxNavigationReadout.durationText(estimate.duration, locale: locale), horizontal)
        if horizontal { Spacer(minLength: 0) }
        metric(navigationText("剩余里程", "Distance left", locale),
               navigationDistance(estimate.distance, locale: locale), horizontal)
    }

    @ViewBuilder private func metric(_ label: String, _ value: String, _ horizontal: Bool) -> some View {
        if horizontal {
            VStack(spacing: 1) {
                Text(value).font(.title3.bold()).monospacedDigit()
                Text(label).font(.caption).foregroundStyle(.secondary)
            }.fixedSize()
        } else {
            Text(label + "  " + value).font(.headline).monospacedDigit()
        }
    }
}

/// Refresh only the instrument strip as the speedometer's five-second
/// freshness limit elapses. No extra location stream or map redraw timer.
private struct NavigationInstruments: View {
    let fix: SendableLocation
    @Environment(\.locale) private var locale

    var body: some View {
        TimelineView(.explicit([fix.timestamp, fix.timestamp.addingTimeInterval(5.01)])) { context in
            let reading = ToolboxSpeedReading(
                fix: .init(latitude: fix.latitude, longitude: fix.longitude, horizontalAccuracy: fix.accuracy,
                           timestamp: fix.timestamp, altitude: fix.altitude, verticalAccuracy: fix.verticalAccuracy,
                           speed: fix.speed, course: fix.course),
                live: true, precise: true, unit: .metric, now: max(context.date, Date.now))
            HStack(spacing: 14) {
                if let speed = reading.speed {
                    let amount = speed.formatted(.number.precision(.fractionLength(0)).locale(locale))
                    Label(amount + " km/h", systemImage: "speedometer")
                        .accessibilityLabel(navigationText("速度", "Speed", locale) + " " + amount + " km/h")
                }
                if let altitude = reading.altitude {
                    let amount = altitude.formatted(.number.precision(.fractionLength(0)).locale(locale))
                    Label(amount + " m", systemImage: "mountain.2")
                        .accessibilityLabel(navigationText("海拔", "Altitude", locale) + " " + amount + " m")
                }
            }
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private struct NavigationActionLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 3) {
            configuration.icon.font(.title3.weight(.semibold))
            configuration.title.font(.caption.weight(.medium))
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .contentShape(Rectangle())
    }
}

private struct NavigationControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(minWidth: 44, minHeight: 48)
            .background(configuration.isPressed ? Color.secondary.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 12))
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

#endif
