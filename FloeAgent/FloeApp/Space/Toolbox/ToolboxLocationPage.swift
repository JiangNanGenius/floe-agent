// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeNotes
import FloeToolboxUtilities
import FloeToolboxWorkbenches

@MainActor
final class ToolboxSavedPlacesCenter: ObservableObject {
    static let shared = ToolboxSavedPlacesCenter()
    @Published private(set) var places: [ToolboxSavedLocation] = []
    @Published private(set) var loadFailed = false
    private let archive: Result<ToolboxLocationArchive, any Error>
    private init() {
        archive = Result {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
            return ToolboxLocationArchive(url: root.appendingPathComponent("FloeAgent/Toolbox/locations.json"))
        }
    }
    func load() async {
        do { places = try await archive.get().load(); loadFailed = false }
        catch { loadFailed = true }
    }
    func save(_ name: String, _ fix: ToolboxLocationFix) async throws {
        places = try await archive.get().save(name: name, fix: fix); loadFailed = false
    }
    func remove(_ id: UUID) async throws {
        places = try await archive.get().remove(id: id); loadFailed = false
    }
}

struct ToolboxLocationPage: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.openToolboxNavigation) private var openNavigation
    @ObservedObject private var location = LocationServicesCenter.shared
    @ObservedObject private var saved = ToolboxSavedPlacesCenter.shared
    @State private var owner = UUID()
    @State private var requested = false
    @State private var showingSpeed = false
    @State private var pageVisible = false
    @State private var skyVisible = false
    @State private var skyOwner = UUID()
    @State private var skyWindow = SpeedCompassWindow()
    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }

    var body: some View {
        ToolboxLocationWorkbench(fix: showingSpeed ? nil : location.toolboxFix, phase: phase, precise: location.foregroundPrecise, places: saved.places,
            start: start, pause: pause, refresh: refresh,
            savePlace: { try await saved.save($0, $1) }, removePlace: { try await saved.remove($0) },
            skyVisibility: { skyVisible = $0 }, skyCompass: skyHeading, saveNote: saveNote)
            .background { SpeedWindowProbe(reference: skyWindow).frame(width: 0, height: 0) }
            .onChange(of: skyVisible && requested && pageVisible && scenePhase == .active && !showingSpeed) { _, active in
                if active { location.beginForegroundObservation(owner: skyOwner, includeCompass: true) }
                else { location.endForegroundObservation(owner: skyOwner) }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(t("速度表", "Speedometer"), systemImage: "speedometer") { showingSpeed = true }
                        .accessibilityIdentifier("toolbox.location.speedometer")
                    Button(t("路线导航", "Directions"), systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                           action: openNavigation)
                    .accessibilityIdentifier("toolbox.location.directions")
                }
            }
            .fullScreenCover(isPresented: $showingSpeed) {
                ToolboxSpeedometer(location: location, pageRequested: $requested)
            }
            .task { await saved.load() }
            .onAppear { pageVisible = true; reconcilePage() }
            .onChange(of: scenePhase) { _, _ in reconcilePage() }
            .onChange(of: showingSpeed) { _, _ in reconcilePage() }
            .onDisappear {
                pageVisible = false
                location.endForegroundObservation(owner: skyOwner)
                location.endForegroundObservation(owner: owner)
            }
            .safeAreaInset(edge: .bottom) {
                if saved.loadFailed {
                    HStack {
                        Label(t("地点记录未能读取", "Saved places could not be loaded"), systemImage: "exclamationmark.circle")
                        Spacer()
                        Button(t("重试", "Retry")) { Task { await saved.load() } }
                    }.font(.subheadline).padding().background(.bar)
                }
            }
    }

    private func skyHeading(_ time: Date) -> (degrees: Int, accuracy: Int)? {
        guard pageVisible, skyVisible, requested, scenePhase == .active,
              let reading = ToolboxCompassReading(location.foregroundHeading, edge: skyWindow.topEdge,
                  allowTrueNorth: location.foregroundPrecise, now: time),
              reading.trueNorth, reading.accuracy <= 15 else { return nil }
        return (reading.degrees, reading.accuracy)
    }

    private func reconcilePage() {
        guard pageVisible, !showingSpeed, scenePhase == .active else {
            location.endForegroundObservation(owner: owner)
            return
        }
        if requested { location.beginForegroundObservation(owner: owner) }
        else { location.refreshAuthorizationStatus() }
    }

    private var phase: ToolboxLocationPhase {
        if !requested { return location.foregroundLocation == nil ? .idle : .paused }
        return switch location.foregroundState {
        case .idle: .idle
        case .waitingForPermission: .permission
        case .locating: .locating
        case .active: .live
        case .paused: .paused
        case .denied: .denied
        case .servicesDisabled: .disabled
        case .unavailable: .unavailable
        }
    }
    private func start() {
        requested = true
        guard scenePhase == .active else { return }
        location.beginForegroundObservation(owner: owner)
    }
    private func pause() { requested = false; location.endForegroundObservation(owner: owner) }
    private func refresh() {
        requested = true
        guard scenePhase == .active else { return }
        location.refreshForegroundObservation(owner: owner)
    }

    private func saveNote(_ fix: ToolboxLocationFix) async throws {
        let title = t("定位记录", "Location record") + " " + fix.timestamp.formatted(date: .abbreviated, time: .shortened)
        let unknown = t("暂无数据", "Unavailable")
        let altitude = fix.altitude.map { $0.formatted(.number.precision(.fractionLength(1))) + " m" } ?? unknown
        let speed = fix.speed.map { ($0 * 3.6).formatted(.number.precision(.fractionLength(1))) + " km/h" } ?? unknown
        let text = """
        # \(title)

        \(t("坐标", "Coordinates")): \(fix.coordinateText)
        \(t("水平精度", "Horizontal accuracy")): \(fix.horizontalAccuracy.formatted()) m
        \(t("海拔", "Altitude")): \(altitude)
        \(t("速度", "Speed")): \(speed)
        \(t("采样时间", "Sample time")): \(fix.timestamp.ISO8601Format())

        \(fix.mapsURL?.absoluteString ?? "")
        """
        try await ToolboxNotesExport.save(title: title, text: text)
    }
}

