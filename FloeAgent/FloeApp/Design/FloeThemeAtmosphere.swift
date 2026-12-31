// SPDX-License-Identifier: MPL-2.0
import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Attach to chrome, never to a document, a preview or a message. Render in the
/// caller's background where possible. A preview tile owns its entire surface.
struct FloeThemeAtmosphere: View {
    let effect: String
    let density, speed, wind: Int
    let theme: FloeThemeStyle?
    let dark, active, preview, openSpace, immersive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("floe.settings.reduceMotion") private var reducedInApp = false
    @State private var visible = false
    #if os(macOS)
    @Environment(\.appearsActive) private var keyWindow
    @State private var foreground = false
    private var isActive: Bool { foreground && keyWindow }
    #else
    @Environment(\.scenePhase) private var phase
    private var isActive: Bool { phase == .active && UIView.areAnimationsEnabled }
    #endif

    init(effect: String, density: Int = 2, speed: Int = 100, wind: Int = 15,
         theme: FloeThemeStyle? = nil, dark: Bool, active: Bool = true, preview: Bool = false, openSpace: Bool = false,
         immersive: Bool = false) {
        self.effect = effect
        self.density = min(3, max(1, density))
        self.speed = min(150, max(50, speed))
        self.wind = min(100, max(-100, wind))
        self.theme = theme
        self.dark = dark
        self.active = active
        self.preview = preview
        self.openSpace = openSpace
        self.immersive = immersive
    }

