// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import FloeToolboxUtilities

public struct GPSSkyView: View {
    private let fix: ToolboxLocationFix?
    private let start: @MainActor () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @State private var sky: GPSSky?
    @State private var loading = false
    @State private var failure: GPSSky.Issue?
    @State private var refreshID = 0
    @State private var selected: Int?

    public init(fix: ToolboxLocationFix?, start: @escaping @MainActor () -> Void) {
        self.fix = fix
        self.start = start
    }

    private func t(_ zh: String, _ en: String) -> String { workbenchText(zh, en, locale) }

    public var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    content(at: context.date, size: geometry.size)
                }
            }
            .navigationTitle(t("GPS 天空图", "GPS sky"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("关闭", "Close")) { dismiss() }
                        .accessibilityIdentifier("toolbox.gpsSky.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(t("更新历书", "Refresh almanac"), systemImage: "arrow.clockwise") {
                        refreshID += 1
                    }
                    .disabled(loading)
                    .accessibilityIdentifier("toolbox.gpsSky.refresh")
                }
            }
            .task(id: refreshID) { await load(force: refreshID > 0) }
        }
        .accessibilityIdentifier("toolbox.gpsSky")
    }

    @ViewBuilder private func content(at now: Date, size: CGSize) -> some View {
        if phase == .active, let fix, fix.isFresh(at: now), let sky, sky.isCurrent(at: now),
           let satellites = try? sky.aboveHorizon(for: fix, at: now) {
            let focus = satellites.first { $0.id == selected } ?? satellites.first
            if size.width >= 660, size.width > size.height, !typeSize.isAccessibilitySize {
                HStack(spacing: 0) {
                    chart(satellites, focus: focus)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(12)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            heading(satellites.count)
                            if let focus { detail(focus) }
                            rows(satellites, focus: focus)
                            source(at: now)
                        }.padding()
                    }.frame(width: min(410, size.width * 0.47))
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        heading(satellites.count)
                        chart(satellites, focus: focus).frame(maxWidth: 470).frame(maxWidth: .infinity)
                        if let focus { detail(focus) }
                        rows(satellites, focus: focus)
                        source(at: now)
                    }.padding()
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 18) {
                    if phase != .active || fix?.isFresh(at: now) != true {
                        Image(systemName: "location.circle").font(.largeTitle).foregroundStyle(.tint)
                        Text(t("需要当前位置", "Current location needed")).font(.title2.bold())
                        Text(t("请开启定位或等待新的定位结果。坐标仅在本机用于计算。",
                               "Start location or wait for a fresh fix. Coordinates are used only on this device."))
                        Button(t("开始定位", "Start location"), action: start)
                            .buttonStyle(.borderedProminent).disabled(phase != .active)
                            .accessibilityIdentifier("toolbox.gpsSky.start")
                    } else if !loading {
                        Image(systemName: "antenna.radiowaves.left.and.right.slash").font(.largeTitle)
                        Text(t("暂无可用的 GPS 历书", "No usable GPS almanac")).font(.headline)
                    }
                    source(at: now)
                }
                .multilineTextAlignment(.center).padding(24)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func heading(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(t("预计地平线上方 \(count) 颗", "\(count) predicted above the horizon"))
                .font(.title2.bold()).monospacedDigit()
                .accessibilityIdentifier("toolbox.gpsSky.count")
            Text(t("按轨道推算，非接收机实测。未考虑建筑和地形遮挡。",
                   "Predicted from orbits, not measured by the receiver. Buildings and terrain may block the view."))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func chart(_ items: [GPSSky.Satellite], focus: GPSSky.Satellite?) -> some View {
        GPSSkyPlot(items: items, selected: focus?.id, pick: { selected = $0 })
            .aspectRatio(1, contentMode: .fit)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(t("正北朝上，中心为天顶，外圈为地平线。逐星数据见列表。",
                                  "North is up. The centre is overhead and the rim is the horizon. Values are in the list."))
    }

    private func angles(_ item: GPSSky.Satellite) -> String {
        let az = Int(item.azimuth.rounded()) % 360
        let el = Int(item.elevation.rounded())
        return t("方位 \(az)°   仰角 \(el)°", "Azimuth \(az)°   Elevation \(el)°")
    }

    private func detail(_ item: GPSSky.Satellite) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("PRN \(item.id)").font(.headline)
            Text(angles(item)).font(.title3.bold()).monospacedDigit()
            Text(t("中心是天顶，外圈是地平线。方位角从真北顺时针计算。",
                   "Centre: overhead. Rim: horizon. Azimuth runs clockwise from true north."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }

    private func rows(_ items: [GPSSky.Satellite], focus: GPSSky.Satellite?) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                Button {
                    selected = item.id
                } label: {
                    HStack {
                        Text("PRN \(item.id)").fontWeight(.semibold)
                        Spacer(minLength: 6)
                        Text(angles(item)).foregroundStyle(.secondary)
                        Image(systemName: "checkmark").foregroundStyle(.tint)
                            .opacity(item.id == focus?.id ? 1 : 0).accessibilityHidden(true)
                    }
                    .font(.subheadline.monospacedDigit()).frame(minHeight: 44)
                    .padding(.vertical, 2).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.id == focus?.id ? .isSelected : [])
                .accessibilityIdentifier("toolbox.gpsSky.prn.\(item.id)")
                Divider()
            }
        }
    }

    private func source(at now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading { ProgressView(t("正在更新 GPS 历书…", "Updating GPS almanac…")) }
            if let failure {
                Text(message(failure)).foregroundStyle(.primary)
                if sky?.isCurrent(at: now) == true {
                    Text(t("继续使用有效的本地历书。", "Using the valid local almanac."))
                }
            }
            if let sky {
                if !sky.isCurrent(at: now) {
                    Text(t("历书已超出有效期，已暂停预测。", "Almanac outside its validity window. Prediction paused."))
                        .foregroundStyle(.primary)
                }
                Text(t("获取时间 ", "Retrieved ") + sky.fetchedAt.formatted(date: .abbreviated, time: .shortened))
                Text(t("参考时刻 ", "Reference time ") + sky.epoch.formatted(date: .abbreviated, time: .shortened))
            }
            if !loading && (failure != nil || sky?.isCurrent(at: now) == false) {
                Button(t("重新获取历书", "Retry almanac download")) { refreshID += 1 }
                    .buttonStyle(.bordered).frame(minHeight: 44)
            }
            Text(t("CelesTrak · GPS YUMA 历书", "CelesTrak · GPS YUMA almanac"))
                .fontWeight(.semibold)
            Text(t("仅采用参考时刻前后 3.5 天内的健康卫星记录。更新历书不发送坐标。",
                   "Only healthy entries within 3.5 days of the reference time are used. Updates send no coordinates."))
        }
        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func message(_ issue: GPSSky.Issue) -> String {
        switch issue {
        case .expired: t("下载的历书不在有效期内，请检查系统时间或稍后重试。",
                         "Downloaded almanac outside its validity window. Check the clock or retry later.")
        case .invalidAlmanac: t("历书数据不完整或无效。", "The almanac is incomplete or invalid.")
        case .unavailable: t("无法获取历书，请检查网络。", "Can’t download the almanac. Check your connection.")
        case .noLocation: t("请等待新的定位结果。", "Waiting for a fresh location.")
        }
    }

    private func load(force: Bool) async {
        loading = true
        failure = nil
        let cached = await GPSSkyStore.shared.cached()
        guard !Task.isCancelled else { return }
        sky = cached
        if !force, let cached, cached.isCurrent(at: .now), (0..<21_600).contains(-cached.fetchedAt.timeIntervalSinceNow) {
            loading = false
            return
        }
        do {
            let next = try await GPSSkyStore.shared.refresh()
            guard !Task.isCancelled else { return }
            sky = next
        } catch {
            guard !Task.isCancelled else { return }
            failure = error as? GPSSky.Issue ?? .unavailable
        }
        loading = false
    }
}

