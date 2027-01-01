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
    @State private var forceGPS = false
    @State private var selected: Int?
    private var showAll: Bool { filter != .gps }
    private let compass: @MainActor (Date) -> (degrees: Int, accuracy: Int)?
    @State private var highOnly = false
    @State private var catalogue: ActiveSky?
    @State private var prediction: Prediction?
    @State private var query = ""
    @State private var limit = 40
    @State private var filter: GPSSky.Filter
    @FocusState private var searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let gold = Color(red: 1, green: 0.79, blue: 0.4)
    private static let ice = Color(red: 0.45, green: 0.88, blue: 1)

    private struct Prediction {
        let date: Date
        let observer: ToolboxLocationFix
        let items: [GPSSky.Satellite]

        func matches(_ fix: ToolboxLocationFix, at time: Date) -> Bool {
            (0..<10).contains(time.timeIntervalSince(date)) &&
                abs(fix.latitude - observer.latitude) < 0.02 && abs(fix.longitude - observer.longitude) < 0.02
        }
    }

    private struct Tick: Equatable {
        let interval: Int
        let latitude, longitude: Int
        let source: Date
    }

    private func tick(_ now: Date) -> Tick? {
        guard showAll, phase == .active, let fix, fix.isFresh(at: now),
              let catalogue, catalogue.isCurrent(at: now) else { return nil }
        return Tick(interval: Int(now.timeIntervalSince1970 / 5), latitude: Int(fix.latitude * 100),
                    longitude: Int(fix.longitude * 100), source: catalogue.fetchedAt)
    }

    public init(fix: ToolboxLocationFix?, showAll: Bool = false,
                compass: @escaping @MainActor (Date) -> (degrees: Int, accuracy: Int)? = { _ in nil },
                start: @escaping @MainActor () -> Void) {
        self.fix = fix
        _filter = State(initialValue: showAll ? .all : .gps)
        self.compass = compass
        self.start = start
    }

    private func t(_ zh: String, _ en: String) -> String { workbenchText(zh, en, locale) }

    public var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let key = tick(context.date)
                    content(at: context.date, size: geometry.size)
                        .task(id: key) {
                            guard key != nil, let catalogue, let fix else { prediction = nil; return }
                            let now = Date.now
                            let items = try? await catalogue.aboveHorizon(for: fix, at: now)
                            guard !Task.isCancelled, let items else { return }
                            prediction = Prediction(date: now, observer: fix, items: items)
                        }
                }
            }
            .background {
                LinearGradient(colors: [Color(red: 0.052, green: 0.115, blue: 0.21),
                                        Color(red: 0.019, green: 0.043, blue: 0.098)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                scopes
            }
            .navigationTitle(t("卫星天空图", "Satellite sky"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("关闭", "Close")) { dismiss() }
                        .accessibilityIdentifier("toolbox.gpsSky.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(showAll ? t("更新轨道", "Update orbits") : t("更新历书", "Refresh almanac"), systemImage: "arrow.clockwise") {
                        forceGPS = !showAll
                        refreshID += 1
                    }
                    .disabled(loading)
                    .accessibilityIdentifier("toolbox.gpsSky.refresh")
                }
            }
            .onChange(of: filter) { _, _ in
                selected = nil
                query = ""
                limit = 40
                searching = false
            }
            .onChange(of: showAll) { _, _ in
                forceGPS = false
                prediction = nil
                failure = nil
                refreshID += 1
            }
            .task(id: refreshID) {
                if showAll { await loadActive() }
                else { await load(force: forceGPS) }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Self.ice)
        .accessibilityIdentifier("toolbox.gpsSky")
    }

    @ViewBuilder private func content(at now: Date, size: CGSize) -> some View {
        if let satellites = visibleItems(at: now) {
            let matches = filter.matches(satellites, query: query, highOnly: highOnly)
            let focus = selected == nil ? matches.first : matches.first { $0.id == selected }
            let wide = (size.width >= 700 || (size.width >= 550 && size.width > size.height)) && !typeSize.isAccessibilitySize
            ScrollViewReader { reader in
                HStack(spacing: 0) {
                    if wide {
                        chart(matches, focus: focus, reader: reader)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(6)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            heading(matches.count)
                                .id("sky.summary")
                            if let focus { detail(focus, at: now) }
                            else if let selected {
                                Button(t("目标 \(selected) 已不在当前范围，重新选择", "Target \(selected) out of range · Select another")) {
                                    self.selected = nil
                                }.frame(minHeight: 44)
                            }
                            if !wide {
                                chart(matches, focus: focus, reader: reader)
                                    .frame(maxWidth: min(540, max(235, size.height * 0.49)))
                                    .frame(maxWidth: .infinity)
                            }
                            filters
                            if matches.isEmpty {
                                Text(t("没有匹配的卫星", "No matching satellites"))
                                    .foregroundStyle(.secondary).padding(.vertical)
                            }
                            Text(t("图心为天顶，外圈为地平线。轨道推算，非接收信号。", "Centre overhead, rim at horizon. Predicted positions, not signal locks."))
                                .font(.footnote).foregroundStyle(.secondary)
                            rows(matches, focus: focus) { select($0, reader: reader) }
                            source(at: now)
                        }
                        .frame(maxWidth: 690)
                        .padding(.horizontal).padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .frame(width: wide ? min(430, size.width * 0.47) : nil)
                    .onChange(of: filter) { _, _ in reader.scrollTo("sky.summary", anchor: .top) }
                    .onChange(of: highOnly) { _, _ in reader.scrollTo("sky.summary", anchor: .top) }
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
                            .buttonStyle(.borderedProminent).foregroundStyle(.black).disabled(phase != .active)
                            .accessibilityIdentifier("toolbox.gpsSky.start")
                    } else if showAll, catalogue?.isCurrent(at: now) == true {
                        ProgressView(t("正在计算卫星位置…", "Calculating positions…"))
                    } else if !loading {
                        Image(systemName: "antenna.radiowaves.left.and.right.slash").font(.largeTitle)
                        Text(showAll ? t("暂无可用的轨道数据", "No current orbits") : t("暂无可用的 GPS 历书", "No usable GPS almanac")).font(.headline)
                    }
                    source(at: now)
                }
                .multilineTextAlignment(.center).padding(24)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func visibleItems(at now: Date) -> [GPSSky.Satellite]? {
        guard phase == .active, let fix, fix.isFresh(at: now) else { return nil }
        if showAll {
            guard catalogue?.isCurrent(at: now) == true, let prediction, prediction.matches(fix, at: now) else { return nil }
            return prediction.items
        }
        return try? sky?.aboveHorizon(for: fix, at: now)
    }

    private func heading(_ count: Int) -> some View {
        let countText = String(count) + (highOnly ? " (≥45°)" : "")
        return HStack(alignment: .firstTextBaseline) {
            Text(t("\(label(filter)) · 预计 \(countText)", "\(label(filter)) · \(countText) predicted"))
                .font(.headline).monospacedDigit()
                .accessibilityIdentifier("toolbox.gpsSky.count")
            Spacer(minLength: 4)
            if showAll, let prediction {
                Text(prediction.date.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit()).foregroundStyle(Self.ice)
            }
        }
    }

    private func label(_ kind: GPSSky.Filter) -> String {
        switch kind {
        case .gps: "GPS"
        case .glonass: "GLONASS"
        case .beidou: t("北斗", "BeiDou")
        case .galileo: "Galileo"
        case .oneWeb: "OneWeb"
        case .stations: t("空间站", "Stations")
        case .regional: "QZSS / NavIC"
        case .all: t("全部", "All")
        case .high: t("仰角 ≥45°", "Elevation ≥45°")
        case .starlink: t("星链", "Starlink")
        case .other: t("非星链", "Non-Starlink")
        }
    }

    private var scopes: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach([GPSSky.Filter.gps, .glonass, .beidou, .starlink, .galileo,
                                 .all, .other, .oneWeb, .stations, .regional], id: \.self) { kind in
                            Button { filter = kind } label: {
                                Text(label(kind)).font(.subheadline.weight(.semibold))
                                    .foregroundStyle(filter == kind ? Color.black : Self.ice)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(filter == kind ? Self.ice : Color.white.opacity(0.08), in: Capsule())
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(filter == kind ? .isSelected : [])
                            .accessibilityIdentifier("toolbox.gpsSky.group.\(kind)")
                            .id(kind)
                        }
                    }
                }
                .onChange(of: filter, initial: true) { _, value in
                    proxy.scrollTo(value, anchor: value == .gps ? .leading : .center)
                }
                .accessibilityIdentifier("toolbox.gpsSky.scope")
            }
            Menu {
                Picker(t("卫星系统", "Constellation"), selection: $filter) {
                    ForEach(GPSSky.Filter.allCases.filter { $0 != .high }, id: \.self) { kind in
                        Text(label(kind)).tag(kind)
                    }
                }
                Toggle(label(.high), isOn: $highOnly)
            } label: {
                Image(systemName: highOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .font(.title2).frame(width: 44, height: 44)
            }
            .accessibilityLabel(t("筛选卫星", "Filter satellites"))
            .accessibilityIdentifier("toolbox.gpsSky.filter")
        }
        .onChange(of: highOnly) { _, _ in limit = 40; selected = nil }
        .padding(.leading, 12).padding(.trailing, 4)
    }

    private var filters: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(showAll ? t("卫星名称或编号", "Name or NORAD number") : t("搜索 GPS 编号", "Search GPS PRN"), text: $query)
                .textFieldStyle(.plain).focused($searching)
                .autocorrectionDisabled()
                .onChange(of: query) { _, _ in limit = 40; selected = nil }
                .accessibilityIdentifier("toolbox.gpsSky.find")
            if !query.isEmpty {
                Button(t("清空", "Clear"), systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
            }
            Button { highOnly.toggle() } label: {
                Text("≥45°").font(.subheadline.weight(.semibold)).monospacedDigit()
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(highOnly ? Self.ice.opacity(0.2) : .clear, in: Capsule())
                    .frame(minHeight: 44)
            }
            .accessibilityLabel(label(.high))
            .accessibilityAddTraits(highOnly ? .isSelected : [])
        }
        .padding(.horizontal, 12).frame(minHeight: 46)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }

    private func select(_ id: Int, reader: ScrollViewProxy) {
        selected = id
        searching = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.23)) {
            reader.scrollTo("sky.summary", anchor: .top)
        }
    }

    private func chart(_ items: [GPSSky.Satellite], focus: GPSSky.Satellite?, reader: ScrollViewProxy) -> some View {
        GPSSkyPlot(items: items, selected: focus?.id, pick: { select($0, reader: reader) })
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

    private func detail(_ item: GPSSky.Satellite, at now: Date) -> some View {
        let direction = ["北","东北","东","东南","南","西南","西","西北"]
        let compass = ["N","NE","E","SE","S","SW","W","NW"]
        let bearing = t(direction[item.octant], compass[item.octant])
        let heading = self.compass(now)
        let turn = heading.map { item.turn(from: $0.degrees) }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Image(systemName: "location.north.fill")
                    .rotationEffect(.degrees(turn.map(Double.init) ?? item.azimuth))
                    .foregroundStyle(Self.gold)
                    .frame(width: 34, height: 34)
                    .background(Self.gold.opacity(0.12), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name ?? "PRN \(item.id)").font(.headline)
                    if item.name != nil {
                        Text("NORAD \(String(item.id))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            Text(bearing + "   " + angles(item)).font(.title3.bold()).monospacedDigit()
                .foregroundStyle(Self.gold)
            if let heading, let turn {
                let hint = abs(turn) <= max(3, heading.accuracy) ? t("方向接近", "Near target") :
                    (turn < 0 ? t("向左转 \(-turn)°", "Turn left \(-turn)°") : t("向右转 \(turn)°", "Turn right \(turn)°"))
                Text(t("平放 · \(hint) · 精度 ±\(heading.accuracy)°", "Hold flat · \(hint) · ±\(heading.accuracy)°"))
                    .font(.subheadline.weight(.medium)).foregroundStyle(Self.ice)
            } else {
                Text(t("真北朝上 · 平放设备，按方位角对星", "North up · Hold flat and use the azimuth"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("toolbox.gpsSky.focus")
    }

    private func rows(_ results: [GPSSky.Satellite], focus: GPSSky.Satellite?,
                      pick: @escaping (Int) -> Void) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(results.prefix(limit)) { item in
                Button {
                    pick(item.id)
                } label: {
                    HStack {
                        Circle().fill(item.id == focus?.id ? Self.gold : (item.isStarlink ? Color.blue : Self.ice))
                            .frame(width: 7, height: 7).accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text(item.name ?? "PRN \(item.id)").fontWeight(.semibold)
                            if item.name != nil { Text("NORAD \(String(item.id))").font(.caption) }
                        }
                        Spacer(minLength: 6)
                        Text(angles(item)).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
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
            if results.count > limit {
                Button(t("显示更多", "Show more")) { limit += 40 }.frame(minHeight: 44)
            }
        }
    }

    private func loadActive() async {
        loading = true
        failure = nil
        let cached = await ActiveSkyStore.shared.cached()
        guard !Task.isCancelled else { return }
        catalogue = cached
        do {
            let value = try await ActiveSkyStore.shared.refresh()
            guard !Task.isCancelled else { return }
            catalogue = value
        } catch {
            guard !Task.isCancelled else { return }
            failure = error as? GPSSky.Issue ?? .unavailable
        }
        loading = false
    }

    @ViewBuilder private func source(at now: Date) -> some View {
        if showAll {
            VStack(alignment: .leading, spacing: 8) {
                if loading { ProgressView(t("正在获取卫星目录…", "Loading satellite catalogue…")) }
                if failure != nil {
                    Text(t("轨道更新未完成，请稍后重试。", "Orbit update unavailable. Try again later."))
                }
                if let catalogue {
                    Text(t("获取时间 ", "Retrieved ") + catalogue.fetchedAt.formatted(date: .abbreviated, time: .shortened))
                    if !catalogue.isCurrent(at: now) { Text(t("目录已过期", "Catalogue expired")) }
                }
                if !loading && (failure != nil || catalogue?.isCurrent(at: now) == false) {
                    Button(t("重试", "Retry")) { refreshID += 1 }.buttonStyle(.bordered).frame(minHeight: 44)
                }
                Text(t("星链为蓝色，其他卫星为青色。", "Blue for Starlink, cyan for other satellites."))
                Text("CelesTrak · GP Active · SGP4").fontWeight(.semibold)
                Text(t("仅显示公开目录中轨道数据有效、位于当地地平线以上的卫星。每 5 秒推算一次，目录每 2 小时可更新，下载不发送坐标。",
                       "Shows satellites in the public active catalogue above your horizon with valid orbits. Predictions every 5 seconds. Catalogue updates at most every 2 hours without sending your coordinates."))
            }
            .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            almanac(at: now)
        }
    }

    private func almanac(at now: Date) -> some View {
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
                Button(t("重新获取历书", "Retry almanac download")) { forceGPS = true; refreshID += 1 }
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
            guard radius > 4 else { return }
            let gold = Color(red: 1, green: 0.79, blue: 0.4)
            let ice = Color(red: 0.45, green: 0.88, blue: 1)
            func disc(_ p: CGPoint, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            }
            context.fill(disc(center, radius), with: .radialGradient(Gradient(colors: [
                Color(red: 0.075, green: 0.20, blue: 0.31),
                Color(red: 0.023, green: 0.078, blue: 0.17), ice.opacity(0.16)]),
                center: center, startRadius: 0, endRadius: radius))
            for ring in 1...3 {
                let r = radius * CGFloat(ring) / 3
                context.stroke(disc(center, r), with: .color(ice.opacity(ring == 3 ? 0.6 : 0.28)), lineWidth: 1)
                if ring != 3 && radius > 110 {
                    let labelPoint = CGPoint(x: center.x - r * 0.71, y: center.y + r * 0.71)
                    context.draw(Text(verbatim: ring == 1 ? "60°" : "30°")
                        .font(.system(size: 11, weight: .medium)).foregroundColor(.white.opacity(0.73)), at: labelPoint)
                }
            }
            let axes = locale.language.languageCode?.identifier == "zh" ? ["北", "东", "南", "西"] : ["N", "E", "S", "W"]
            for index in 0..<72 {
                let angle = Double(index) * .pi / 36
                func at(_ d: CGFloat) -> CGPoint {
                    CGPoint(x: center.x + sin(angle) * d, y: center.y - cos(angle) * d)
                }
                let major = index % 18 == 0
                var tick = Path()
                tick.move(to: major ? center : at(radius + 2))
                tick.addLine(to: at(radius + (index % 3 == 0 ? 8 : 4)))
                context.stroke(tick, with: .color(ice.opacity(major ? 0.28 : 0.48)), lineWidth: 1)
                if major {
                    context.draw(Text(verbatim: axes[index / 18]).font(.system(size: 14, weight: .bold))
                        .foregroundColor(index == 0 ? gold : .white), at: at(radius + 19))
                }
            }
            if let focus = items.first(where: { $0.id == selected }) {
                let angle = focus.azimuth * .pi / 180
                let edge = CGPoint(x: center.x + radius * sin(angle), y: center.y - radius * cos(angle))
                var ray = Path()
                ray.move(to: center)
                ray.addLine(to: edge)
                context.stroke(ray, with: .color(gold.opacity(0.86)), style: StrokeStyle(lineWidth: 1.3, dash: [4, 4]))
                context.fill(disc(edge, 3), with: .color(gold))
            }
            if items.first?.name != nil {
                var constellation = Path(), others = Path()
                let dot = min(2.4, max(1.25, radius / 107))
                for item in items {
                    let p = point(item, in: size)
                    if item.isStarlink { constellation.addPath(disc(p, dot * 0.77)) }
                    else { others.addPath(disc(p, dot)) }
                }
                context.fill(constellation, with: .color(Color(red: 0.36, green: 0.62, blue: 1).opacity(0.8)))
                context.fill(others, with: .color(ice))
                if let focus = items.first(where: { $0.id == selected }) {
                    let p = point(focus, in: size)
                    context.fill(disc(p, 12), with: .color(.black.opacity(0.8)))
                    context.stroke(disc(p, 10), with: .color(gold), lineWidth: 1.7)
                    context.fill(disc(p, 4), with: .color(gold))
                    if radius > 96, let name = focus.name {
                        let short = name.components(separatedBy: " (").first ?? name
                        let title = short.count > 18 ? String(short.prefix(17)) + "…" : short
                        let text = context.resolve(Text(verbatim: title).font(.system(size: 12, weight: .semibold)).foregroundColor(gold))
                        let dim = text.measure(in: CGSize(width: radius * 1.45, height: 38))
                        let half = dim.width / 2 + 9
                        let x = max(center.x - radius + half, min(center.x + radius - half, p.x + (p.x > center.x ? -46 : 46)))
                        let y = p.y + (p.y > center.y ? -38 : 38)
                        var line = Path()
                        line.move(to: p)
                        line.addLine(to: CGPoint(x: x, y: y))
                        context.stroke(line, with: .color(gold.opacity(0.68)), lineWidth: 1)
                        let label = CGRect(x: x - half, y: y - dim.height / 2 - 5, width: 2 * half, height: dim.height + 10)
                        context.fill(Path(roundedRect: label, cornerRadius: 8), with: .color(Color(red: 0.15, green: 0.13, blue: 0.10)))
                        context.draw(text, in: label.insetBy(dx: 8, dy: 4))
                    }
                }
                return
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
                context.fill(Path(ellipseIn: rect), with: .color(item.id == selected ? gold : ice))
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
