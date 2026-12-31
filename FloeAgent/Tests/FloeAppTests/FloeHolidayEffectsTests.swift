// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeApp

@MainActor @Suite("Welcome holiday effects")
struct FloeHolidayEffectsTests {
    @Test func bundledCalendarAndAtlas() throws {
        let assets = try #require(FloeHolidayAssets(bundle: .main))
        #expect(assets.calendar.years == 2025...2050)
        for (day, index) in [
            (20261224, 21), (20261225, 22), (20281224, 21),
            (20260216, 2), (20260217, 3), (20260218, 3), (20260219, 3),
            (20270205, 2), (20270206, 3), (20270207, 3), (20270208, 3),
            (20260405, 7), (20280528, 12), (20311001, 15),
            (20241224, 21), (20511225, 22), (20511001, 16)
        ] {
            #expect(assets.calendar.index(on: day) == index)
        }
        for day in [20261223, 20280627, 20510217] {
            #expect(assets.calendar.index(on: day) == nil)
        }
        for index in 0..<25 {
            let tile = try #require(assets.ornament(index))
            #expect(tile.width == 128 && tile.height == 128)
        }
        #expect(assets.ornament(-1) == nil)
        #expect(assets.ornament(25) == nil)
    }

    @Test func malformedTablesFailClosed() throws {
        func data(_ name: String) throws -> Data {
            let url = try #require(Bundle.main.url(forResource: name, withExtension: "csv", subdirectory: "FloeHolidays"))
            return try Data(contentsOf: url)
        }
        let days = try data("dates"), annual = try data("fixed")
        for line in ["20260230,2\n", "20260405,4\n", "20261223,25\n", "20261223,-1\n", "20261223,5"] {
            #expect(FloeHolidayCalendar(dates: days + Data(line.utf8), fixed: annual) == nil)
        }
        #expect(FloeHolidayCalendar(dates: days, fixed: Data()) == nil)
        #expect(FloeHolidayCalendar(dates: days, fixed: annual + Data("1232,3\n".utf8)) == nil)
    }

    @Test func localMidnightAndTimeZone() throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let instant = try #require(ISO8601DateFormatter().date(from: "2026-12-24T15:59:59Z"))
        let day = try #require(FloeHolidayCalendar.localDay(at: instant, in: shanghai))
        #expect(day.key == 20261224)
        #expect(day.next == instant.addingTimeInterval(1))
        #expect(FloeHolidayCalendar.localDay(at: day.next, in: shanghai)?.key == 20261225)
        #expect(FloeHolidayCalendar.localDay(at: day.next, in: pacific)?.key == 20261224)
        for (value, hours) in [("2026-03-08T08:00:00Z", 23), ("2026-11-01T07:00:00Z", 25)] {
            let start = try #require(ISO8601DateFormatter().date(from: value))
            let local = try #require(FloeHolidayCalendar.localDay(at: start, in: pacific))
            #expect(local.next.timeIntervalSince(start) == Double(hours * 3600))
        }
    }

    @Test func onlyFirstWindowClaimsDayAndPlaybackRespectsMotion() throws {
        let name = "holiday-tests-" + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        #expect(store.object(forKey: FloeHolidayEffects.enabledKey) == nil)
        #expect(FloeHolidayEffects.claim(20261224, in: store))
        store.set(false, forKey: FloeHolidayEffects.enabledKey)
        let reopened = try #require(UserDefaults(suiteName: name))
        #expect(reopened.object(forKey: FloeHolidayEffects.enabledKey) as? Bool == false)
        reopened.set(true, forKey: FloeHolidayEffects.enabledKey)
        #expect(!FloeHolidayEffects.claim(20261224, in: reopened))
        #expect(FloeHolidayEffects.claim(20261225, in: reopened))
        for index in 0..<25 {
            #expect(FloeHolidayEffects.allowsReplay(index: index, reduced: false, animationsEnabled: true) == (index != 7))
            #expect(!FloeHolidayEffects.allowsReplay(index: index, reduced: true, animationsEnabled: true))
            #expect(!FloeHolidayEffects.allowsReplay(index: index, reduced: false, animationsEnabled: false))
        }
    }
}

