// SPDX-License-Identifier: MPL-2.0
import Foundation
import SwiftUI
import ImageIO

nonisolated struct FloeThemeColor: Sendable {
    let rgb: UInt32

    init?(_ hex: String) {
        guard hex.utf8.count == 7, hex.first == "#", hex.dropFirst().allSatisfy(\.isHexDigit),
              let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        rgb = value
    }

    private func component(_ shift: Int) -> Double { Double((rgb >> shift) & 255) / 255 }
    var color: Color { Color(.sRGB, red: component(16), green: component(8), blue: component(0)) }
    var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(component(16)) + 0.7152 * linear(component(8)) + 0.0722 * linear(component(0))
    }
}

nonisolated struct FloeThemeStyle: Identifiable, Sendable {
    enum Motion: String, Sendable { case none, drift, pulse, sway }
    enum Ambient: String, Sendable, CaseIterable {
        case none, snow, petals, leaves, fireflies, confetti, fireworks, meteors, hearts

        static let preferenceKey = "floe.theme.ambient"
        static let automatic = "automatic"
        static let defaults: [Self] = [
            .fireworks,.snow,.fireworks,.fireworks,.fireflies,.hearts,.petals,.none,.petals,.confetti,
            .petals,.confetti,.confetti,.fireflies,.meteors,.fireflies,.fireworks,.leaves,.fireflies,.leaves,
            .snow,.snow,.snow,.fireworks,.petals
        ]
        static func resolve(_ preference: String, style: FloeThemeStyle?) -> Self {
            if preference == Self.none.rawValue { return .none }
            if let style, style.holiday { return style.ambient }
            return Self(rawValue: preference) ?? style?.ambient ?? .none
        }
    }
    enum LayerKind: String, Sendable { case spark, glow, snow, cloud }
    struct Layer: Sendable {
        let kind: LayerKind
        let x, y, dx, dy, size, delay: Int
        let color: FloeThemeColor
    }
    let id, name, nameEn: String
    let light, dark, primary, secondary: FloeThemeColor
    let motion: Motion
    var author: String?
    var ribbon, badge, texture: CGImage?
    var wash = 6
    var outline = false
    var compact = false
    var glow = true
    var duration = 1.8
    var layers: [Layer] = []
    var holiday = false
    var ambient = Ambient.none
    var density = 2
    var speed = 100
    var wind = 15

    func accent(_ scheme: ColorScheme) -> Color { (scheme == .dark ? dark : light).color }
    func title(_ locale: Locale) -> String { locale.language.languageCode?.identifier == "zh" ? name : nameEn }
}

nonisolated struct FloeThemeCatalog: Sendable {
    let holidays: [Int: FloeThemeStyle]
    let daily: [FloeThemeStyle]
    let calendar: FloeHolidayCalendar
    static let shared = Task.detached(priority: .utility) { FloeThemeCatalog(bundle: .main) }

    init?(bundle: Bundle) {
        guard let assets = FloeHolidayAssets(bundle: bundle),
              let colors = bundle.url(forResource: "colors", withExtension: "csv", subdirectory: "FloeHolidays"),
              let url = bundle.url(forResource: "ribbons", withExtension: "png", subdirectory: "FloeHolidays"),
              let text = try? String(contentsOf: colors, encoding: .utf8), text.utf8.count <= 8192, text.last == "\n",
              let atlas = FloeThemeImage.decode(url: url, width: 480, height: 2088) else { return nil }
        let rows = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard rows.count == 29 else { return nil }
        var seen = Set<String>(), festivals: [Int: FloeThemeStyle] = [:], regular: [FloeThemeStyle] = []
        for (slot, row) in rows.enumerated() {
            let fields = row.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 9, fields.allSatisfy({ !$0.isEmpty }), fields[0] == String(slot),
                  fields[1] != "floe", !fields[1].contains(":"), seen.insert(fields[1]).inserted,
                  let light = FloeThemeColor("#" + fields[2]), let dark = FloeThemeColor("#" + fields[3]),
                  let primary = FloeThemeColor("#" + fields[4]), let secondary = FloeThemeColor("#" + fields[5]),
                  let motion = FloeThemeStyle.Motion(rawValue: fields[6]),
                  let ribbon = atlas.cropping(to: CGRect(x: 0, y: slot * 72, width: 480, height: 72)) else { return nil }
            var style = FloeThemeStyle(id: fields[1], name: fields[7], nameEn: fields[8],
                                       light: light, dark: dark, primary: primary, secondary: secondary,
                                       motion: slot == FloeHolidayEffects.quietIndex ? .none : motion)
            style.ribbon = ribbon
            if slot < 25 {
                guard let tile = assets.ornament(slot) else { return nil }
                style.badge = tile
                style.holiday = true
                style.ambient = FloeThemeStyle.Ambient.defaults[slot]
                switch style.id {
                case "mid_autumn": style.duration = 2.25
                case "christmas_eve": style.duration = 2.1
                case "spring_festival": style.duration = 1.9
                default: break
                }
                festivals[slot] = style
            } else {
                #if os(iOS)
                // Built-in themes have no animated artwork of their own.
                switch style.id {
                case "ocean": style.ambient = .meteors
                case "pine": style.ambient = .fireflies
                case "amber": style.ambient = .leaves
                case "iris": style.ambient = .petals
                default: break
                }
                #endif
                regular.append(style)
            }
        }
        guard regular.map(\.id) == ["ocean", "pine", "amber", "iris"] else { return nil }
        holidays = festivals
        daily = regular
        calendar = assets.calendar
    }

    func holiday(on day: Int) -> FloeThemeStyle? {
        calendar.index(on: day).flatMap { holidays[$0] }
    }

    func resolve(day: Int, automatic: Bool, key: String, installed: [FloeThemeStyle]) -> FloeThemeStyle? {
        if automatic, let today = holiday(on: day) { return today }
        if key.hasPrefix("user:") { return installed.first { $0.id == key && !$0.holiday } }
        return daily.first { $0.id == key }
    }
}

nonisolated enum FloeThemeImage {
    static func decode(url: URL, width: Int, height: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decode(source, width: width, height: height)
    }

    static func decode(_ source: CGImageSource, width: Int, height: Int) -> CGImage? {
        guard CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == width,
              props[kCGImagePropertyPixelHeight] as? Int == height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              [.premultipliedLast, .premultipliedFirst, .first, .last].contains(image.alphaInfo)
        else { return nil }
        return image
    }
}