    var body: some View {
        ZStack {
            Color.clear
            if visible, active, isActive, !reduced, !reducedInApp,
               theme?.id != "qingming", let kind = FloeAmbientScene.Kind(rawValue: effect) {
                let scene = FloeAmbientScene(kind: kind, density: density, speed: speed, wind: wind,
                                             accent: theme?.secondary.color, dark: dark, preview: preview, openSpace: openSpace,
                                             immersive: immersive)
                TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { _ in
                    let elapsed = ProcessInfo.processInfo.systemUptime
                    Canvas { context, size in
                        scene.draw(in: &context, size: size, elapsed: elapsed)
                        if immersive, openSpace, theme?.holiday == true, let ornament = theme?.badge {
                            scene.drawOrnaments(ornament, in: &context, size: size, elapsed: elapsed)
                        }
                    }
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .onAppear {
            visible = true
            #if os(macOS)
            foreground = NSApplication.shared.isActive
            #endif
        }
        .onDisappear { visible = false }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            foreground = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            foreground = true
        }
        #endif
    }
}

/// Deterministic trajectories, independent of frame cadence. The clock and
/// graphics context stay inside the Canvas so frames never invalidate the shell.
nonisolated struct FloeAmbientScene: Sendable {
    enum Kind: String, Sendable {
        case snow, petals, leaves, fireflies, confetti, fireworks, meteors, hearts
    }
    let kind: Kind
    let density, speed, wind: Int
    let accent: Color?
    let dark, preview, openSpace: Bool
    var immersive = false

    private func sample(_ i: Int, _ channel: Int) -> Double {
        var value = UInt32(truncatingIfNeeded: i &* 65537 &+ channel &* 347 &+ 71)
        value = (value ^ (value >> 16)) &* 0x7feb352d
        value = (value ^ (value >> 15)) &* 0x846ca68b
        return Double(value ^ (value >> 16)) / 4294967296.0
    }

    private func smooth(_ x: Double) -> Double {
        let value = unit(x)
        return value * value * (3 - 2 * value)
    }

    private func cycle(_ x: Double) -> Double { x - floor(x) }
    private func unit(_ x: Double) -> Double { min(1, max(0, x)) }

    // Independent lanes prevent the entire field disappearing between bursts.
    func burstLanes(in size: CGSize) -> Int {
        guard immersive else { return density + 2 }
        let extra = openSpace && size.width >= 700 ? 3 : 0
        return 6 + 2 * density + extra
    }

    func drawOrnaments(_ image: CGImage, in context: inout GraphicsContext, size: CGSize, elapsed: Double) {
        guard size.width >= 160, size.height >= 140 else { return }
        let tile = context.resolve(Image(decorative: image, scale: 1))
        let lanes = (size.width >= 700 ? 6 : 4) + density
        for i in 0..<lanes {
            let t = elapsed * Double(speed) / 100
            let phase = cycle(t / (14 + 8 * sample(i, 1)) + Double(i) / Double(lanes))
            let lift = kind == .hearts || kind == .fireflies || kind == .fireworks
            let y = (lift ? 1 - phase : phase) * size.height * 0.85
            let side = 14 + 12 * sample(i, 2)
            let inset = size.width * (0.08 + 0.18 * sample(i, 3)) + sin(0.65 * t + Double(i)) * 12
            var g = context
            g.translateBy(x: i.isMultiple(of: 2) ? inset : size.width - inset, y: y)
            g.rotate(by: .radians(0.26 * cos(t * 0.58 + Double(i))))
            g.opacity = 0.52 * smooth(phase * 7) * smooth((1 - phase) * 7)
            g.draw(tile, in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side))
        }
    }

    func draw(in context: inout GraphicsContext, size: CGSize, elapsed: Double) {
        guard size.width >= 8, size.height >= 8, elapsed.isFinite else { return }
        let t = elapsed * Double(speed) / 100
        if kind == .fireworks || kind == .meteors {
            bursts(&context, size, t)
            return
        }
        let area = min(1.6, (size.width + size.height) / 1300)
        let base = preview ? 12 : max(22, Int(38 * area))
        let count = min(144, (density + 1) * base / (kind == .snow ? 1 : 2))
        for i in 0..<count {
            let depth = Double(i % 3) / 2
            let seed = sample(i, 0)
            let phase = seed * 2 * Double.pi
            let rate = (0.75 + sample(i, 1) * 0.55) * (preview ? 0.52 : 1)
            let radius = (0.9 + 1.9 * depth) * (0.8 + seed * 0.5)
            let fall = (kind == .confetti ? 68.0 : 30.0) * (0.62 + depth) * rate
            let length = size.height + 32
            let fraction = cycle(t * fall / length + sample(i, 2))
            let rising = kind == .hearts || kind == .fireflies
            let h = (rising ? 1 - fraction : fraction) * length - 16
            let flutter = 0.61 * t * rate + phase
            let oscillation = sin(flutter) * (6 + 12 * depth) + cos(flutter * 1.73) * 4
            let drift = Double(wind) * 0.004 * length * (fraction - 0.5)
            let side = i.isMultiple(of: 2)
            let edgeLane = !preview && (openSpace ? i % 7 == 0 : i % 5 < 3)
            let inset = immersive && edgeLane
                ? 7 + min(60, size.width * 0.09) * sample(i, 3)
                : min(size.width * 0.09, 35) * sample(i, 3)
            let x: Double
            if edgeLane {
                let delta = oscillation * 0.62 + drift * 0.06
                x = (side ? inset : size.width - inset) + delta
            } else {
                let w = size.width + 32
                x = cycle(sample(i, 3) + (oscillation + drift) / w) * w - 16
            }
            let y = h + (kind == .fireflies ? 8 * cos(flutter * 1.7) : 0)
            let edge = min(x, size.width - x)
            // Leave the reading column and composer untouched. No masking of content views.
            let sideWeight = unit((min(54, size.width * 0.12) - edge) / 32)
            let topWeight = unit((min(112, size.height * 0.28) - y) / 74)
            let coverage: Double
            if preview {
                coverage = 1
            } else if openSpace {
                // Behind the welcome panel, keep a diffused clearing around the logo
                // and taper before reaching the composer at the foot of the window.
                let dx = (x - size.width * 0.5) / min(210, size.width * 0.37)
                let dy = (y - size.height * 0.42) / min(114, size.height * 0.21)
                let clearing = smooth((hypot(dx, dy) - 0.46) / 0.78)
                let bottom = smooth((size.height - y - min(115, size.height * 0.2)) / 76)
                coverage = max(0.84 * smooth(sideWeight), bottom * (0.12 + 0.86 * clearing))
            } else {
                coverage = immersive ? 1 : max(smooth(sideWeight), smooth(topWeight))
            }
            guard coverage > 0.02, x > -12, x < size.width + 12 else { continue }
            var c = context
            c.translateBy(x: x, y: y)
            c.opacity = coverage * (0.39 + 0.43 * depth) * (preview ? 1 : 0.84)
            switch kind {
            case .snow:
                snow(&c, radius, crystal: i % 12 == 2, phase: flutter)
            case .fireflies:
                let gold = dark ? Color(red: 1, green: 0.85, blue: 0.39) : Color(red: 0.81, green: 0.51, blue: 0.06)
                c.opacity *= 0.35 + 0.65 * pow(cos(flutter * 1.52), 2)
                halo(&c, gold, radius * 4.8)
                dot(&c, gold, radius * 0.75)
            case .hearts, .petals, .leaves, .confetti:
                let angle = kind == .hearts ? 0.28 * sin(flutter) : flutter * 2.1
                c.rotate(by: .radians(angle))
                c.scaleBy(x: radius * (kind == .hearts ? 1 : 0.36 + abs(sin(flutter))), y: radius)
                shape(&c, i)
            default: break
            }
        }
    }

    private func dot(_ c: inout GraphicsContext, _ color: Color, _ radius: Double) {
        c.fill(Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)),
               with: .color(color))
    }

    private func halo(_ c: inout GraphicsContext, _ color: Color, _ radius: Double) {
        c.fill(Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)),
               with: .radialGradient(Gradient(colors: [color.opacity(0.58), color.opacity(0)]),
                                      center: .zero, startRadius: 0, endRadius: radius))
    }

    private func snow(_ c: inout GraphicsContext, _ r: Double, crystal: Bool, phase: Double) {
        let rim = dark ? Color(red: 0.69, green: 0.88, blue: 1) : Color(red: 0.30, green: 0.52, blue: 0.70)
        if crystal {
            c.rotate(by: .radians(phase * 0.36))
            halo(&c, rim, r * 3.1)
            var snowflake = Path()
            for n in 0..<6 {
                let angle = Double(n) * Double.pi / 3
                let a = cos(angle) * r, b = sin(angle) * r
                snowflake.move(to: .zero)
                snowflake.addLine(to: .init(x: 2.1 * a, y: 2.1 * b))
                snowflake.move(to: .init(x: 1.69 * a + 0.48 * b, y: 1.69 * b - 0.48 * a))
                snowflake.addLine(to: .init(x: 1.13 * a, y: 1.13 * b))
                snowflake.addLine(to: .init(x: 1.69 * a - 0.48 * b, y: 1.69 * b + 0.48 * a))
            }
            c.stroke(snowflake, with: .color(rim), style: StrokeStyle(lineWidth: 1.22, lineCap: .round))
            c.stroke(snowflake, with: .color(.white), lineWidth: 0.56)
        } else {
            if r > 2.1 { halo(&c, rim, r * 2.5) }
            dot(&c, rim.opacity(0.82), r)
            dot(&c, .white, r * 0.72)
        }
    }

    private func shape(_ c: inout GraphicsContext, _ i: Int) {
        let rose = Color(red: 0.96, green: 0.34, blue: 0.49)
        if kind == .confetti {
            let color = i % 3 == 0 ? (accent ?? .cyan) : i % 3 == 1 ? .orange : rose
            c.fill(Path(CGRect(x: -0.88, y: -2, width: 1.76, height: 4)), with: .color(color))
            return
        }
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 2))
        if kind == .hearts {
            p.addCurve(to: CGPoint(x: 0, y: -1.3), control1: CGPoint(x: -4, y: -0.8), control2: CGPoint(x: -1.2, y: -3.2))
            p.addCurve(to: CGPoint(x: 0, y: 2), control1: CGPoint(x: 1.2, y: -3.2), control2: CGPoint(x: 4, y: -0.8))
            c.fill(p, with: .color(rose))
        } else {
            let petal = kind == .petals
            p.addQuadCurve(to: CGPoint(x: 0, y: -2.45), control: CGPoint(x: -3.2, y: -0.4))
            if petal { p.addLine(to: CGPoint(x: 0.52, y: -1.78)) }
            p.addQuadCurve(to: CGPoint(x: 0, y: 2), control: CGPoint(x: 2.8, y: 0.4))
            let color = petal ? rose.opacity(0.75) : i.isMultiple(of: 2) ? Color.orange : (accent ?? .green)
            c.fill(p, with: .color(color))
            c.stroke(Path { path in path.move(to: .zero); path.addLine(to: .init(x: 0, y: 2)) },
                     with: .color(.white.opacity(0.68)), lineWidth: 0.3)
        }
    }

    private func bursts(_ c: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let meteor = kind == .meteors
        let gold = dark ? Color(red: 1, green: 0.81, blue: 0.37) : Color(red: 0.85, green: 0.48, blue: 0.08)
        let red = Color(red: 1, green: 0.27, blue: 0.19)
        let duration = meteor ? 4.6 : 6.8
        let scale = min(1, min(size.width / 280, size.height / 130))
        let lanes = burstLanes(in: size)
        for i in 0..<lanes {
            let u = t / duration + (Double(i) + 0.28 * sample(i, 2)) / Double(lanes)
            let index = Int(u) &* 13 &+ i
            let p = cycle(u) * (meteor ? 3.6 : 2.86)
            guard p < 1 else { continue }
            let left = (immersive ? i : index).isMultiple(of: 2)
            let rim = immersive && !openSpace
            let x = rim ? min(0.07, 19 / size.width) : (preview ? 0.24 : 0.13) + 0.13 * sample(index, 0)
            let level = immersive ? 0.11 + 0.57 * sample(index, 7) : 0.12 + 0.46 * sample(index, 7)
            let origin = preview ? size.height * 0.48 : (openSpace || rim) ? size.height * level : min(52, size.height * 0.24)
            let y = origin + scale * (sample(index, 1) - 0.5) * 16
            var group = c
            group.translateBy(x: size.width * (left ? x : 1 - x), y: y)
            let span = rim ? scale * (meteor ? 0.27 : 0.63) : scale
            group.scaleBy(x: span, y: rim ? scale * 0.72 : scale)
            group.opacity = unit(p * 10) * unit((1 - p) * 2.6) * 0.82
            if meteor {
                let color = dark ? Color.cyan : Color(red: 0.24, green: 0.46, blue: 0.89)
                let head = CGPoint(x: (0.5 - p) * (147 + Double(wind) * 0.4), y: 82 * (p - 0.5))
                let tail = CGPoint(x: head.x + 62, y: head.y - 34)
                var line = Path()
                line.move(to: head)
                line.addQuadCurve(to: tail, control: CGPoint(x: head.x + 30, y: head.y - 17))
                group.stroke(line, with: .linearGradient(Gradient(colors: [color, .clear]), startPoint: head, endPoint: tail),
                             style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                group.translateBy(x: head.x, y: head.y)
                halo(&group, color, 9)
                dot(&group, color, 1.8)
                dot(&group, .white, 1.1)
                continue
            }
            let count = 11 + density * 3
            let turn = sample(index, 3) * .pi
            halo(&group, gold.opacity(pow(1 - p, 3)), 22)
            for k in 0..<count {
                let seed = sample(index, k + 8)
                let angle = turn + (Double(k) + seed * 0.42) * 2 * .pi / Double(count)
                let reach = 20 + 24 * seed
                func point(_ fraction: Double) -> CGPoint {
                    let distance = reach * (1 - pow(1 - fraction, 3))
                    return CGPoint(x: cos(angle) * distance + Double(wind) * 0.11 * fraction,
                                   y: sin(angle) * distance + 28 * fraction * fraction)
                }
                let head = point(p), tail = point(max(0, p - 0.17))
                var arc = Path()
                arc.move(to: tail)
                arc.addQuadCurve(to: head, control: point(max(0, p - 0.12)))
                let color = k.isMultiple(of: 3) ? red : gold
                group.stroke(arc, with: .linearGradient(Gradient(colors: [.clear, color]), startPoint: tail, endPoint: head),
                             style: StrokeStyle(lineWidth: 1.24, lineCap: .round))
                var spark = group
                spark.translateBy(x: head.x, y: head.y)
                dot(&spark, color, 1.35 - 0.68 * p)
                if k.isMultiple(of: 4) {
                    halo(&spark, gold, 4.2)
                    spark.translateBy(x: 1, y: p * 13)
                    dot(&spark, gold, 0.86)
                }
            }
        }
    }
}