@MainActor @Suite("Theme library")
struct FloeThemeLibraryTests {
    @Test func everydayPreferenceAndFestivalPrecedence() throws {
        let catalog = try #require(FloeThemeCatalog(bundle: .main))
        typealias Effect = FloeThemeStyle.Ambient
        let eve = try #require(catalog.resolve(day: 20261224, automatic: true, key: "iris", installed: []))
        #expect(eve.id == "christmas_eve")
        #expect(Effect.resolve("none", style: eve) == .none)
        #expect(Effect.resolve("leaves", style: eve) == .snow)
        let quiet = try #require(catalog.holiday(on: 20260405))
        #expect(Effect.resolve("snow", style: quiet) == .none)
        #expect(quiet.motion == .none)
        let regular = try #require(catalog.resolve(day: 20261224, automatic: false, key: "iris", installed: []))
        #expect(regular.id == "iris")
        #expect(Effect.resolve("snow", style: regular) == .snow)
        #if os(iOS)
        #expect(catalog.daily.map { Effect.resolve("automatic", style: $0) } == [.meteors, .fireflies, .leaves, .petals])
        #expect(catalog.daily.allSatisfy { Effect.resolve("none", style: $0) == .none })
        #else
        #expect(Effect.resolve("automatic", style: regular) == .none)
        #endif
        #expect(catalog.resolve(day: 20261223, automatic: true, key: eve.id, installed: []) == nil)
        #expect(catalog.resolve(day: 20261226, automatic: true, key: "iris", installed: [])?.id == "iris")
        #expect(catalog.resolve(day: 20261223, automatic: true, key: "user:missing.theme", installed: []) == nil)
    }

    @Test func previewReplaceReopenRemoveAndKeepSource() async throws {
        let name = "FloeThemeTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Source.floeTheme")
        let folder = root.appendingPathComponent("Library")
        let source = Data(##"{"format":"floe-theme","version":1,"id":"test.cove","name":"Cove","light":"#15546A","dark":"#8DDBEC","primary":"#176587","secondary":"#58CFA4","ambient":"fireflies","density":3,"speed":150,"wind":-100}"##.utf8)
        try source.write(to: file)
        let library = FloeThemeLibrary(root: folder, defaults: defaults)
        await library.load()
        library.select("pine", overridingHoliday: false)
        let item = try FloeThemeSource.read(file)
        #expect(library.installed.isEmpty)
        #expect(defaults.string(forKey: FloeThemeLibrary.selectionKey) == "pine")
        try library.apply(item, revision: 0, overridingHoliday: true)
        #expect(defaults.object(forKey: FloeHolidayEffects.enabledKey) as? Bool == false)
        #expect(defaults.string(forKey: FloeThemeLibrary.selectionKey) == "user:test.cove")
        #expect(throws: FloeThemeFailure.self) { try library.apply(item, revision: 0, overridingHoliday: false) }
        let next = try FloeThemePackage(Data(String(decoding: source, as: UTF8.self).replacingOccurrences(of: "Cove", with: "Reef").utf8))
        try library.apply(next, revision: 1, overridingHoliday: false)
        let reopened = FloeThemeLibrary(root: folder, defaults: defaults)
        await reopened.load()
        let restored = try #require(reopened.installed.first)
        #expect(restored.name == "Reef" && restored.ambient == .fireflies)
        #expect(restored.density == 3 && restored.speed == 150 && restored.wind == -100)
        #expect(throws: FloeThemeFailure.self) { try reopened.remove("pine") }
        try reopened.remove(restored.id)
        #expect(defaults.string(forKey: FloeThemeLibrary.selectionKey) == "floe")
        #expect(try Data(contentsOf: file) == source)
    }
}