private extension LocationServicesCenter {
    var toolboxFix: ToolboxLocationFix? {
        foregroundLocation.map {
            .init(latitude: $0.latitude, longitude: $0.longitude, horizontalAccuracy: $0.accuracy,
                  timestamp: $0.timestamp, altitude: $0.altitude, verticalAccuracy: $0.verticalAccuracy,
                  speed: $0.speed, course: $0.course)
        }
    }
}

// The meter reads the existing foreground stream. A missing sample never means 0.
enum ToolboxSpeedUnit: String, CaseIterable {
    case metric = "km/h", imperial = "mph", metres = "m/s"

    var scale: Double {
        switch self {
        case .metric: 200
        case .imperial: 120
        case .metres: 60
        }
    }

    func distance(metres: Double?) -> Double? {
        guard let metres else { return nil }
        let scaled = self == .imperial ? metres / 0.3048 : metres
        return scaled.isFinite ? scaled : nil
    }

    func value(metresPerSecond speed: Double) -> Double? {
        let multiplier: Double = switch self {
        case .metric: 3.6
        case .imperial: 3600.0 / 1609.344
        case .metres: 1
        }
        let value = speed * multiplier
        return value.isFinite && value >= 0 ? value : nil
    }
}

struct ToolboxSpeedReading {
    let speed: Double?
    let accuracy: Double?
    let altitude: Double?
    let verticalAccuracy: Double?
    let courseDegrees: Int?
    let ceiling: Double

    var dialFraction: Double { min(1, (speed ?? 0) / ceiling) }

    var compassIndex: Int? {
        courseDegrees.map { (($0 + 22) / 45) % 8 }
    }

    init(fix: ToolboxLocationFix?, live: Bool, precise: Bool, unit: ToolboxSpeedUnit, now: Date) {
        let current = live && fix?.isFresh(at: now, maximumAge: 5) == true ? fix : nil
        accuracy = unit.distance(metres: current?.horizontalAccuracy)
        altitude = precise ? unit.distance(metres: current?.altitude) : nil
        verticalAccuracy = altitude == nil ? nil : unit.distance(metres: current?.verticalAccuracy)
        if precise, let current, let speed = current.speed, speed >= 0.5, let course = current.course {
            courseDegrees = Int(course.rounded()) % 360
        } else {
            courseDegrees = nil
        }
        let value = precise ? current?.speed.flatMap { unit.value(metresPerSecond: $0) } : nil
        speed = value
        // Keep the dial stationary at the end stop. The number remains uncapped.
        ceiling = unit.scale
    }
}

/// Accumulate consecutive GPS speed samples, not straight lines between coordinates.
/// Distance, time and mean all use the same intervals, including measured stops.
struct ToolboxSpeedTrip {
    private(set) var metres = 0.0
    private(set) var seconds = 0.0
    private(set) var peak: Double?
    private var start: Date?
    private var previous: (time: Date, speed: Double)?
    var average: Double? { seconds > 0 ? metres / seconds : nil }

