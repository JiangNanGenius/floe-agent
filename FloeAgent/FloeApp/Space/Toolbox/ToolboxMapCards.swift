// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import SwiftUI
import MapKit
import FloeToolboxUtilities

struct ToolboxMapResultCard: View {
    let result: ToolboxMapResult
    var conversationID: UUID?
    var compact = false
    @Environment(\.toolboxNavigationPresentation) private var navigation
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let story = result.story { ToolboxGuideStoryCard(story: story) }
            else if let route = result.route {
                Label(route.destination, systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.headline)
                Text(t("\(route.stopCount) 站 · \(route.mode.title(locale))", "\(route.stopCount) stops · \(route.mode.title(locale))"))
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(route.preview) { Text($0.place.name).font(.callout) }
                if let legs = result.legs {
                    Text(t("首段预估", "First leg estimate")).font(.caption).foregroundStyle(.secondary)
                    ToolboxLegTotals(legs: legs)
                }
                if let leg = result.failedLeg {
                    Text(t("第 \(leg) 段路线暂不可用", "Leg \(leg) is unavailable")).font(.callout)
                }
                if let navigation {
                    Button(t("查看路线", "View route"), systemImage: "map") {
                        Task { await navigation.open(route, modelID: result.modelID, conversationID: conversationID) }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("chat.maps.openRoute")
                }
            }
            else if let draft = result.draft {
                if !compact { preview(draft.stops.map(\.place)) }
                ToolboxStopList(stops: draft.stops, origin: draft.origin, completed: 0)
                if let legs = result.legs { ToolboxLegTotals(legs: legs) }
                if let leg = result.failedLeg {
                    Text(t("第 \(leg) 段路线暂不可用", "Leg \(leg) is unavailable")).font(.callout)
                }
                if let navigation {
                    Button(t("查看路线", "View route"), systemImage: "map") {
                        navigation.open(draft, modelID: result.modelID, conversationID: conversationID)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("chat.maps.openRoute")
                }
            } else if let trip = result.trip {
                if let next = trip.nextStop {
                    Label(t("下一站 \(next.place.name)", "Next stop: \(next.place.name)"), systemImage: "location")
                        .font(.headline)
                }
                if let remaining = trip.remainingSeconds {
                    Text(t("全程还需 \(ToolboxLegTotals.travelTime(remaining, locale: locale))",
                           "Remaining trip: \(ToolboxLegTotals.travelTime(remaining, locale: locale))"))
                }
                if let step = trip.nextInstruction { Text(step).font(.callout).foregroundStyle(.secondary) }
                if let navigation {
                    Button(t("返回导航", "Return to navigation"), systemImage: "map") { navigation.open() }
                        .buttonStyle(.bordered)
                }
            } else if let places = result.places, !places.isEmpty {
                if result.status == .ambiguous { Text(t("请选择你指的地点", "Which place did you mean?")).font(.headline) }
                if !compact { preview(places) }
                ForEach(places) { place in
                    Button {
                        let draft = ToolboxTripDraft(origin: nil, stops: [.init(place: place, behavior: .visit)], mode: .driving)
                        navigation?.open(draft, modelID: result.modelID, conversationID: conversationID)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(place.name, systemImage: "mappin.circle").foregroundStyle(.primary)
                            if let address = place.address { Text(address).font(.caption).foregroundStyle(.secondary) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(navigation == nil || result.status == .ambiguous)
                }
                if result.status == .guideUnavailable {
                    Text(t("目前没有找到能核实的讲解资料。", "No verified information for a guide is available yet.")).foregroundStyle(.secondary)
                }
            } else {
                Text(emptyMessage).font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("chat.maps.result")
    }

    private func preview(_ places: [ToolboxMapPlace]) -> some View {
        Map(initialPosition: .automatic, interactionModes: []) {
            ForEach(Array(places.enumerated()), id: \.offset) { _, place in
                if let coordinate = place.coordinate { Marker(place.name, coordinate: coordinate) }
            }
        }
        .id(places.map(\.id))
        .frame(height: 144)
        .clipShape(.rect(cornerRadius: 12))
        .accessibilityHidden(true)
    }

    private var emptyMessage: String {
        switch result.status {
        case .locationUnavailable: t("暂时无法使用当前位置，可以指定起点。", "Current location is unavailable. Try a named starting point.")
        case .staleTrip: t("行程已变化，请重新规划剩余站点。", "The route has changed. Plan the remaining stops again.")
        case .invalidStops: t("请检查相邻站点是否相同。", "Check for duplicate consecutive stops.")
        case .noTrip: t("当前没有正在导航的行程。", "There is no active trip.")
        default: t("没有找到匹配的地点。", "No matching places were found.")
        }
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}

struct ToolboxStopList: View {
    let stops: [ToolboxTripStop]
    let origin: ToolboxMapPlace?
    let completed: Int
    @Environment(\.locale) private var locale
    @State private var visible = 24

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            if let origin { Label(origin.name, systemImage: "circle").foregroundStyle(.secondary) }
            ForEach(Array(stops.prefix(visible).enumerated()), id: \.element.id) { index, stop in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(stop.place.name, systemImage: index < completed ? "checkmark.circle.fill" : "\(index + 1).circle")
                    Spacer(minLength: 4)
                    if index == stops.count - 1 { Text(navigationText("终点", "Destination", locale)) }
                    else if stop.behavior == .visit { Text(navigationText("停留", "Visit", locale)) }
                    else { Text(navigationText("经过", "Pass through", locale)) }
                }
            }
            if visible < stops.count {
                Button(navigationText("显示更多站点", "Show more stops", locale)) {
                    visible += 24
                }
            }
        }
        .font(.subheadline)
        .accessibilityIdentifier("toolbox.navigation.stopList")
    }
}

struct ToolboxLegTotals: View {
    let legs: [ToolboxMapResult.Leg]
    @Environment(\.locale) private var locale

    var body: some View {
        let distance = navigationDistance(legs.reduce(0) { $0 + $1.distanceMeters }, locale: locale)
        let time = Self.travelTime(legs.reduce(0) { $0 + $1.durationSeconds }, locale: locale)
        VStack(alignment: .leading, spacing: 4) {
            Text("\(distance) · \(time)").font(.headline).monospacedDigit()
            if legs.count > 1 {
                DisclosureGroup(navigationText("分段用时 · 停留另计", "Travel time by leg · excludes stops", locale)) {
                    ForEach(Array(legs.enumerated()), id: \.offset) { index, leg in
                        let duration = Self.travelTime(leg.durationSeconds, locale: locale)
                        Text(navigationText("第 \(index + 1) 段  \(duration)", "Leg \(index + 1)  \(duration)", locale))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.font(.caption)
            }
        }
    }

    static func travelTime(_ seconds: Double, locale: Locale) -> String {
        Duration.seconds(seconds.isFinite ? max(0, seconds) : 0).formatted(
            .units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2).locale(locale))
    }
}

struct ToolboxWaypointEditor: View {
    @State private var waypoints: [ToolboxTripStop]
    @State private var destination: ToolboxTripStop?
    @State private var query = ""
    @State private var matches: [ToolboxMapPlace] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var searching = false
    @State private var searchFailed = false
    let mode: ToolboxTravelMode
    let origin: ToolboxMapPlace?
    let save: ([ToolboxTripStop]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    init(stops: [ToolboxTripStop], mode: ToolboxTravelMode, origin: ToolboxMapPlace?,
         save: @escaping ([ToolboxTripStop]) -> Void) {
        _waypoints = State(initialValue: Array(stops.dropLast()))
        _destination = State(initialValue: stops.last)
        self.mode = mode
        self.origin = origin
        self.save = save
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField(t("添加途经点", "Add a stop"), text: $query)
                            .submitLabel(.search).onSubmit(search)
                            .accessibilityIdentifier("toolbox.navigation.edit.search")
                        Button(t("搜索", "Search"), action: search)
                            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || searching)
                    }
                    if searchFailed { Text(t("未能找到地点", "Couldn't find a place")).foregroundStyle(.secondary) }
                    ForEach(matches) { place in
                        Menu {
                            Button(t("添加途经点", "Add a stop")) { select(place, asDestination: false) }
                            Button(t("设为终点", "Set destination")) { select(place, asDestination: true) }
                        } label: {
                            VStack(alignment: .leading) {
                                Label(place.name, systemImage: "plus.circle")
                                if let address = place.address { Text(address).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                ForEach($waypoints) { $stop in
                    Picker(stop.place.name, selection: $stop.behavior) {
                        Text(t("经过", "Pass through")).tag(ToolboxTripStop.Behavior.passThrough)
                        Text(t("停留", "Visit")).tag(ToolboxTripStop.Behavior.visit)
                    }
                }
                .onDelete { waypoints.remove(atOffsets: $0) }
                .onMove { waypoints.move(fromOffsets: $0, toOffset: $1) }
                if let destination { Label(destination.place.name, systemImage: "flag.checkered") }
            }
            .navigationTitle(t("编辑站序", "Edit stops"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) { EditButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("预览", "Preview")) {
                        if let destination { save(waypoints + [destination]) }
                        dismiss()
                    }
                    .disabled(!validStops)
                }
            }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private var validStops: Bool {
        guard let destination else { return false }
        return ToolboxTripDraft(origin: origin, stops: waypoints + [destination], mode: mode).isValid
    }

    private func select(_ place: ToolboxMapPlace, asDestination: Bool) {
        if asDestination { destination = .init(place: place, behavior: .visit) }
        else { waypoints.append(.init(place: place, behavior: .passThrough)) }
        matches = []
        query = ""
    }

    private func search() {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        searchTask?.cancel()
        searching = true
        searchFailed = false
        searchTask = Task {
            let found = try? await ToolboxMapService().search(value)
            guard !Task.isCancelled else { return }
            searching = false
            matches = found ?? []
            searchFailed = matches.isEmpty
        }
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}

struct ToolboxGuideControls: View {
    @ObservedObject var session: ToolboxNavigationSession
    @Environment(\.locale) private var locale
    @State private var requestedPlace: ToolboxMapPlace?

    var body: some View {
        if session.mode != .transit {
            HStack {
                Button(t("沿途讲解", "Tour guide"), systemImage: session.guideEnabled ? "waveform.circle.fill" : "waveform.circle") {
                    session.toggleGuide()
                }
                .accessibilityAddTraits(session.guideEnabled ? .isSelected : [])
                .accessibilityIdentifier("toolbox.navigation.guideToggle")
                if let place = session.currentGuidePlace {
                    Button(t("景点介绍", "About this place")) { requestedPlace = place }
                }
                if session.featuredStory != nil {
                    Button(t("重听", "Replay")) { session.replayGuide() }
                    Button(t("跳过", "Skip")) { session.skipGuide() }
                }
            }
            .buttonStyle(.bordered)
            .sheet(item: $requestedPlace) { place in
                ToolboxManualGuide(place: place, current: session.featuredStory?.place.id == place.id ? session.featuredStory : nil,
                                   session: session)
            }
        }
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}

private struct ToolboxManualGuide: View {
    let place: ToolboxMapPlace
    let current: ToolboxGuideStory?
    @ObservedObject var session: ToolboxNavigationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var story: ToolboxGuideStory?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            ScrollView {
                if let story = story ?? current { ToolboxGuideStoryCard(story: story).padding() }
                else if loading { ProgressView(navigationText("正在准备讲解…", "Preparing a guide…", locale)).padding() }
                else {
                    VStack(alignment: .leading, spacing: 8) {
                        if let address = place.address { Label(address, systemImage: "mappin.circle") }
                        Text(navigationText("目前没有找到能核实的讲解资料。", "No verified information for a guide is available yet.", locale))
                            .foregroundStyle(.secondary)
                    }.padding()
                }
            }.navigationTitle(place.name)
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button(navigationText("完成", "Done", locale)) { dismiss() }
                } }
        }
        .task {
            if current == nil { story = try? await session.previewGuide(place, language: locale) }
            loading = false
        }
    }
}

private struct ToolboxGuideStoryCard: View {
    let story: ToolboxGuideStory
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var task: Task<Void, Never>?
    @State private var preparing = false
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(story.place.name, systemImage: "waveform").font(.headline)
            Text(story.text).textSelection(.enabled)
            ForEach(story.sources, id: \.url) { source in
                Link(source.title, destination: source.url).font(.caption)
            }
            Button(navigationText("播放讲解", "Play guide", locale), systemImage: "speaker.wave.2") {
                preparing = true
                busy = false
                task = Task {
                    let audio = try? await ToolboxSpokenAudio.render(story.text, locale: locale, maximumSeconds: 40)
                    guard !Task.isCancelled else { return }
                    preparing = false
                    if let audio { busy = !ToolboxNavigationVoice.shared.playGuide(audio, manual: true) }
                    else { busy = true }
                }
            }.buttonStyle(.bordered).disabled(preparing)
            if busy { Text(navigationText("语音暂不可用，请稍后再试。", "Audio is unavailable right now. Try again in a moment.", locale)).font(.caption) }
        }
        .onDisappear { task?.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                task?.cancel()
                preparing = false
            }
        }
    }
}
#endif
