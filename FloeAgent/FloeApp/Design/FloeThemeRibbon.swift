// SPDX-License-Identifier: MPL-2.0
import SwiftUI

/// A finite display schedule. No timer is left running while the artwork is still.
struct FloeThemeFrames<Content: View>: View {
    let style: FloeThemeStyle
    let start: Date?
    @ViewBuilder let frame: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        if let start, !reduced, style.motion != .none {
            let steps = Int(ceil(style.duration * 30))
            let dates = (0...steps).map { start.addingTimeInterval(Double($0) / 30) }
            TimelineView(.explicit(dates)) { context in
                frame(min(1, max(0, context.date.timeIntervalSince(start) / style.duration)))
            }
            .id(start)
        } else { frame(1) }
    }
}

extension View {
    func floeHolidayRibbon() -> some View {
        modifier(FloeThemeRibbonModifier())
    }

    func floeHolidaySelection(_ selected: Bool, solid: Bool = false) -> some View {
        modifier(FloeThemeSelectionModifier(selected: selected, solid: solid))
    }
}

private struct FloeThemeSelectionModifier: ViewModifier {
    let selected: Bool
    let solid: Bool
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let style = selected ? theme : nil
        let accent = style?.accent(scheme)
        let shape = RoundedRectangle(cornerRadius: style?.compact == true ? 7 : 17, style: .continuous)
        content
            .foregroundColor(accent.map { solid ? (scheme == .dark ? Color(red: 0.078, green: 0.086, blue: 0.102) : .white) : $0 })
            .background {
                if let style, let accent {
                    shape.fill(accent.opacity(solid ? 1 : style.outline ? 0 : 0.12))
                        .overlay { if style.outline { shape.strokeBorder(accent.opacity(0.74)) } }
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct FloeThemeRibbonModifier: ViewModifier {
    @Environment(\.floeHolidayTheme) private var style
    @Environment(\.floeHolidayStart) private var start
    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let style {
                FloeThemeRibbon(style: style, start: start, chrome: true)
                    .frame(height: 46)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct FloeThemeRibbon: View {
    let style: FloeThemeStyle
    let start: Date?
    var chrome = false
    var body: some View {
        GeometryReader { proxy in
            let width = min(280, proxy.size.width * (chrome ? 0.68 : 1), proxy.size.height * 480 / 72)
            let intensity = Double(style.wash) / 100
            ZStack {
                LinearGradient(colors: [style.primary.color.opacity(intensity * 1.6),
                                        style.secondary.color.opacity(intensity), .clear],
                               startPoint: .top, endPoint: .bottom)
                if let texture = style.texture {
                    Image(decorative: texture, scale: 2).resizable(resizingMode: .tile)
                        .opacity(0.075).mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
                }
                FloeThemeFrames(style: style, start: start) { progress in
                    let artwork = FloeRibbonArtwork(style: style, progress: progress)
                        .frame(width: width, height: width * 72 / 480)
                    if chrome {
                        HStack(spacing: 0) {
                            artwork.frame(width: width * 0.35, alignment: .leading).clipped()
                            Spacer(minLength: 0)
                            artwork.frame(width: width * 0.35, alignment: .trailing).clipped()
                        }
                        .frame(width: min(660, proxy.size.width * 0.71))
                    } else { artwork }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

struct FloeRibbonArtwork: View {
    let style: FloeThemeStyle
    let progress: Double

    var body: some View {
        ZStack {
            if let image = style.ribbon {
                Image(decorative: image, scale: 2).resizable()
            }
            if progress > 0 && progress < 1 {
                Canvas { context, size in
                    context.scaleBy(x: size.width / 480, y: size.height / 72)
                    if style.holiday {
                        var parts = Path(CGRect(x: 3, y: 3, width: 162, height: 65))
                        parts.addRect(CGRect(x: 315, y: 3, width: 161, height: 65))
                        context.clip(to: parts)
                        scene(&context)
                    } else {
                        for item in style.layers {
                            let t = phase(Double(item.delay) / 100)
                            let move = 1 - pow(1 - t, 3)
                            paint(&context, item.kind, Double(item.x) + move * Double(item.dx),
                                  Double(item.y) + move * Double(item.dy), Double(item.size),
                                  item.color.color, t)
                        }
                    }
                }
            }
        }.clipped()
    }

    private func phase(_ delay: Double) -> Double { min(1, max(0, (progress - delay) / (1 - delay))) }

    private func paint(_ context: inout GraphicsContext, _ kind: FloeThemeStyle.LayerKind, _ x: Double,
                       _ y: Double, _ size: Double, _ color: Color, _ t: Double) {
        guard t > 0 && t < 1 else { return }
        let light = sin(.pi * t)
        var g = context
        g.opacity = light
        g.translateBy(x: x, y: y)
        let r = size / 2
        switch kind {
        case .glow:
            g.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: size, height: size)),
                   with: .radialGradient(Gradient(colors: [.white, color.opacity(0.85), color.opacity(0)]),
                                         center: .zero, startRadius: 0, endRadius: r))
        case .spark:
            g.rotate(by: .degrees(t * 35 - 18))
            var path = Path()
            for i in 0..<8 {
                let a = Double(i) * .pi / 4
                let radius = r * (i.isMultiple(of: 2) ? light : light * 0.28)
                let point = CGPoint(x: cos(a) * radius, y: sin(a) * radius)
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.closeSubpath()
            g.fill(path, with: .color(color))
        case .snow:
            g.fill(Path(ellipseIn: CGRect(x: -r, y: -r, width: size, height: size)), with: .color(color))
        case .cloud:
            g.opacity *= 0.82
            var path = Path()
            for (cx, cy, w, h) in [(-0.25,0.0,0.5,0.14),(0.04,-0.05,0.5,0.24),(0.28,0,0.44,0.14)] {
                path.addEllipse(in: CGRect(x: (cx - w/2)*size, y: (cy - h/2)*size, width: w*size, height: h*size))
            }
            g.fill(path, with: .linearGradient(Gradient(colors: [.white, color.opacity(0.3)]),
                                                startPoint: CGPoint(x: 0, y: -r/3), endPoint: CGPoint(x: 0, y: r/4)))
        }
    }

    private func scene(_ g: inout GraphicsContext) {
        let warmth = Color(red: 1, green: 0.84, blue: 0.36)
        let wave = sin(progress * 4 * .pi)
        func sparkle(_ points: [(Double,Double)], _ ctx: inout GraphicsContext) {
            for (i,p) in points.enumerated() {
                let t = phase(Double(i) * 0.11)
                paint(&ctx, .glow, p.0, p.1, 22, warmth, t)
                paint(&ctx, .spark, p.0, p.1, 14, .white, t)
            }
        }
        switch style.id {
        case "spring_festival":
            paint(&g, .glow, 86 + wave * 3, 34, 40, warmth, phase(0))
            paint(&g, .glow, 37 + wave * 2, 41, 28, warmth, phase(0.18))
            sparkle([(129,39),(147,37),(445,35),(368,44),(331,40)], &g)
        case "christmas_eve":
            for x in [50.0, 76] { paint(&g, .glow, x + 2 * wave, 49, 19, warmth, progress) }
            for (i,p) in [(97.0,41.0),(120,42),(143,34),(342,30),(363,38),(392,44),(422,38),(456,23)].enumerated() {
                let t = phase(Double(i) * 0.084)
                paint(&g, .glow, p.0, p.1, 22, warmth, t)
                paint(&g, .snow, p.0, p.1, 5, .white, t)
            }
            paint(&g, .spark, 375, 18, 14, warmth, phase(0.5))
        case "mid_autumn":
            paint(&g, .glow, 47, 43, 50, warmth, progress)
            let t = 0.5 - 0.5 * cos(.pi * progress)
            paint(&g, .cloud, 24 + 69*t, 43 - 8*t, 50, .indigo, progress)
            sparkle([(126,16),(153,30),(329,40),(419,22)], &g)
        case "dragon_boat", "new_year", "fathers_day":
            for i in 0...4 {
                let t = phase(Double(i) / 10)
                var copy = g
                copy.opacity = sin(t * .pi) * 0.88
                let x = (i % 2 == 0 ? 12.0 : 322.0) + t * 78
                let y = 57 + Double(i % 3) * 4
                var wavelet = Path()
                wavelet.move(to: CGPoint(x: x, y: y))
                wavelet.addQuadCurve(to: CGPoint(x: x + 48, y: y), control: CGPoint(x: x + 24, y: y - 9))
                copy.stroke(wavelet, with: .color(style.primary.color), lineWidth: 2)
            }
        case "winter_solstice", "christmas":
            for i in 0..<10 {
                let t = phase(Double(i % 6) * 0.1)
                let x = (i < 5 ? 12.0 : 325.0) + Double(i % 5) * 30
                paint(&g, .snow, x + sin(t * 7) * 6, 7 + 51*t, Double(i % 3 + 4), .white, t)
            }
        case "valentine", "qixi", "mothers_day", "womens_day", "teachers_day":
            for i in 0..<6 {
                var copy = g
                let t = phase(Double(i) / 10)
                copy.opacity = sin(t * .pi)
                let x = (i < 3 ? 23.0 : 345.0) + Double(i % 3) * 44
                copy.translateBy(x: x + 6 * wave, y: 58 - t * 42)
                copy.rotate(by: .degrees(22 * wave))
                let heart = style.id == "valentine" || style.id == "qixi" || style.id == "mothers_day"
                var petal = Path()
                petal.move(to: .zero)
                petal.addCurve(to: CGPoint(x: 0, y: 10), control1: CGPoint(x: -6, y: heart ? -9 : 0), control2: CGPoint(x: -10, y: 5))
                petal.addCurve(to: .zero, control1: CGPoint(x: 10, y: 5), control2: CGPoint(x: 6, y: heart ? -9 : 0))
                copy.fill(petal, with: .color(style.primary.color))
            }
        default:
            sparkle([(32,32),(115,20),(388,20),(453,41)], &g)
        }
    }
}

extension View {
    func floeThemeSidebarSurface() -> some View {
        modifier(FloeSidebarWash())
    }
}

private struct FloeSidebarWash: ViewModifier {
    @Environment(\.floeHolidayTheme) private var style
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(style == nil ? .automatic : .hidden)
            .background {
                if let style {
                    LinearGradient(colors: [style.primary.color.opacity(Double(style.wash) / 92),
                                            style.secondary.color.opacity(Double(style.wash) / 220), .clear],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
    }
}
