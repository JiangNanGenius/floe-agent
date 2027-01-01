// SPDX-License-Identifier: MPL-2.0
#if canImport(SwiftUI)
import SwiftUI
import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

nonisolated enum FloeHolidayEffects {
    static let enabledKey = "floe.holidayEffects.enabled"
    static let lastPlayedKey = "floe.holidayEffects.lastPlayedDay"
    static let quietIndex = 7

    static func allowsReplay(index: Int, reduced: Bool, animationsEnabled: Bool) -> Bool {
        (0..<25).contains(index) && index != quietIndex && !reduced && animationsEnabled
    }

    // Multiple windows may present Home together. Only the first appearance claims the day.
    @MainActor static func claim(_ day: Int, in defaults: UserDefaults) -> Bool {
        guard defaults.integer(forKey: lastPlayedKey) != day else { return false }
        defaults.set(day, forKey: lastPlayedKey)
        return true
    }
}

nonisolated struct FloeHolidayCalendar: Sendable {
    private let dates: [Int: Int]
    private let fixed: [Int: Int]
    let years: ClosedRange<Int>

    init?(dates: Data, fixed: Data) {
        guard let days = Self.parse(dates, digits: 8), let annual = Self.parse(fixed, digits: 4),
              let first = days.keys.min(), let last = days.keys.max(),
              Set(days.values) == Set(0..<25),
              first % 10000 == 101, last % 10000 == 1231 else { return nil }
        let years = (first / 10000)...(last / 10000)
        // A fixed day may be overridden by the winning movable holiday in the table.
        guard !annual.isEmpty, years.allSatisfy({ year in
            annual.keys.allSatisfy { days[year * 10000 + $0] != nil }
        }) else { return nil }
        self.dates = days
        self.fixed = annual
        self.years = years
    }

    private static func parse(_ bytes: Data, digits: Int) -> [Int: Int]? {
        guard bytes.count <= 128 * 1024, bytes.last == 10,
              let text = String(data: bytes.dropLast(), encoding: .utf8) else { return nil }
        var result = [Int: Int]()
        for row in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[0].utf8.count == digits,
                  fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let key = Int(fields[0]), let index = Int(fields[1]), (0..<25).contains(index),
                  result[key] == nil else { return nil }
            let year = digits == 8 ? key / 10000 : 2000
            let month = key / 100 % 100, day = key % 100
            let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
            let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard year > 0, (1...12).contains(month), (1...lengths[month - 1]).contains(day) else { return nil }
            result[key] = index
        }
        return result
    }

    func index(on day: Int) -> Int? {
        years.contains(day / 10000) ? dates[day] : fixed[day % 10000]
    }

    static func localDay(at date: Date, in zone: TimeZone) -> (key: Int, next: Date)? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
              (1...9999).contains(year), let interval = calendar.dateInterval(of: .day, for: date) else { return nil }
        return (year * 10000 + month * 100 + day, interval.end)
    }
}

nonisolated struct FloeHolidayAssets: Sendable {
    let calendar: FloeHolidayCalendar
    private let sheet: CGImage

    init?(bundle: Bundle) {
        func resource(_ name: String, _ ext: String) -> URL? {
            bundle.url(forResource: name, withExtension: ext, subdirectory: "FloeHolidays")
        }
        guard let days = resource("dates", "csv"), let fixed = resource("fixed", "csv"),
              let url = resource("ornaments", "png"),
              let table = try? Data(contentsOf: days), let annual = try? Data(contentsOf: fixed),
              let calendar = FloeHolidayCalendar(dates: table, fixed: annual),
              let image = FloeThemeImage.decode(url: url, width: 640, height: 640)
        else { return nil }
        self.calendar = calendar
        self.sheet = image
    }

    func ornament(_ index: Int) -> CGImage? {
        guard (0..<25).contains(index) else { return nil }
        return sheet.cropping(to: CGRect(x: index % 5 * 128, y: index / 5 * 128, width: 128, height: 128))
    }
}

#if DEBUG || FLOE_MAC_HOST_SMOKE
extension EnvironmentValues {
    @Entry var floeHolidayPreviewDate: Date? = nil
}
#endif

extension EnvironmentValues {
    @Entry var floeAmbientEffect = "none"
    @Entry var floeAmbientActive = false
    @Entry var floeHolidayTheme: FloeThemeStyle? = nil
    @Entry var floeHolidayReplay: (@MainActor @Sendable () -> Void)? = nil
    @Entry var floeHolidayStart: Date? = nil
    @Entry var floeHolidayDay = 0
    @Entry var floeHolidayCatalog: FloeThemeCatalog? = nil
    @Entry var floeThemeLibrary: FloeThemeLibrary? = nil
}

extension View {
    func floeHolidayHost(ready: Bool = true, library: FloeThemeLibrary = .shared) -> some View {
        modifier(FloeHolidayHost(ready: ready, library: library))
    }
}

private struct FloeHolidayHost: ViewModifier {
    @Environment(\.colorScheme) private var themeScheme
    let ready: Bool
    @AppStorage private var ambient: String
    @AppStorage(FloeHolidayEffects.enabledKey) private var automatic = true
    @AppStorage(FloeThemeLibrary.selectionKey) private var key = "floe"
    @AppStorage("floe.settings.reduceMotion") private var appReducesMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReducesMotion
    let library: FloeThemeLibrary

