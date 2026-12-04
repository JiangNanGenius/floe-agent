// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(MapKit)
import SwiftUI
import MapKit
import FloeToolboxUtilities

extension Notification.Name {
    static let floeSavedRoutesChanged = Notification.Name("floe.toolbox.savedRoutesChanged")
}

struct ToolboxRouteLibraryView: View {
    var conversationID: UUID? = nil
    let open: (ToolboxSavedRoute) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var routes: [ToolboxSavedRoute] = []
    @State private var activities: [ToolboxRouteCheckpoint] = []
    @State private var deleting: ToolboxSavedRoute?
    @State private var failed = false
    @State private var loaded = false

    var body: some View {
        let versionCounts = Dictionary(grouping: routes, by: \.routeID).mapValues(\.count)
        NavigationStack {
            List {
                Section(t("已保存路线", "Saved routes")) {
                    if loaded && routes.isEmpty { Text(t("还没有保存的路线", "No saved routes yet")).foregroundStyle(.secondary) }
                    ForEach(routes) { route in
                        Button {
                            dismiss()
                            open(route)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(route.name)
                                Text(t("\(route.draft.stops.count) 站 · \(route.draft.mode.title(locale))",
                                       "\(route.draft.stops.count) stops · \(route.draft.mode.title(locale))"))
                                    .font(.caption).foregroundStyle(.secondary)
                                if versionCounts[route.routeID, default: 0] > 1 {
                                    let date = route.modifiedAt.formatted(.dateTime.month().day().hour().minute().locale(locale))
                                    Label(route.imported ? t("来自配对设备 · \(date)", "Paired device · \(date)")
                                          : t("本机版本 · \(date)", "Local version · \(date)"),
                                          systemImage: route.imported ? "iphone" : "internaldrive")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions { Button(t("删除", "Delete"), role: .destructive) { deleting = route } }
                    }
                }
                if conversationID == nil {
                    Section(t("行程记录", "Trip history")) {
                        if loaded && activities.isEmpty { Text(t("还没有行程记录", "No trips yet")).foregroundStyle(.secondary) }
                        ForEach(activities) { activity in
                            NavigationLink {
                                ToolboxTrackReview(activity: activity)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(activity.draft.stops.last?.place.name ?? t("行程", "Trip"))
                                    Text(activity.startedAt.formatted(.dateTime.year().month().day().hour().minute().locale(locale)))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(t("我的路线", "My routes"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("完成", "Done")) { dismiss() } }
            }
            .task { await reload() }
            .refreshable { await reload() }
            .alert(t("路线暂不可用", "Routes are unavailable right now"), isPresented: $failed) {
                Button(t("重试", "Retry")) { Task { await reload() } }
                Button(t("关闭", "Close"), role: .cancel) {}
            }
            .confirmationDialog(t("删除保存的路线", "Delete saved route"),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible, presenting: deleting) { route in
                Button(t("删除路线", "Delete route"), role: .destructive) {
                    Task {
                        do {
                            try await ToolboxRouteLibrary.archive.deleteRoute(route)
                            NotificationCenter.default.post(name: .floeSavedRoutesChanged, object: nil)
                            await reload()
                        } catch { failed = true }
                    }
                }
            }
        }
    }

    private func reload() async {
        do {
            routes = try await ToolboxRouteLibrary.archive.routes(conversationID: conversationID)
            if conversationID == nil { activities = try await ToolboxRouteLibrary.archive.activities() }
            loaded = true
        } catch { failed = true }
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}

struct ToolboxConversationRoutesBar: View {
    let conversationID: UUID
    @Environment(\.locale) private var locale
    @Environment(\.toolboxNavigationPresentation) private var presentation
    @State private var available = false
    @State private var showing = false

    var body: some View {
        Group {
            if let presentation, available {
                Button(navigationText("已保存路线", "Saved routes", locale), systemImage: "map") { showing = true }
                    .buttonStyle(.bordered)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("chat.maps.savedRoutes")
                    .sheet(isPresented: $showing) {
                        ToolboxRouteLibraryView(conversationID: conversationID) { presentation.open($0) }
                    }
            }
        }
        .task(id: conversationID) { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .floeSavedRoutesChanged)) { _ in
            Task { await reload() }
        }
    }

    private func reload() async {
        available = (try? await ToolboxRouteLibrary.archive.routes(conversationID: conversationID).isEmpty) == false
    }
}

private struct ToolboxTrackReview: View {
    let activity: ToolboxRouteCheckpoint
    @Environment(\.locale) private var locale
    @State private var lines: [MKPolyline] = []
    @State private var camera = MapCameraPosition.automatic
    @State private var loading = true
    @State private var failed = false
    @State private var removing = false
    @State private var sampleCount = 0

    var body: some View {
        Group {
            if loading { ProgressView() }
            else if sampleCount == 0 {
                ContentUnavailableView(t("没有已保存的轨迹", "No saved track"), systemImage: "location.slash")
            } else {
                Map(position: $camera) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        if line.pointCount == 1 { Marker(t("记录位置", "Recorded position"), coordinate: line.coordinate) }
                        else { MapPolyline(line).stroke(.blue, lineWidth: 4) }
                    }
                }.accessibilityIdentifier("toolbox.navigation.trackMap")
            }
        }
        .navigationTitle(activity.draft.stops.last?.place.name ?? t("行程记录", "Trip history"))
        .task { await reload() }
        .toolbar {
            if sampleCount > 0 {
                ToolbarItem(placement: .primaryAction) {
                    Button(t("删除轨迹", "Delete track"), systemImage: "trash", role: .destructive) { removing = true }
                }
            }
        }
        .confirmationDialog(t("删除本次实际轨迹", "Delete this recorded track"), isPresented: $removing,
                            titleVisibility: .visible) {
            Button(t("删除轨迹", "Delete track"), role: .destructive) {
                Task {
                    do {
                        try await ToolboxRouteLibrary.archive.deleteTrack(activity.id)
                        await reload()
                    } catch { failed = true }
                }
            }
        }
        .alert(t("轨迹暂不可用", "Track is unavailable right now"), isPresented: $failed) {
            Button(t("关闭", "Close"), role: .cancel) {}
        }
    }

    private func reload() async {
        defer { loading = false }
        do {
            let segments = try await ToolboxRouteLibrary.archive.track(activity.id)
            sampleCount = segments.reduce(0) { $0 + $1.count }
            lines = segments.map { points in
                let step = max(1, points.count / 3_000)
                let coordinates = stride(from: 0, to: points.count, by: step).map {
                    CLLocationCoordinate2D(latitude: points[$0].latitude, longitude: points[$0].longitude)
                }
                return MKPolyline(coordinates: coordinates, count: coordinates.count)
            }
            let bounds = lines.reduce(MKMapRect.null) { $0.union($1.boundingMapRect) }
            if !bounds.isNull {
                camera = .rect(bounds.insetBy(dx: -max(bounds.width * 0.16, 250), dy: -max(bounds.height * 0.16, 250)))
            }
        } catch { failed = true }
    }

    private func t(_ zh: String, _ en: String) -> String { navigationText(zh, en, locale) }
}
#endif
