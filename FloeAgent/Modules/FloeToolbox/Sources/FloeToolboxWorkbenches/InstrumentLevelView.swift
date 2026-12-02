import SwiftUI
import Observation
import FloeToolboxUtilities
#if os(iOS)
import UIKit
#endif

/// A dual-axis level when flat, or a spirit-level tube when held upright.
@MainActor public struct ToolboxLevelView: View {
    #if os(iOS)
    private let phonePresentation: ToolboxLevelPhonePresentation?

    public init(phonePresentation: ToolboxLevelPhonePresentation? = nil) {
        self.phonePresentation = phonePresentation
    }

    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .largeTitle) private var mainReadingSize: CGFloat = 72
    @State private var lease: InstrumentMotionLease?
    @State private var session = InstrumentMotionSession()
    @State private var userPaused = false
    @State private var frozen: FrozenReading?
    @State private var previousTimestamp: TimeInterval?
    @State private var displayMode: InstrumentLevelDisplayMode = .dualAxis
    @State private var window = LevelWindowOrientation()

    private struct FrozenReading {
        let sample: InstrumentMotionSample
        let orientation: InstrumentScreenOrientation
    }

    private var service: InstrumentMotionService { .shared }

    private var available: Bool { service.isAvailable(.level) }
    private var running: Bool { lease.map { service.isActive($0) } ?? false }
    private var locked: Bool { frozen != nil }
    private var sample: InstrumentMotionSample? {
        if let frozen { return frozen.sample }
        guard let latest = session.latest, latest.timestamp != previousTimestamp else { return nil }
        return latest
    }
    private var gravity: InstrumentVec3? { sample?.gravity }
    private var screenOrientation: InstrumentScreenOrientation? {
        guard phonePresentation?.waiting != true, window.orientation != .unknown else { return nil }
        return frozen?.orientation ?? .init(interfaceOrientation: window.orientation)
    }
    private var screenUp: InstrumentVec3? {
        guard canDisplayReading, let screenOrientation, let sample,
              let up = session.levelUpVector(for: sample) else { return nil }
        return InstrumentMath.screenVector(up, orientation: screenOrientation)
    }
    private var angles: InstrumentLevelAngles? { screenUp.flatMap { InstrumentMath.levelAngles(up: $0) } }
    private var barReferenceUp: InstrumentVec3? { session.levelReferenceGravityUp }
    private var barAngle: Double? {
        guard canDisplayReading, let gravity, let screenOrientation else { return nil }
        return InstrumentMath.barLevelAngle(gravity: gravity, referenceUp: barReferenceUp, orientation: screenOrientation)
    }
    private var level: Bool {
        displayMode == .bar ? abs(barAngle ?? 90) < 1 : (angles?.tilt ?? 90) < 1
    }

    public var body: some View {
        GeometryReader { geometry in
            let phoneLandscape = phonePresentation != nil && window.orientation.isLandscape && geometry.size.width > geometry.size.height
                && !dynamicTypeSize.isAccessibilitySize
            let wide = geometry.size.width >= 540 && geometry.size.width > geometry.size.height
                && !dynamicTypeSize.isAccessibilitySize
            let inset: CGFloat = geometry.size.width >= 680 ? 24 : 16
            let panelWidth = max(0, min(geometry.size.width, 1100) - inset * 2)
            let compactLimit: CGFloat = dynamicTypeSize.isAccessibilitySize ? 260 : 340
            let tabletPortrait = UIDevice.current.userInterfaceIdiom == .pad && geometry.size.width >= 680
                && geometry.size.height >= geometry.size.width && !dynamicTypeSize.isAccessibilitySize
            let usableHeight = max(0, geometry.size.height - geometry.safeAreaInsets.top - geometry.safeAreaInsets.bottom)
            // Reserve the scaled reading, axes, status, controls, diagnostics
            // and insets before allowing the portrait tablet gauge to grow.
            let readingBudget = mainReadingSize * 1.2 + 84
            let supportBudget: CGFloat = 176
            let tabletGaugeHeight = min(panelWidth, 560, max(180, usableHeight - readingBudget - supportBudget - inset * 2))
            let visualHeight: CGFloat = displayMode == .bar ? (wide ? 220 : 150)
                : wide ? max(180, min(420, geometry.size.height - 190))
                : tabletPortrait ? tabletGaugeHeight : max(180, min(panelWidth, compactLimit))
            ScrollView {
                VStack(spacing: 12) {
                    if phoneLandscape {
                        phoneDashboard(gaugeHeight: min(156, max(84, geometry.size.height - 100)))
                    } else {
                        instrumentPanel(wide: wide, visualHeight: visualHeight)
                    }
                    diagnostics
                }
                .padding(phoneLandscape ? 12 : inset)
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height, alignment: wide && !phoneLandscape ? .center : .top)
            }
        }
        .background(.background)
        .background {
            LevelWindowReader { scene, orientation in
                window.update(scene, orientation: orientation)
                phonePresentation?.updateCover(scene, orientation)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .navigationTitle(workbenchText("水平仪", "Level", locale))
        .onAppear {
            phonePresentation?.appeared()
            startIfNeeded()
        }
        .onDisappear {
            stop()
            if let phonePresentation { phonePresentation.finish() } else { window.restore() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                phonePresentation?.requestIfReady()
                startIfNeeded()
            } else { stop() }
        }
        .onChange(of: gravity, initial: true) { _, gravity in
            guard let gravity else { return }
            displayMode = InstrumentMath.levelDisplayMode(gravity: gravity, previous: displayMode)
        }
    }

    private func startIfNeeded() {
        guard scenePhase == .active, available, !locked, !userPaused, !running else { return }
        previousTimestamp = session.latest?.timestamp
        lease = service.acquire(.level, session: session)
    }

    private func stop() {
        if let lease { service.release(lease) }
        lease = nil
    }

    private var bubblePanel: some View {
        Group {
            if displayMode == .bar {
                InstrumentLevelBarCanvas(position: barAngle.flatMap { InstrumentMath.barBubblePosition(angleDegrees: $0) },
                                         level: level, active: running)
                    .frame(maxWidth: 620)
                    .frame(maxHeight: 140)
                    .padding(.horizontal, phonePresentation == nil ? 20 : 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let side = min(proxy.size.width, proxy.size.height)
                    InstrumentLevelBubbleCanvas(bubble: bubblePoint, level: level, active: running)
                        .frame(width: side, height: side)
                        .overlay {
                            if colorScheme == .light { targetGuides }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(bubbleAccessibilityLabel)
        .accessibilityIdentifier("toolbox.level.bubble")
    }

    /// Higher-contrast target guides for Level only; the shared bubble
    /// canvas and Motion's appearance keep their existing drawing.
    private var targetGuides: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 * 0.92
            let ring = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                              width: radius * 2, height: radius * 2))
            context.stroke(ring, with: .color(.primary.opacity(0.5)), lineWidth: 2)
            let inner = Path(ellipseIn: CGRect(x: center.x - radius * 0.55, y: center.y - radius * 0.55,
                                               width: radius * 1.1, height: radius * 1.1))
            context.stroke(inner, with: .color(.primary.opacity(0.45)), lineWidth: 1)
            for (dx, dy) in [(CGFloat(0), CGFloat(-1)), (0, 1), (-1, 0), (1, 0)] {
                let start = CGPoint(x: center.x + dx * radius * 0.9, y: center.y + dy * radius * 0.9)
                let end = CGPoint(x: center.x + dx * radius, y: center.y + dy * radius)
                var tick = Path(); tick.move(to: start); tick.addLine(to: end)
                context.stroke(tick, with: .color(.primary.opacity(0.6)), lineWidth: 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var bubblePoint: (x: Double, y: Double)? {
        screenUp.flatMap { InstrumentMath.bubblePosition(up: $0) }
    }

    private func phoneDashboard(gaugeHeight: CGFloat) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 16) {
                bubblePanel.frame(maxWidth: .infinity).frame(height: gaugeHeight)
                VStack(spacing: 6) {
                    mainReading(size: min(mainReadingSize, 58))
                    if displayMode == .dualAxis { HStack(spacing: 16) { axisReadouts } }
                    HStack(spacing: 12) {
                        zeroButton
                        Menu {
                            Button(pauseTitle, systemImage: running ? "pause.fill" : "play.fill", action: togglePause)
                                .disabled(!available || locked)
                            Button(lockTitle, systemImage: locked ? "lock.open.fill" : "lock.fill", action: toggleLock)
                                .disabled(!available || (!locked && mainAngle == nil))
                            if session.levelReference != nil {
                                Button(workbenchText("恢复绝对读数", "Restore absolute reading", locale), systemImage: "xmark.circle") {
                                    session.clearLevelReference()
                                }
                                .disabled(locked)
                            }
                        } label: {
                            Label(workbenchText("更多水平仪操作", "More level controls", locale), systemImage: "ellipsis.circle")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityIdentifier("toolbox.level.controls")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            stateNote.multilineTextAlignment(.center)
            rotationNotice
        }
    }

    private func instrumentPanel(wide: Bool, visualHeight: CGFloat) -> some View {
        VStack(spacing: 12) {
            if wide {
                HStack(alignment: .center, spacing: 32) {
                    bubblePanel.frame(maxWidth: .infinity).frame(height: visualHeight)
                    readingPanel.frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 12) {
                    bubblePanel.frame(height: visualHeight)
                    readingPanel
                }
            }
            VStack(spacing: 8) {
                stateNote
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                controls
                if phonePresentation == nil && window.requestFailed {
                    Text(workbenchText("此窗口暂时无法旋转。请尝试旋转设备。", "This window could not rotate. Try turning your device.", locale))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                rotationNotice
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var readingPanel: some View {
        VStack(spacing: 10) {
            readouts
            Text(session.levelReference == nil
                 ? workbenchText("绝对读数", "Absolute reading", locale)
                 : workbenchText("相对读数", "Relative reading", locale))
                .font(.caption)
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { calibrationButtons }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: 8) { calibrationButtons }
            }
        }
    }

    @ViewBuilder private var rotationNotice: some View {
        if let phonePresentation, phonePresentation.failed {
            Text(workbenchText("暂时无法横屏，仍可测量。", "Landscape is unavailable. You can keep measuring.", locale))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button(workbenchText("重试横屏", "Retry landscape", locale), systemImage: "iphone.landscape", action: phonePresentation.retry)
                .frame(minHeight: 44)
                .accessibilityIdentifier("toolbox.level.retryRotation")
        }
    }

    @ViewBuilder private var stateNote: some View {
        if phonePresentation?.waiting == true {
            ProgressView(workbenchText("正在切换横屏…", "Switching to landscape…", locale))
                .font(.footnote)
        } else if !available {
            Label(workbenchText("此设备不支持动作传感器，无法使用水平仪。", "Motion sensors are unavailable on this device, so the level cannot measure tilt.", locale),
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("toolbox.level.unavailable")
        } else if session.streamError != nil {
            Label(workbenchText("传感器暂时不可用，请稍后重试。", "The sensor is temporarily unavailable. Try again shortly.", locale),
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if locked {
            Label(workbenchText("读数已锁定", "Reading locked", locale), systemImage: "lock.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
        } else if userPaused || (lease != nil && !running) {
            Label(workbenchText("已暂停", "Paused", locale), systemImage: "pause.circle")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
        } else if mainAngle == nil {
            Label(workbenchText("正在获取读数…", "Waiting for a reading…", locale), systemImage: "hourglass")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if session.levelReference != nil {
            Label(displayMode == .bar
                  ? workbenchText("横向边已按参考姿态置零", "Edge zeroed to the reference pose", locale)
                  : workbenchText("已按当前角度置零", "Zeroed to the current angle", locale), systemImage: "record.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var readouts: some View {
        VStack(spacing: 10) {
            mainReading(size: mainReadingSize)
            if displayMode == .bar {
                Text(barReferenceUp == nil
                     ? workbenchText("竖直时，测量横向边缘是否水平。", "When upright, measures whether the horizontal edge is level.", locale)
                     : workbenchText("显示横向边缘相对置零姿态的倾角。", "Shows the horizontal edge's angle relative to the zeroed pose.", locale))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 24) {
                        axisReadouts
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(spacing: 12) {
                        axisReadouts
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Presentation validity does not depend on running or sample: a locked
    /// reading uses frozenUp, and a paused one keeps its last sample.
    private var canDisplayReading: Bool {
        available && session.streamError == nil && (scenePhase == .active || userPaused || locked)
    }
    private var mainAngle: Double? {
        guard canDisplayReading else { return nil }
        return displayMode == .bar ? barAngle : angles?.tilt
    }

    private func mainReading(size: CGFloat) -> some View {
        let title = displayMode == .bar
            ? workbenchText("横向倾角", "Edge angle", locale)
            : workbenchText("倾斜角", "Inclination", locale)
        let value = mainAngle.map { String(format: displayMode == .bar ? "%+.1f°" : "%.1f°", $0) } ?? "—"
        return VStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                Text(value).font(.system(size: size, weight: .medium, design: .rounded))
                Text(value).font(.system(.largeTitle, design: .rounded).weight(.medium))
            }
            .monospacedDigit()
            .foregroundStyle(mainAngle.map { _ in level ? Color.green : Color.primary } ?? .secondary)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(mainAngle.map { angle in
                let number = String(format: "%.1f", angle)
                return workbenchText("\(number) 度", "\(number) degrees", locale)
            } ?? workbenchText("无读数", "No reading", locale)))
            .accessibilityIdentifier("toolbox.level.mainReading")
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var axisReadouts: some View {
        axisReadout(title: workbenchText("左右", "L–R", locale), value: canDisplayReading ? angles?.x : nil)
        axisReadout(title: workbenchText("前后", "Top–Bottom", locale), value: canDisplayReading ? angles?.y : nil)
    }

    private func axisReadout(title: String, value: Double?) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(value.map { String(format: "%+.1f°", $0) } ?? "—")
                .font(.title3.weight(.medium))
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(value.map { _ in level ? Color.green : Color.primary } ?? .secondary)
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value.map { value in
            let number = String(format: "%+.1f", value)
            return workbenchText("\(number) 度", "\(number) degrees", locale)
        } ?? workbenchText("无读数", "No reading", locale)))
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                if phonePresentation == nil { orientationButton }
                lockButton
                pauseButton
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 8) {
                if phonePresentation == nil { orientationButton }
                lockButton
                pauseButton
            }
        }
        .labelStyle(.titleAndIcon)
        .frame(maxWidth: .infinity)
    }

    private var orientationButton: some View {
        controlButton(title: window.orientation.isLandscape ? workbenchText("竖屏", "Portrait", locale)
                              : workbenchText("横屏", "Landscape", locale),
                      systemImage: window.orientation.isLandscape ? "iphone" : "iphone.landscape",
                      disabled: !window.isAttached) { window.toggle() }
            .accessibilityIdentifier("toolbox.level.orientation")
    }

    private var pauseTitle: String { running ? workbenchText("暂停", "Pause", locale) : workbenchText("继续", "Resume", locale) }
    private var lockTitle: String { locked ? workbenchText("解锁", "Unlock", locale) : workbenchText("锁定", "Lock", locale) }

    private func togglePause() {
        userPaused = running
        if userPaused { stop() } else { startIfNeeded() }
    }

    private var pauseButton: some View {
        controlButton(title: pauseTitle, systemImage: running ? "pause.fill" : "play.fill",
                      disabled: !available || locked, action: togglePause)
            .accessibilityIdentifier("toolbox.level.pause")
    }

    private func zeroSample(at date: Date) -> InstrumentMotionSample? {
        guard running, !locked, mainAngle != nil, let sample,
              abs(sample.receivedAt.timeIntervalSince(date)) <= 1 else { return nil }
        return sample
    }

    private var zeroButton: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            controlButton(title: workbenchText("置零", "Zero", locale), systemImage: "record.circle",
                          disabled: zeroSample(at: context.date) == nil) {
                if let sample = zeroSample(at: .now) { session.setLevelReference(from: sample) }
            }
            .accessibilityIdentifier("toolbox.level.zero")
        }
    }

    @ViewBuilder private var calibrationButtons: some View {
        zeroButton
        if session.levelReference != nil {
            controlButton(title: workbenchText("恢复绝对读数", "Restore absolute reading", locale), systemImage: "xmark.circle",
                          disabled: !available || locked) {
                session.clearLevelReference()
            }
            .accessibilityIdentifier("toolbox.level.clear")
        }
    }

    private func toggleLock() {
        if locked {
            frozen = nil
            startIfNeeded()
        } else if let sample, let screenOrientation, mainAngle != nil {
            frozen = FrozenReading(sample: sample, orientation: screenOrientation)
            stop()
        }
    }

    private var lockButton: some View {
        controlButton(title: lockTitle,
                      systemImage: locked ? "lock.open.fill" : "lock.fill",
                      disabled: !available || (!locked && mainAngle == nil), action: toggleLock)
        .accessibilityIdentifier("toolbox.level.lock")
    }

    private func controlButton(title: String, systemImage: String, disabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.body)
                .frame(minHeight: 44)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 12))
        .disabled(disabled)
    }

    private var diagnostics: some View {
        DisclosureGroup {
            if let gravity {
                LabeledContent(workbenchText("重力", "Gravity", locale)) {
                    Text(String(format: "%.2f, %.2f, %.2f m/s²", gravity.x, gravity.y, gravity.z))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            } else {
                LabeledContent(workbenchText("重力", "Gravity", locale), value: "—")
                    .font(.callout)
            }
        } label: {
            Text(workbenchText("诊断详情", "Diagnostics", locale))
                .font(.callout)
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("toolbox.level.diagnostics")
    }

    private var bubbleAccessibilityLabel: String {
        if displayMode == .bar {
            guard canDisplayReading, let barAngle else { return workbenchText("条形水平仪无读数", "The bar level has no reading", locale) }
            let value = String(format: "%+.1f", barAngle)
            return workbenchText("条形水平仪：横向倾角 \(value) 度", "Bar level: edge angle \(value) degrees", locale)
        }
        guard canDisplayReading, let angles else {
            return workbenchText("水平仪无读数", "The level has no reading", locale)
        }
        let xText = String(format: "%+.1f", angles.x)
        let yText = String(format: "%+.1f", angles.y)
        return workbenchText("水平仪：左右 \(xText) 度，前后 \(yText) 度，倾斜 \(String(format: "%.1f", angles.tilt)) 度",
                             "Level: left–right \(xText) degrees, top–bottom \(yText) degrees, tilt \(String(format: "%.1f", angles.tilt)) degrees", locale)
    }

    #else
    @Environment(\.locale) private var locale

    public init() {}

    public var body: some View {
        InstrumentUnavailableSurface(
            title: workbenchText("水平仪", "Level", locale),
            message: workbenchText("此设备不支持动作传感器，水平仪不可用。", "Motion sensors are unavailable on this device, so the level is not available.", locale),
            systemImage: "bubble.middle.bottom"
        )
        .navigationTitle(workbenchText("水平仪", "Level", locale))
    }
    #endif
}

#if os(iOS)
@MainActor
extension InstrumentScreenOrientation {
    static var current: Self {
        .init(interfaceOrientation: InstrumentMotionService.currentInterfaceOrientation())
    }

    init(interfaceOrientation: UIInterfaceOrientation) {
        switch interfaceOrientation {
        case .portraitUpsideDown: self = .portraitUpsideDown
        case .landscapeLeft: self = .landscapeLeft
        case .landscapeRight: self = .landscapeRight
        default: self = .portrait
        }
    }
}

@MainActor @Observable
private final class LevelWindowOrientation {
    private weak var scene: UIWindowScene?
    private weak var originalScene: UIWindowScene?
    private var original: UIInterfaceOrientation?
    private(set) var orientation: UIInterfaceOrientation = .unknown
    private(set) var isAttached = false
    private(set) var requestFailed = false

    func update(_ scene: UIWindowScene?, orientation: UIInterfaceOrientation) {
        self.scene = scene
        isAttached = scene != nil
        if self.orientation != orientation { self.orientation = orientation; requestFailed = false }
    }

    func toggle() {
        guard let scene, orientation != .unknown else { return }
        if original == nil { original = orientation; originalScene = scene }
        requestFailed = false
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation.isLandscape ? .portrait : .landscape)) { [weak self] _ in
            Task { @MainActor in self?.requestFailed = true }
        }
    }

    func restore() {
        guard let original else { return }
        self.original = nil
        originalScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .init(rawValue: 1 << original.rawValue)))
        originalScene = nil
    }
}

/// The phone's full-screen level owns a landscape mask only in its presenting
/// window scene. Keep the source window and the cover's lifetime independent.
@MainActor @Observable
public final class ToolboxLevelPhonePresentation {
    private enum Phase { case idle, waiting, landscape, unavailable }
    private static let owners = NSMapTable<UIWindowScene, ToolboxLevelPhonePresentation>.weakToWeakObjects()
    private weak var sourceScene: UIWindowScene?
    private weak var coverScene: UIWindowScene?
    private weak var presentationScene: UIWindowScene?
    private var original: UIInterfaceOrientation = .unknown
    private var phase = Phase.idle
    private var coverVisible = false
    private var requestID: UUID?
    private var timeout: Task<Void, Never>?

    public init() {}

    public static func orientationMask(for window: UIWindow?) -> UIInterfaceOrientationMask? {
        guard let scene = window?.windowScene, owners.object(forKey: scene) != nil else { return nil }
        return .landscape
    }

    public var sourceWindowAnchor: some View {
        LevelWindowReader { [weak self] scene, _ in self?.sourceScene = scene }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    public func prepare() {
        guard phase == .idle else { return }
        presentationScene = sourceScene
        original = sourceScene?.effectiveGeometry.interfaceOrientation ?? .unknown
        phase = .waiting
    }

    fileprivate var waiting: Bool { phase == .waiting }
    fileprivate var failed: Bool { phase == .unavailable }

    fileprivate func appeared() {
        coverVisible = true
        requestIfReady()
    }

    fileprivate func updateCover(_ scene: UIWindowScene?, _ orientation: UIInterfaceOrientation) {
        coverScene = scene
        guard let scene, phase != .idle else { return }
        if presentationScene == nil {
            presentationScene = scene
            original = orientation
        }
        guard scene === presentationScene else { return }
        if original == .unknown, requestID == nil, orientation != .unknown { original = orientation }
        if coverVisible, orientation.isLandscape {
            cancelRequest()
            phase = .landscape
            claimMask(in: scene)
        } else if phase == .landscape && orientation.isPortrait {
            phase = .unavailable
            releaseMask(in: scene)
        } else {
            requestIfReady()
        }
    }

    fileprivate func retry() {
        guard phase == .unavailable else { return }
        phase = .waiting
        requestIfReady()
    }

    fileprivate func requestIfReady() {
        guard coverVisible, phase == .waiting, requestID == nil,
              let scene = presentationScene, coverScene === scene,
              scene.activationState == .foregroundActive else { return }
        let orientation = scene.effectiveGeometry.interfaceOrientation
        if original == .unknown { original = orientation }
        claimMask(in: scene)
        if orientation.isLandscape {
            phase = .landscape
            return
        }
        let id = UUID()
        requestID = id
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.resolveRequest(id)
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { [weak self] _ in
            Task { @MainActor in self?.resolveRequest(id) }
        }
    }

    private func resolveRequest(_ id: UUID) {
        guard requestID == id, phase == .waiting, let scene = presentationScene else { return }
        cancelRequest()
        if scene.effectiveGeometry.interfaceOrientation.isLandscape {
            phase = .landscape
        } else {
            phase = .unavailable
            releaseMask(in: scene)
        }
    }

    public func finish() {
        guard phase != .idle else { return }
        let wasRequesting = requestID != nil
        cancelRequest()
        coverVisible = false
        phase = .idle
        let restore = original == .unknown ? .portrait : original
        original = .unknown
        coverScene = nil
        guard let scene = presentationScene else { return }
        presentationScene = nil
        let owner = Self.owners.object(forKey: scene)
        guard owner == nil || owner === self else { return }
        releaseMask(in: scene)
        if wasRequesting || scene.effectiveGeometry.interfaceOrientation != restore {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .init(rawValue: 1 << restore.rawValue)))
        }
    }

    private func cancelRequest() {
        timeout?.cancel()
        timeout = nil
        requestID = nil
    }

    private func claimMask(in scene: UIWindowScene) {
        guard Self.owners.object(forKey: scene) !== self else { return }
        Self.owners.setObject(self, forKey: scene)
        Self.invalidateControllers(in: scene)
    }

    private func releaseMask(in scene: UIWindowScene) {
        guard Self.owners.object(forKey: scene) === self else { return }
        Self.owners.removeObject(forKey: scene)
        Self.invalidateControllers(in: scene)
    }

    private static func invalidateControllers(in scene: UIWindowScene) {
        for window in scene.windows where !window.isHidden {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }
}

private struct LevelWindowReader: UIViewRepresentable {
    let update: @MainActor (UIWindowScene?, UIInterfaceOrientation) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.update = update
        view.report()
    }

    final class Probe: UIView {
        var update: (@MainActor (UIWindowScene?, UIInterfaceOrientation) -> Void)?
        private weak var lastScene: UIWindowScene?
        private var lastOrientation: UIInterfaceOrientation = .unknown
        private var observation: NSKeyValueObservation?

        override func didMoveToWindow() { super.didMoveToWindow(); report() }
        override func layoutSubviews() { super.layoutSubviews(); report() }

        func report() {
            let scene = window?.windowScene
            let orientation = scene?.effectiveGeometry.interfaceOrientation ?? .unknown
            let changedScene = scene !== lastScene
            guard let update, changedScene || orientation != lastOrientation else { return }
            if changedScene {
                observation = scene?.observe(\.effectiveGeometry, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor in self?.report() }
                }
            }
            lastScene = scene
            lastOrientation = orientation
            Task { @MainActor [weak self] in
                guard let self, scene === lastScene, orientation == lastOrientation else { return }
                update(scene, orientation)
            }
        }
    }
}

struct InstrumentLevelBarCanvas: View {
    let position: Double?
    let level: Bool
    let active: Bool

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let tubeHeight = min(size.height * 0.4, 56)
            let tube = CGRect(x: 8, y: center.y - tubeHeight / 2,
                              width: max(size.width - 16, 1), height: tubeHeight)
            let outline = Path(roundedRect: tube, cornerRadius: tubeHeight / 2)
            context.fill(outline, with: .color(.secondary.opacity(0.06)))
            context.stroke(outline, with: .color(.secondary.opacity(0.45)), lineWidth: 2)
            let bubbleWidth = min(tubeHeight * 1.3, tube.width * 0.25)
            for direction in [-1.0, 1.0] {
                let x = center.x + CGFloat(direction) * bubbleWidth * 0.65
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: tube.minY - 6))
                tick.addLine(to: CGPoint(x: x, y: tube.maxY + 6))
                context.stroke(tick, with: .color(.secondary.opacity(0.6)), lineWidth: 2)
            }
            let travel = max((tube.width - bubbleWidth) / 2 - 6, 0)
            let x = center.x + CGFloat(position ?? 0) * travel
            let bubble = Path(roundedRect: CGRect(x: x - bubbleWidth / 2, y: center.y - tubeHeight * 0.32,
                                                   width: bubbleWidth, height: tubeHeight * 0.64),
                              cornerRadius: tubeHeight * 0.32)
            let fill: Color = position == nil ? .secondary.opacity(0.4) : (level ? .green : .blue)
            context.fill(bubble, with: .color(fill.opacity(active || position != nil ? 0.95 : 0.5)))
            context.stroke(bubble, with: .color(.white.opacity(0.7)), lineWidth: 1.5)
        }
    }
}

