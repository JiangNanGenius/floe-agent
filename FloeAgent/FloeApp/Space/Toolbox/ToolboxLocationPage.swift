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
    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }

    var body: some View {
        ToolboxLocationWorkbench(fix: showingSpeed ? nil : location.toolboxFix, phase: phase, precise: location.foregroundPrecise, places: saved.places,
            start: start, pause: pause, refresh: refresh,
            savePlace: { try await saved.save($0, $1) }, removePlace: { try await saved.remove($0) },
            saveNote: saveNote)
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
                ToolboxSpeedometer(location: location, requested: $requested)
            }
            .task { await saved.load() }
            .onAppear { pageVisible = true; reconcilePage() }
            .onChange(of: scenePhase) { _, _ in reconcilePage() }
            .onChange(of: showingSpeed) { _, _ in reconcilePage() }
            .onDisappear {
                pageVisible = false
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

@MainActor
private struct ToolboxSpeedometer: View {
    @ObservedObject var location: LocationServicesCenter
    @Binding var requested: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var owner = UUID()
    @State private var visible = false
    @State private var unit: ToolboxSpeedUnit = .metric

    private func t(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zh : en
    }

    private var running: Bool {
        guard requested else { return false }
        switch location.foregroundState {
        case .active, .locating, .waitingForPermission: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { bounds in
                let wide = bounds.size.width >= 620 && bounds.size.width > bounds.size.height * 1.2
                    && !typeSize.isAccessibilitySize
                let layout = wide ? AnyLayout(HStackLayout(spacing: 32)) : AnyLayout(VStackLayout(spacing: 8))
                let margin: CGFloat = wide ? 28 : 16
                let available = max(1, bounds.size.width - 2 * margin - (wide ? 248 : 0))
                let diameter = min(available, min(620, max(232, bounds.size.height * (wide ? 1.03 : 0.68))))
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        let reading = ToolboxSpeedReading(
                            fix: location.toolboxFix,
                            live: visible && requested && scenePhase == .active && location.foregroundState == .active,
                            precise: location.foregroundPrecise, unit: unit, now: tick.date
                        )
                        layout {
                            ToolboxSpeedDial(reading: reading, unit: unit, title: t("当前速度", "Current speed"))
                                .frame(width: diameter, height: diameter * 0.88)
                            controls(reading).frame(maxWidth: wide ? 216 : 390)
                        }
                        .frame(maxWidth: .infinity, minHeight: max(0, bounds.size.height - 24))
                        .padding(.vertical, 12)
                        .padding(.horizontal, margin)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(RadialGradient(colors: [Color(red: 0.045, green: 0.14, blue: 0.18), .black],
                                       center: .center, startRadius: 0, endRadius: 610).ignoresSafeArea())
            .navigationTitle(t("速度表", "Speedometer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("完成", "Done")) { dismiss() }.accessibilityIdentifier("toolbox.speed.done")
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { visible = true; reconcile() }
        .onChange(of: scenePhase) { _, _ in reconcile() }
        .onDisappear { visible = false; location.endForegroundObservation(owner: owner) }
    }

    private func reconcile() {
        if visible && requested && scenePhase == .active {
            location.beginForegroundObservation(owner: owner)
        } else {
            location.endForegroundObservation(owner: owner)
        }
    }

    private func status(_ reading: ToolboxSpeedReading) -> String {
        guard requested else { return t("定位已暂停", "Location paused") }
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
            return t("水平精度 ±\(value)", "Horizontal accuracy ±\(value)")
        default: return t("正在定位…", "Locating…")
        }
    }

    private func distanceText(_ value: Double?) -> String {
        guard let value else { return "—" }
        let number = value.formatted(.number.precision(.fractionLength(0...1)))
        return number + (unit == .imperial ? " ft" : " m")
    }

    private func instrument(_ title: String, value: String, detail: String, id: String) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(verbatim: value).font(.title3.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.58)
            Text(verbatim: detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func instruments(_ reading: ToolboxSpeedReading) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(spacing: 10))
        let compass = locale.language.languageCode?.identifier == "zh"
            ? ["北", "东北", "东", "东南", "南", "西南", "西", "西北"]
            : ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let vertical = reading.verticalAccuracy.map { "±" + distanceText($0) } ?? "—"
        return layout {
            instrument(t("海拔", "Altitude"), value: distanceText(reading.altitude),
                       detail: vertical, id: "toolbox.speed.altitude")
                .accessibilityHint(t("正负值为垂直精度", "The plus or minus value is vertical accuracy"))
            instrument(t("行进方向", "Course"), value: reading.courseDegrees.map { "\($0)°" } ?? "—",
                       detail: reading.compassIndex.map { compass[$0] } ?? "—", id: "toolbox.speed.course")
        }
    }

    private func controls(_ reading: ToolboxSpeedReading) -> some View {
        VStack(spacing: 14) {
            instruments(reading)
            Label(status(reading), systemImage: reading.speed == nil ? "location.slash" : "location.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(reading.speed == nil ? Color.secondary : Color.mint)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("toolbox.speed.status")
            Picker(t("速度单位", "Speed unit"), selection: $unit) {
                ForEach(ToolboxSpeedUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("toolbox.speed.unit")
            Button {
                guard visible && scenePhase == .active else { return }
                if requested && !running {
                    location.beginForegroundObservation(owner: owner)
                } else {
                    requested.toggle()
                    reconcile()
                }
            } label: {
                Label(running ? t("暂停定位", "Pause location") :
                        (requested ? t("重试", "Retry") : t("开始定位", "Start location")),
                      systemImage: running ? "pause.fill" : "location.fill")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .tint(.mint)
            .accessibilityIdentifier("toolbox.speed.toggle")
            if requested && !running {
                Button(t("停止定位", "Stop location")) {
                    requested = false
                    reconcile()
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("toolbox.speed.stop")
            }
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