    init(ready: Bool, library: FloeThemeLibrary) {
        self.ready = ready
        self.library = library
        _ambient = AppStorage(wrappedValue: FloeThemeStyle.Ambient.automatic, FloeThemeStyle.Ambient.preferenceKey, store: library.defaults)
        _automatic = AppStorage(wrappedValue: true, FloeHolidayEffects.enabledKey, store: library.defaults)
        _key = AppStorage(wrappedValue: "floe", FloeThemeLibrary.selectionKey, store: library.defaults)
        _appReducesMotion = AppStorage(wrappedValue: false, "floe.settings.reduceMotion", store: library.defaults)
    }
    #if os(macOS)
    @Environment(\.appearsActive) private var windowActive
    @State private var applicationActive = false
    private var active: Bool { windowActive && applicationActive }
    #else
    @Environment(\.scenePhase) private var phase
    private var active: Bool { phase == .active }
    #endif
    #if DEBUG || FLOE_MAC_HOST_SMOKE
    @Environment(\.floeHolidayPreviewDate) private var preview
    #else
    private var preview: Date? { nil }
    #endif
    @State private var revision = 0
    @State private var day = 0
    @State private var catalog: FloeThemeCatalog?
    @State private var start: Date?
    @State private var previewPlayedDay: Int?

    private struct Schedule: Equatable {
        let active: Bool
        let preview: Date?
        let revision: Int
    }

    private struct Entry: Equatable {
        let day: Int
        let theme: String?
        let revision: Int
    }

    private var canAnimate: Bool {
        guard active, ready, !appReducesMotion, !systemReducesMotion else { return false }
        #if canImport(UIKit)
        return UIView.areAnimationsEnabled
        #else
        return true
        #endif
    }

    func body(content: Content) -> some View {
        let schedule = Schedule(active: active, preview: preview, revision: revision)
        let style = ready ? catalog?.resolve(day: day, automatic: automatic, key: key, installed: library.installed) : nil
        let effect = FloeThemeStyle.Ambient.resolve(ambient, style: style)
        let animate = canAnimate && style.map { $0.motion != .none } == true
        let entry = Entry(day: day, theme: animate ? style?.id : nil, revision: library.revision)
        let replay: @MainActor @Sendable () -> Void = { start = Date.now }
        content
            #if os(iOS)
            .tint(UIDevice.current.userInterfaceIdiom == .phone ? style?.accent(themeScheme) : nil)
            .environment(\.floePhoneControls, UIDevice.current.userInterfaceIdiom == .phone)
            #endif
            .environment(\.floeAmbientEffect, effect.rawValue)
            .environment(\.floeAmbientActive, canAnimate && day != 0 && effect != .none)
            .environment(\.floeThemeLibrary, library)
            .environment(\.floeHolidayTheme, style)
            .environment(\.floeHolidayDay, day)
            .environment(\.floeHolidayCatalog, catalog)
            .environment(\.floeHolidayStart, animate ? start : nil)
            .environment(\.floeHolidayReplay, animate ? replay : nil)
            .task { await library.load() }
            .task(id: schedule) {
                let value = await FloeThemeCatalog.shared.value
                guard !Task.isCancelled else { return }
                catalog = value
                while !Task.isCancelled {
                    guard let local = FloeHolidayCalendar.localDay(at: schedule.preview ?? .now, in: .autoupdatingCurrent)
                    else { day = 0; return }
                    day = local.key
                    guard schedule.active, schedule.preview == nil else { return }
                    try? await Task.sleep(for: .seconds(max(1, local.next.timeIntervalSinceNow)))
                }
            }
            .task(id: entry) {
                start = nil
                guard entry.theme != nil, let style else { return }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, canAnimate else { return }
                if preview != nil {
                    guard previewPlayedDay != day else { return }
                    previewPlayedDay = day
                } else if style.holiday {
                    guard FloeHolidayEffects.claim(day, in: library.defaults) else { return }
                }
                start = .now
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
                revision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: DispatchQueue.main)) { _ in
                revision &+= 1
            }
            #if os(macOS)
            .onAppear { applicationActive = NSApplication.shared.isActive }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                applicationActive = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                applicationActive = false
            }
            #elseif canImport(UIKit)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in revision &+= 1 }
            #endif
    }
}

struct FloeHolidayOverlay: View {
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.floeHolidayReplay) private var replay
    @Environment(\.floeHolidayStart) private var start

    var body: some View {
        if let theme, let tile = theme.badge {
            let side = FloeTheme.welcomeIconSize
            ZStack {
                FloeThemeFrames(style: theme, start: start) { progress in
                    let wave = sin(progress * .pi * 4) * pow(1 - progress, 1.4)
                    Image(decorative: tile, scale: 1)
                        .resizable()
                        .frame(width: side * 0.46, height: side * 0.46)
                        .rotationEffect(.degrees(theme.motion == .sway ? wave * 14 : 0), anchor: .top)
                        .scaleEffect(theme.motion == .pulse ? 1 + wave * 0.14 : 1)
                        .offset(x: side * 0.35, y: -side * (0.35 + (theme.motion == .drift ? wave * 0.08 : 0)))
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                if let replay {
                    Button(action: replay) {
                        Color.clear.frame(width: side, height: side).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityLabel("holiday.effects.replay")
                    .accessibilityIdentifier("home.holiday.replay")
                }
            }
        }
    }
}
#endif