struct InstrumentLevelBubbleCanvas: View {
    let bubble: (x: Double, y: Double)?
    let level: Bool
    let active: Bool

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 * 0.92
            let ring = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                              width: radius * 2, height: radius * 2))
            context.stroke(ring, with: .color(.secondary.opacity(0.45)), lineWidth: 2)
            let inner = Path(ellipseIn: CGRect(x: center.x - radius * 0.55, y: center.y - radius * 0.55,
                                               width: radius * 1.1, height: radius * 1.1))
            context.stroke(inner, with: .color(.secondary.opacity(0.2)), lineWidth: 1)
            for (dx, dy) in [(CGFloat(0), CGFloat(-1)), (0, 1), (-1, 0), (1, 0)] {
                let start = CGPoint(x: center.x + dx * radius * 0.9, y: center.y + dy * radius * 0.9)
                let end = CGPoint(x: center.x + dx * radius, y: center.y + dy * radius)
                var tick = Path(); tick.move(to: start); tick.addLine(to: end)
                context.stroke(tick, with: .color(.secondary.opacity(0.6)), lineWidth: 2)
            }
            let offset: CGSize
            if let bubble {
                offset = CGSize(width: bubble.x * radius * 0.78, height: -bubble.y * radius * 0.78)
            } else {
                offset = .zero
            }
            let bubbleCenter = CGPoint(x: center.x + offset.width, y: center.y + offset.height)
            let bubbleRadius = radius * 0.13
            let bubblePath = Path(ellipseIn: CGRect(x: bubbleCenter.x - bubbleRadius, y: bubbleCenter.y - bubbleRadius,
                                                    width: bubbleRadius * 2, height: bubbleRadius * 2))
            let fill: Color = bubble == nil ? .secondary.opacity(0.4) : (level ? .green : .blue)
            context.fill(bubblePath, with: .color(fill.opacity(active || bubble != nil ? 0.95 : 0.5)))
            context.stroke(bubblePath, with: .color(.white.opacity(0.7)), lineWidth: 1.5)
        }
    }
}
#endif

#if !os(iOS)
/// Shared polished placeholder for platforms without CoreMotion.
struct InstrumentUnavailableSurface<Content: View>: View {
    let title: String
    let message: String
    let systemImage: String
    @ViewBuilder let visual: Content

    init(title: String, message: String, systemImage: String,
         @ViewBuilder visual: () -> Content = { EmptyView() }) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.visual = visual()
    }

    var body: some View {
        VStack(spacing: 20) {
            visual
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(title).font(.title2.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}
#endif