    mutating func resume(at time: Date) {
        start = time
        previous = nil
    }

    mutating func pause() {
        start = nil
        previous = nil
    }

    func accepts(_ fix: ToolboxLocationFix?, at now: Date) -> Bool {
        guard let start, let fix else { return false }
        return fix.timestamp >= start && fix.isFresh(at: now, maximumAge: 5)
    }

    mutating func observe(_ fix: ToolboxLocationFix?, precise: Bool, at now: Date) {
        guard precise, let fix else { previous = nil; return }
        if let previous, fix.timestamp <= previous.time { return }
        guard accepts(fix, at: now), fix.horizontalAccuracy <= 50, let speed = fix.speed,
              (speed * 3.6).isFinite else { previous = nil; return }
        if let previous {
            let delta = fix.timestamp.timeIntervalSince(previous.time)
            if delta <= 5 {
                let distance = delta * (previous.speed + speed) / 2
                if (metres + distance).isFinite {
                    metres += distance
                    seconds += delta
                }
            }
        }
        previous = (fix.timestamp, speed)
        peak = max(peak ?? speed, speed)
    }

    func distance(in unit: ToolboxSpeedUnit) -> Double {
        metres / (unit == .imperial ? 1609.344 : 1000)
    }

    var elapsed: String {
        let total = Int(min(seconds, Double(Int32.max)))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

struct ToolboxCompassReading {
    enum TopEdge: Double { case top = 0, right = 90, bottom = 180, left = 270 }
    let degrees: Int
    let trueNorth: Bool
    let accuracy: Int

    init?(_ sample: ForegroundHeading?, edge: TopEdge?, allowTrueNorth: Bool, now: Date) {
        guard let sample, let edge, (0...180).contains(sample.accuracy),
              (-1...5).contains(now.timeIntervalSince(sample.timestamp)) else { return nil }
        trueNorth = allowTrueNorth && (0..<360).contains(sample.trueNorth)
        let raw = trueNorth ? sample.trueNorth : sample.magnetic
        guard (0..<360).contains(raw) else { return nil }
        degrees = Int((raw + edge.rawValue).rounded()) % 360
        accuracy = Int(sample.accuracy.rounded(.up))
    }

    static func cardinal(_ degrees: Int, chinese: Bool) -> String {
        let names = chinese ? ["北", "东北", "东", "东南", "南", "西南", "西", "西北"]
                            : ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return names[((degrees + 22) / 45) % 8]
    }
}

/// Use the cover's safe content size before allocating any navigation or controls.
/// The same phone can have a different usable width on each side of a rotation.
struct SpeedDashboardPlan {
    static func usesDrivingLayout(_ size: CGSize) -> Bool {
        size.width >= 480 && size.height <= 500 && size.width > size.height * 1.15
    }

    // Unit menu, primary action, optional stop, reset and close, with four gaps.
    static let minimumControlsWidth: CGFloat = 52 + 60 + 3 * 44 + 4 * 8
    let statusInPanel: Bool
    let split: Bool
    let tight: Bool
    let spacious: Bool
    let gap: CGFloat
    let inset: CGFloat
    let height: CGFloat
    let dialWidth: CGFloat
    let panelWidth: CGFloat
    let columns: Int
    let compassDiameter: CGFloat
    let stackedCompass: Bool
    let inlineCourse: Bool

    init(size: CGSize, textScale: CGFloat, accessible: Bool, driving: Bool = false) {
        let scale = max(1, textScale)
        let width = max(0, size.width)
        tight = driving || (size.height < 380 && !accessible)
        spacious = size.height >= 580 && width >= 900 && !accessible
        gap = tight ? 8 : spacious ? 22 : 12
        inset = tight ? 10 : spacious ? 22 : 14
        height = max(0, size.height - gap * 2)
        let content = max(0, width - inset * 2)
        let sideBySide = (width >= 750 && width >= size.height) || (width >= 500 && width > size.height * 1.25)
        split = driving || (sideBySide && (!accessible || width >= 720))
        if driving {
            // Keep a full-height instrument alongside a usable control row, including
            // on display-zoom phones. A short window should not waste space on the dial's sides.
            let available = max(0, content - gap - Self.minimumControlsWidth - 16)
            dialWidth = min(available, content * 0.47, height / 0.88)
            panelWidth = max(0, content - dialWidth - gap)
        } else if split {
            let dial = min(content * 0.5, max(content * 0.36, height / 0.88))
            dialWidth = min(740, dial)
            panelWidth = min(720, content - dialWidth - gap)
        } else {
            dialWidth = min(720, content)
            panelWidth = dialWidth
        }
        let inner = max(0, panelWidth - 2 * inset)
        statusInPanel = driving && (accessible || scale > 1.2 || height < 260 || dialWidth < 230)
        let cellWidth: CGFloat = (tight ? 109 : spacious ? 180 : 125) * scale
        columns = max(1, min(tight ? 3 : 2, Int((inner + gap) / (cellWidth + gap))))
        stackedCompass = inner < 226 * scale
        inlineCourse = tight && inner >= 323 * scale
        compassDiameter = min(inner, tight ? 72 : spacious ? 196 : min(160, max(98, inner * 0.34)))
    }

    // Give spare height to the gauge after measuring the actual localized text and data.
    // Keep a legible minimum, then allow scrolling instead of clipping readings.
    func gaugeWidth(remainingHeight: CGFloat) -> CGFloat {
        min(dialWidth, max(tight ? 150 : 212, remainingHeight / 0.88))
    }

    func fixedGaugeWidth(remainingHeight: CGFloat) -> CGFloat {
        min(dialWidth, max(0, remainingHeight) / 0.88)
    }
}

private struct SpeedDialColumn: Layout {
    let plan: SpeedDashboardPlan

    private func measure(_ views: Subviews) -> (dial: CGFloat, height: CGFloat, details: [CGSize]) {
        let details = views.dropFirst().map { $0.sizeThatFits(.init(width: plan.dialWidth, height: nil)) }
        let occupied = details.reduce(CGFloat.zero) { $0 + $1.height + plan.gap }
        let dial = plan.gaugeWidth(remainingHeight: plan.height - occupied)
        return (dial, dial * 0.88 + occupied, details)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: plan.dialWidth, height: max(plan.height, measure(subviews).height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let gauge = subviews.first else { return }
        let layout = measure(subviews)
        var y = bounds.midY - layout.height / 2
        gauge.place(at: CGPoint(x: bounds.midX, y: y), anchor: .top,
                    proposal: .init(width: layout.dial, height: layout.dial * 0.88))
        y += layout.dial * 0.88
        for (view, size) in zip(subviews.dropFirst(), layout.details) {
            y += plan.gap
            view.place(at: CGPoint(x: bounds.midX, y: y), anchor: .top,
                       proposal: .init(width: plan.dialWidth, height: size.height))
            y += size.height
        }
    }
}

@MainActor
private struct ToolboxSpeedometer: View {
    @ObservedObject var location: LocationServicesCenter
    @Binding var pageRequested: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var owner = UUID()
    @State private var visible = false
    @State private var requested = false
    @State private var trip = ToolboxSpeedTrip()
    @State private var unit: ToolboxSpeedUnit = .metric
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
    @State private var confirmingReset = false

    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }
    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var observing: Bool { visible && requested && scenePhase == .active }
    private var running: Bool {
        guard requested else { return false }
        switch location.foregroundState {
        case .active, .locating, .waitingForPermission: return true
        default: return false
        }
    }

    private func reading(at time: Date) -> ToolboxSpeedReading {
        let fix = location.toolboxFix
        let live = observing && location.foregroundState == .active && trip.accepts(fix, at: time)
        return ToolboxSpeedReading(fix: fix, live: live, precise: location.foregroundPrecise,
                                   unit: unit, now: time)
    }

    private var standardDashboard: some View {
        NavigationStack {
            VStack(spacing: 0) {
                GeometryReader { bounds in
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        dashboard(reading(at: tick.date), size: bounds.size)
                    }
                }
                controls
            }
            .background(backdrop)
            .navigationTitle(t("速度表", "Speedometer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("完成", "Done")) { dismiss() }.accessibilityIdentifier("toolbox.speed.done")
                }
            }
        }
    }

    private var backdrop: some View {
        RadialGradient(colors: [Color(red: 0.045, green: 0.14, blue: 0.18), .black],
                       center: .center, startRadius: 0, endRadius: 610).ignoresSafeArea()
    }

    var body: some View {
        // Rotate just the content. The trip, reset confirmation and location owner
        // belong to the cover and must survive both layout changes and resizing.
        GeometryReader { viewport in
            if SpeedDashboardPlan.usesDrivingLayout(viewport.size) {
                let plan = SpeedDashboardPlan(size: viewport.size, textScale: textScale,
                                              accessible: typeSize.isAccessibilitySize, driving: true)
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    drivingDashboard(reading(at: tick.date), plan: plan)
                }
                .frame(width: viewport.size.width, height: viewport.size.height)
                .background(backdrop)
            } else {
                standardDashboard
            }
        }
        .confirmationDialog(t("重置本次行程？", "Reset this trip?"), isPresented: $confirmingReset,
                            titleVisibility: .visible) {
            Button(t("重置行程", "Reset trip"), role: .destructive) {
                trip = ToolboxSpeedTrip()
                if observing { trip.resume(at: .now) }
            }
            Button(t("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(t("清零里程、用时和速度统计，不影响导航。", "Clears distance, time and speed statistics. Navigation continues unchanged."))
        }
        .preferredColorScheme(.dark)
        .onAppear {
            visible = true
            requested = pageRequested
            reconcile()
        }
        .onChange(of: scenePhase) { _, _ in reconcile() }
        .onChange(of: location.foregroundLocation) { _, _ in
            guard observing, location.foregroundState == .active else { return }
            trip.observe(location.toolboxFix, precise: location.foregroundPrecise, at: .now)
        }
        .onChange(of: location.foregroundState) { _, state in
            if observing && state != .active { trip.resume(at: .now) }
        }
        .onChange(of: location.foregroundPrecise) { _, precise in
            if observing && !precise { trip.resume(at: .now) }
        }
        .onDisappear { visible = false; reconcile() }
    }

    private func reconcile() {
        if observing {
            trip.resume(at: .now)
            location.beginForegroundObservation(owner: owner, includeCompass: true)
        } else {
            trip.pause()
            location.endForegroundObservation(owner: owner)
        }
    }

    private func pause() {
        requested = false
        pageRequested = false
        reconcile()
    }

    private func status(_ reading: ToolboxSpeedReading) -> String {
        guard requested else {
            return trip.peak == nil ? t("开始后显示实时速度", "Start to see live speed") : t("行程已暂停", "Trip paused")
        }
        switch location.foregroundState {
        case .denied: return t("请在系统设置中允许定位", "Allow location access in Settings")
        case .servicesDisabled: return t("系统定位服务已关闭", "Location Services are off")
        case .unavailable: return t("定位暂不可用", "Location unavailable")
        case .waitingForPermission: return t("等待定位授权", "Waiting for permission")
        case .active:
            guard let accuracy = reading.accuracy else { return t("等候新的定位数据", "Waiting for a fresh fix") }
            guard location.foregroundPrecise else { return t("请开启精确位置", "Turn on Precise Location") }
            guard reading.speed != nil else { return t("暂无速度读数", "Speed unavailable") }
            let value = distanceText(accuracy)
            if (location.toolboxFix?.horizontalAccuracy ?? 0) > 50 {
                return t("定位误差 ±\(value)，暂不计入行程", "Accuracy ±\(value) · Not counted toward trip")
            }
            return t("水平精度 ±\(value)", "Horizontal accuracy ±\(value)")
        default: return t("正在定位…", "Locating…")
        }
    }

    private func distanceText(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.number.precision(.fractionLength(0...1))) + (unit == .imperial ? " ft" : " m")
    }

    private func speedText(_ speed: Double?) -> String {
        guard let speed, let converted = unit.value(metresPerSecond: speed) else { return "—" }
        return converted.formatted(.number.precision(.fractionLength(1))) + " " + unit.rawValue
    }

    private func instrument(_ title: String, _ value: String, id: String, plan: SpeedDashboardPlan) -> some View {
        VStack(alignment: .leading, spacing: plan.tight ? 2 : 4) {
            Text(title).font(plan.tight ? .caption : .subheadline).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font((plan.tight ? Font.headline : plan.spacious ? .title : .title3).weight(.semibold))
                .monospacedDigit().minimumScaleFactor(0.76)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("toolbox.speed." + id)
    }

    private func instruments(_ reading: ToolboxSpeedReading, plan: SpeedDashboardPlan) -> some View {
        let number = trip.distance(in: unit).formatted(.number.precision(.fractionLength(2)))
        let columns = Array(repeating: GridItem(.flexible(), spacing: plan.gap, alignment: .leading), count: plan.columns)
        return VStack(spacing: plan.gap) {
            VStack(spacing: plan.gap) {
                ToolboxSpeedCompass(location: location, active: observing && running,
                                    preciseFix: location.foregroundPrecise && reading.accuracy != nil,
                                    course: reading.courseDegrees, chinese: chinese, plan: plan)
                Divider()
                LazyVGrid(columns: columns, spacing: plan.gap) {
                    instrument(t("行程里程", "Trip distance"), number + (unit == .imperial ? " mi" : " km"),
                               id: "distance", plan: plan)
                    instrument(t("计入时长", "Tracked time"), trip.elapsed, id: "elapsed", plan: plan)
                    instrument(t("平均速度", "Average speed"), speedText(trip.average), id: "average", plan: plan)
                    instrument(t("最高速度", "Top speed"), speedText(trip.peak), id: "peak", plan: plan)
                    instrument(t("海拔", "Altitude"), distanceText(reading.altitude), id: "altitude", plan: plan)
                    instrument(t("垂直精度", "Vertical accuracy"),
                               reading.verticalAccuracy.map { "±" + distanceText($0) } ?? "—",
                               id: "verticalAccuracy", plan: plan)
                }
            }
            .padding(plan.inset)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 22))
            Text(t("里程和均速按连续有效的 GPS 速度估算，退出速度表后清零。",
                   "Distance and average use continuous GPS speed readings. Closing the speedometer clears this trip."))
                .font(plan.tight ? .caption : .footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: plan.panelWidth)
    }

    private func fixStatus(_ reading: ToolboxSpeedReading, plan: SpeedDashboardPlan) -> some View {
        Label(status(reading), systemImage: reading.speed == nil ? "location.slash" : "location.fill")
            .font((plan.tight ? Font.footnote : .subheadline).weight(.medium))
            .foregroundStyle(reading.speed == nil ? Color.secondary : Color.mint)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("toolbox.speed.status")
    }

    private func drivingDashboard(_ reading: ToolboxSpeedReading, plan: SpeedDashboardPlan) -> some View {
        HStack(spacing: plan.gap) {
            VStack(spacing: plan.gap) {
                GeometryReader { space in
                    let width = plan.fixedGaugeWidth(remainingHeight: space.size.height)
                    ToolboxSpeedDial(reading: reading, unit: unit, title: t("当前速度", "Current speed"))
                        .frame(width: width, height: width * 0.88)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !plan.statusInPanel { fixStatus(reading, plan: plan) }
            }
            .frame(width: plan.dialWidth)
            VStack(spacing: plan.gap) {
                ScrollView {
                    VStack(spacing: plan.gap) {
                        if plan.statusInPanel { fixStatus(reading, plan: plan) }
                        instruments(reading, plan: plan)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        controlRow(segmented: false, closing: true)
                        controlRow(segmented: false, compact: true, closing: true)
                    }
                    controlRow(segmented: false, compact: true, iconsOnly: true, closing: true)
                }
                .frame(maxWidth: .infinity)
            }
            .frame(width: plan.panelWidth)
        }
        .frame(height: plan.height)
    }

    private func dashboard(_ reading: ToolboxSpeedReading, size: CGSize) -> some View {
        let plan = SpeedDashboardPlan(size: size, textScale: textScale, accessible: typeSize.isAccessibilitySize)
        return HStack(spacing: plan.gap) {
            ScrollView {
                SpeedDialColumn(plan: plan) {
                    ToolboxSpeedDial(reading: reading, unit: unit, title: t("当前速度", "Current speed"))
                    fixStatus(reading, plan: plan)
                    if !plan.split { instruments(reading, plan: plan) }
                }
            }
            .frame(width: plan.dialWidth)
            if plan.split {
                // Scrolling the details never moves the gauge out of view in landscape.
                ScrollView {
                    instruments(reading, plan: plan)
                        .frame(minHeight: plan.height)
                }
                .frame(width: plan.panelWidth)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unitOptions: some View {
        Picker(t("速度单位", "Speed unit"), selection: $unit) {
            ForEach(ToolboxSpeedUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize { controlRow(segmented: true) }
            controlRow(segmented: false)
            controlRow(segmented: false, compact: true)
            controlRow(segmented: false, compact: true, iconsOnly: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func controlRow(segmented: Bool, compact: Bool = false, iconsOnly: Bool = false,
                            closing: Bool = false) -> some View {
        let start = trip.peak == nil ? t("开始行程", "Start trip") : t("继续", "Resume")
        let action = running ? t("暂停", "Pause") : (requested ? t("重试", "Retry") : start)
        return HStack(spacing: segmented ? 20 : 8) {
            if segmented {
                unitOptions.pickerStyle(.segmented).frame(width: 226)
                    .accessibilityIdentifier("toolbox.speed.unit")
            } else {
                Menu { unitOptions } label: {
                    HStack(spacing: 4) {
                        Text(unit.rawValue).font(.system(size: 17, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .bold))
                    }
                    .frame(minWidth: 52, minHeight: 44)
                }
                .accessibilityLabel(t("速度单位", "Speed unit")).accessibilityValue(unit.rawValue)
                .accessibilityIdentifier("toolbox.speed.unit")
            }
            Button {
                guard visible && scenePhase == .active else { return }
                if running { pause() }
                else { requested = true; reconcile() }
            } label: {
                controlLabel(action, icon: running ? "pause.fill" : (requested ? "arrow.clockwise" : "play.fill"), compact: iconsOnly)
                    .padding(.horizontal, compact ? 8 : 18)
                    .foregroundStyle(.black).background(.mint, in: Capsule())
            }
            .accessibilityIdentifier("toolbox.speed.toggle")
            if requested && !running {
                Button { pause() } label: {
                    controlLabel(t("停止定位", "Stop location"), icon: "stop.fill", compact: compact)
                }
                .accessibilityIdentifier("toolbox.speed.stop")
            }
            Button { confirmingReset = true } label: {
                controlLabel(t("重置", "Reset"), icon: "arrow.counterclockwise", compact: compact)
            }
            .disabled(trip.peak == nil)
            .accessibilityIdentifier("toolbox.speed.reset")
            if closing {
                Button { dismiss() } label: {
                    controlLabel(t("完成", "Done"), icon: "xmark", compact: true)
                        .background(.white.opacity(0.12), in: Circle())
                }
                .accessibilityIdentifier("toolbox.speed.done")
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func controlLabel(_ text: String, icon: String, compact: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 18, weight: .semibold))
            if !compact { Text(text).font(.headline) }
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// Read this window's top edge, never another active iPad scene or the device's last gravity event.
@MainActor
private final class SpeedCompassWindow {
    weak var probe: UIView?
    var topEdge: ToolboxCompassReading.TopEdge? {
        guard let orientation = probe?.window?.windowScene?.effectiveGeometry.interfaceOrientation else { return nil }
        switch orientation {
        case .portrait: return .top
        case .portraitUpsideDown: return .bottom
        case .landscapeLeft: return .left
        case .landscapeRight: return .right
        default: return nil
        }
    }
}

private struct SpeedWindowProbe: UIViewRepresentable {
    let reference: SpeedCompassWindow
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        reference.probe = view
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

@MainActor
private struct ToolboxSpeedCompass: View {
    let location: LocationServicesCenter
    let active: Bool
    let preciseFix: Bool
    let course: Int?
    let chinese: Bool
    let plan: SpeedDashboardPlan
    @State private var window = SpeedCompassWindow()

    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.15, paused: !active)) { tick in
            let sample = active ? location.foregroundHeading : nil
            let reading = ToolboxCompassReading(sample, edge: window.topEdge, allowTrueNorth: preciseFix, now: tick.date)
            let outer = plan.stackedCompass ? AnyLayout(VStackLayout(spacing: plan.gap)) : AnyLayout(HStackLayout(spacing: plan.gap))
            let labels = plan.inlineCourse ? AnyLayout(HStackLayout(alignment: .top, spacing: plan.gap))
                                           : AnyLayout(VStackLayout(alignment: .leading, spacing: plan.tight ? 4 : 10))
            outer {
                ring(reading?.degrees)
                    .frame(width: plan.compassDiameter, height: plan.compassDiameter)
                    .accessibilityHidden(true)
                labels {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t("屏幕朝向", "Screen heading")).font(plan.tight ? .caption : .subheadline).foregroundStyle(.secondary)
                        Text(direction(reading?.degrees)).font(plan.spacious ? .largeTitle.bold() : .title2.bold())
                            .foregroundStyle(.mint).monospacedDigit()
                        Text(reference(reading)).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("toolbox.speed.compass")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t("GPS 行进方向", "GPS course")).font(plan.tight ? .caption : .subheadline).foregroundStyle(.secondary)
                        Text(direction(course)).font(plan.spacious ? .title2.bold() : .headline).monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("toolbox.speed.course")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(SpeedWindowProbe(reference: window))
    }

    private func reference(_ reading: ToolboxCompassReading?) -> String {
        guard active else { return t("指南针已暂停", "Compass paused") }
        if location.compassUnavailable { return t("指南针不可用", "Compass unavailable") }
        guard let reading else { return t("等待有效朝向", "Waiting for heading") }
        return (reading.trueNorth ? t("真北", "True north") : t("磁北", "Magnetic north")) + " ±\(reading.accuracy)°"
    }

    private func direction(_ degrees: Int?) -> String {
        guard let degrees else { return "—" }
        return "\(degrees)° " + ToolboxCompassReading.cardinal(degrees, chinese: chinese)
    }

    private func ring(_ degrees: Int?) -> some View {
        Canvas { context, size in
            let r = min(size.width, size.height) * 0.48
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            func point(_ angle: Double, _ scale: CGFloat) -> CGPoint {
                let a = angle * .pi / 180
                return CGPoint(x: center.x + r * scale * sin(a), y: center.y - r * scale * cos(a))
            }
            let heading = Double(degrees ?? 0)
            for tick in 0..<36 {
                let angle = Double(tick * 10) - heading
                var path = Path()
                path.move(to: point(angle, 1))
                path.addLine(to: point(angle, tick.isMultiple(of: 9) ? 0.83 : 0.92))
                context.stroke(path, with: .color(.white.opacity(degrees == nil ? 0.18 : 0.55)), lineWidth: 1.5)
            }
            guard degrees != nil else { return }
            for index in 0..<4 {
                let code = ToolboxCompassReading.cardinal(index * 90, chinese: chinese)
                let label = Text(verbatim: code).font(.system(size: r * 0.24, weight: .bold))
                    .foregroundColor(index == 0 ? .red : .white)
                context.draw(label, at: point(Double(index * 90) - heading, 0.64))
            }
            var arrow = Path()
            arrow.move(to: point(0, 0.42))
            arrow.addLine(to: point(145, 0.34))
            arrow.addLine(to: point(180, 0.16))
            arrow.addLine(to: point(215, 0.34))
            arrow.closeSubpath()
            context.fill(arrow, with: .color(.mint))
        }
    }
}

private struct ToolboxSpeedDial: View {
    let reading: ToolboxSpeedReading
    let unit: ToolboxSpeedUnit
    let title: String

    var body: some View {
        let speed = reading.speed
        let number = speed.map { $0.formatted(.number.precision(.fractionLength($0 < 10 ? 1 : 0))) } ?? "—"
        GeometryReader { frame in
            let size = frame.size.width
            let ceiling = reading.ceiling
            let ratio = reading.dialFraction
            ZStack {
                Canvas { context, bounds in
                    let radius = bounds.width * 0.46
                    let center = CGPoint(x: bounds.width * 0.5, y: bounds.width * 0.5)
                    func point(_ position: Double, _ distance: CGFloat) -> CGPoint {
                        let angle = (140 + position * 260) * Double.pi / 180
                        return CGPoint(x: center.x + distance * CGFloat(cos(angle)),
                                       y: center.y + distance * CGFloat(sin(angle)))
                    }
                    func arc(_ fraction: Double) -> Path {
                        var path = Path()
                        path.addArc(center: center, radius: radius, startAngle: .degrees(140),
                                    endAngle: .degrees(140 + fraction * 260), clockwise: false)
                        return path
                    }
                    let stroke = StrokeStyle(lineWidth: radius * 0.045, lineCap: .round)
                    context.stroke(arc(1), with: .color(.white.opacity(0.14)), style: stroke)
                    if ratio > 0 {
                        context.stroke(arc(ratio), with: .linearGradient(Gradient(colors: [.cyan, .mint]),
                                                                       startPoint: point(0, radius),
                                                                       endPoint: point(1, radius)), style: stroke)
                    }
                    for index in 0...40 {
                        let step = Double(index) / 40
                        let major = index.isMultiple(of: 5)
                        var tick = Path()
                        tick.move(to: point(step, radius * 0.935))
                        tick.addLine(to: point(step, radius * (major ? 0.85 : 0.89)))
                        context.stroke(tick, with: .color(.white.opacity(major ? 0.9 : 0.34)),
                                       lineWidth: max(1, radius * (major ? 0.013 : 0.006)))
                        if major {
                            let mark = (ceiling * step).formatted(.number.precision(.fractionLength(0...1)))
                            let text = Text(verbatim: mark).font(.system(size: radius * 0.095, weight: .medium, design: .rounded))
                                .monospacedDigit().foregroundColor(.white.opacity(0.82))
                            context.draw(text, at: point(step, radius * 0.739))
                        }
                    }
                    if speed != nil {
                        let tip = point(ratio, radius)
                        let dot = CGRect(x: tip.x - radius * 0.051, y: tip.y - radius * 0.051,
                                         width: radius * 0.102, height: radius * 0.102)
                        context.fill(Path(ellipseIn: dot), with: .color(.mint))
                        context.fill(Path(ellipseIn: dot.insetBy(dx: radius * 0.021, dy: radius * 0.021)), with: .color(.black))
                    }
                }
                .accessibilityHidden(true)
                VStack(spacing: size * 0.012) {
                    Text(verbatim: number).font(.system(size: size * 0.235, weight: .semibold, design: .rounded))
                        .monospacedDigit().minimumScaleFactor(0.3).lineLimit(1)
                    Text(unit.rawValue).font(.system(size: size * 0.061, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                .frame(width: size * 0.55)
                .offset(y: size * 0.092)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(number + " " + unit.rawValue)
        .accessibilityIdentifier("toolbox.speed.value")
    }
}
#endif