private struct GPSSkyPlot: View {
    let items: [GPSSky.Satellite]
    let selected: Int?
    let pick: (Int) -> Void
    @Environment(\.locale) private var locale

    nonisolated private func point(_ item: GPSSky.Satellite, in size: CGSize) -> CGPoint {
        let radius = max(0, min(size.width, size.height) / 2 - 30)
        let distance = radius * (1 - item.elevation / 90)
        let radians = item.azimuth * .pi / 180
        return CGPoint(x: size.width / 2 + sin(radians) * distance, y: size.height / 2 - cos(radians) * distance)
    }

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = max(0, min(size.width, size.height) / 2 - 30)
            for ring in 1...3 {
                let r = radius * CGFloat(ring) / 3
                let circle = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                context.stroke(circle, with: .color(.white.opacity(ring == 3 ? 0.66 : 0.25)), lineWidth: 1)
            }
            let axes = locale.language.languageCode?.identifier == "zh" ? ["北", "东", "南", "西"] : ["N", "E", "S", "W"]
            for index in 0..<24 {
                let angle = Double(index) * .pi / 12
                func at(_ d: CGFloat) -> CGPoint {
                    CGPoint(x: center.x + sin(angle) * d, y: center.y - cos(angle) * d)
                }
                let major = index % 6 == 0
                var tick = Path()
                tick.move(to: major ? center : at(max(0, radius - 5)))
                tick.addLine(to: at(radius))
                context.stroke(tick, with: .color(.white.opacity(0.28)), lineWidth: 1)
                if major {
                    context.draw(Text(verbatim: axes[index / 6]).font(.system(size: 13, weight: .bold))
                        .foregroundColor(index == 0 ? .orange : .white), at: at(radius + 17))
                }
            }
            var labels: [CGRect] = []
            let ordered = items.filter { $0.id == selected } + items.filter { $0.id != selected }
            for item in ordered {
                let p = point(item, in: size)
                let rect = CGRect(x: p.x - 11, y: p.y - 11, width: 22, height: 22)
                // Never move the point to resolve label overlap. The full list
                // and selected value remain available for closely spaced PRNs.
                if labels.contains(where: { $0.intersects(rect) }) { continue }
                labels.append(rect)
                context.fill(Path(ellipseIn: rect), with: .color(item.id == selected ? .orange : .cyan))
                context.draw(Text(verbatim: String(item.id)).font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(.black), at: p)
            }
            for item in items {
                let p = point(item, in: size)
                if !labels.contains(where: { $0.contains(p) }) {
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(.cyan))
                }
            }
        }
        .background(Color(red: 0.045, green: 0.12, blue: 0.2), in: RoundedRectangle(cornerRadius: 22))
        .contentShape(Rectangle())
        .overlay {
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle()).onTapGesture { location in
                    func distance(_ item: GPSSky.Satellite) -> CGFloat {
                        let p = point(item, in: proxy.size)
                        return hypot(p.x - location.x, p.y - location.y)
                    }
                    if let closest = items.min(by: { distance($0) < distance($1) }), distance(closest) <= 22 {
                        pick(closest.id)
                    }
                }
            }
        }
    }
}
