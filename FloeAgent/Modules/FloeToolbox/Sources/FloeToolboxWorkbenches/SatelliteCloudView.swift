// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import MapKit
import ImageIO
import FloeToolboxUtilities

private struct CloudFrame: Sendable {
    let observation: HimawariObservation
    let images: [URL: CGImage]
}

/// Fetch only on explicit use. A failed tile never replaces a complete frame.
private actor CloudFeed {
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 4
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    private static func read(_ url: URL, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        let limit = 128 * 1024
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    func recent() async throws -> [HimawariObservation] {
        try HimawariObservation.timeline(await Self.read(HimawariObservation.index, session: session))
    }

    func load(_ observation: HimawariObservation) async throws -> CloudFrame {
        let tiles = observation.tiles
        let images = try await withThrowingTaskGroup(of: (URL, CGImage).self) { group in
            for tile in tiles {
                group.addTask { [session] in
                    let data = try await Self.read(tile.url, session: session)
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          CGImageSourceGetType(source) as String? == "public.jpeg",
                          CGImageSourceGetStatus(source) == .statusComplete,
                          let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                          fields[kCGImagePropertyPixelWidth] as? Int == 256,
                          fields[kCGImagePropertyPixelHeight] as? Int == 256,
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    return (tile.url, image)
                }
            }
            var result = [URL: CGImage]()
            for try await (url, image) in group { result[url] = image }
            return result
        }
        return CloudFrame(observation: observation, images: images)
    }
}

struct SatelliteCloudView: View {
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    let fix: ToolboxLocationFix?
    @State private var feed = CloudFeed()
    @State private var times: [HimawariObservation] = []
    @State private var frame: CloudFrame?
    @State private var opacity = 0.74
    @State private var selection: HimawariObservation?
    @State private var refresh = UUID()
    @State private var loading = true
    @State private var failed = false
    private func t(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zh : en
    }

    private var local: ToolboxLocationFix? {
        guard let fix, HimawariObservation.contains(latitude: fix.latitude, longitude: fix.longitude) else { return nil }
        return fix
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let wide = proxy.size.width > 560 && proxy.size.width > proxy.size.height
                let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    CloudMap(frame: frame, fix: local, opacity: opacity)
                        .overlay(alignment: .topLeading) {
                            if loading { ProgressView().padding(12).background(.regularMaterial, in: Circle()).padding() }
                        }
                    ScrollView {
                        controls.padding()
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: wide ? min(proxy.size.width * 0.44, 335) : nil,
                           height: wide ? nil : min(proxy.size.height * 0.48, size.isAccessibilitySize ? 360 : 222))
                }
            }
            .navigationTitle(t("卫星云图", "Satellite clouds"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } }
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("刷新至最新观测", "Refresh to latest"), systemImage: "arrow.clockwise") {
                        selection = nil
                        refresh = UUID()
                    }
                }
            }
        }
        .task(id: refresh) {
            let ticket = refresh
            loading = true
            failed = false
            do {
                let options: [HimawariObservation]
                if selection == nil { options = try await feed.recent() } else { options = times }
                guard let target = selection ?? options.first else { throw URLError(.resourceUnavailable) }
                let next = try await feed.load(target)
                guard ticket == refresh, !Task.isCancelled else { return }
                frame = next
                times = options
            } catch {
                guard ticket == refresh, !Task.isCancelled else { return }
                failed = true
            }
            loading = false
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if failed {
                Button {
                    refresh = UUID()
                } label: {
                    Label(frame == nil ? t("云图载入失败，重试", "Clouds unavailable. Retry")
                        : t("更新失败，仍显示上一幅。重试", "Update failed. Previous image shown. Retry"),
                          systemImage: "arrow.clockwise")
                }
            }
            if let observed = frame?.observation {
                HStack {
                    Text(observed.date.formatted(date: .abbreviated, time: .shortened)).font(.headline).monospacedDigit()
                    Spacer()
                    Menu {
                        ForEach(times) { time in
                            Button {
                                selection = time
                                refresh = UUID()
                            } label: {
                                let title = time.date.formatted(date: .abbreviated, time: .shortened)
                                if time == observed { Label(title, systemImage: "checkmark") } else { Text(title) }
                            }
                        }
                    } label: {
                        Label(t("时次", "Time"), systemImage: "clock.arrow.circlepath")
                    }.frame(minHeight: 44)
                }
                TimelineView(.periodic(from: .now, by: 60)) { tick in
                    if tick.date.timeIntervalSince(observed.date) > 3600 {
                        Text(t("历史观测", "Historical observation")).font(.caption.bold()).foregroundStyle(.orange)
                    }
                }
                Slider(value: $opacity, in: 0...1) {
                    Text(t("云图不透明度", "Cloud opacity"))
                } minimumValueLabel: { Image(systemName: "map") } maximumValueLabel: { Image(systemName: "cloud.fill") }
            }
            Text(t("亚太地区 · 红外观测，时间按本地显示", "Asia-Pacific · Infrared · Local time"))
            if fix != nil && local == nil {
                Text(t("定位点在云图范围外，已显示亚太区域。", "Location outside coverage. Showing Asia-Pacific."))
            }
            Link(t("云图拼接自日本气象厅 · 向日葵", "Himawari mosaic from JMA"),
                 destination: URL(string: "https://www.jma.go.jp/bosai/map.html#contents=himawari")!)
        }.font(.subheadline)
    }
}

// One overlay per tile keeps map rectangles on the correct side of the date line.
private final class CloudImage: NSObject, MKOverlay {
    let image: CGImage
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D { MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate }

    init(tile: HimawariObservation.Tile, image: CGImage) {
        self.image = image
        let edge = MKMapSize.world.width / 8
        boundingMapRect = MKMapRect(x: Double(tile.x) * edge, y: Double(tile.y) * edge, width: edge, height: edge)
    }
}

private final class CloudRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let cloud = overlay as? CloudImage else { return }
        let area = rect(for: cloud.boundingMapRect)
        context.saveGState()
        context.translateBy(x: area.minX, y: area.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(cloud.image, in: CGRect(origin: .zero, size: area.size))
        context.restoreGState()
    }
}

private struct CloudMap: UIViewRepresentable {
    let frame: CloudFrame?
    let fix: ToolboxLocationFix?
    let opacity: Double

    final class Coordinator: NSObject, MKMapViewDelegate {
        var opacity: CGFloat = 0
        var time: String?
        let observer = MKPointAnnotation()
        func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
            let renderer = CloudRenderer(overlay: overlay)
            renderer.alpha = opacity
            return renderer
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.isPitchEnabled = false
        map.isRotateEnabled = false
        map.pointOfInterestFilter = .excludingAll
        let center = CLLocationCoordinate2D(latitude: fix?.latitude ?? 25, longitude: fix?.longitude ?? 128)
        map.setRegion(MKCoordinateRegion(center: center, latitudinalMeters: 5_200_000, longitudinalMeters: 5_200_000), animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let owner = context.coordinator
        let pin = owner.observer
        if let fix {
            pin.coordinate = .init(latitude: fix.latitude, longitude: fix.longitude)
            if !map.annotations.contains(where: { $0 === pin }) { map.addAnnotation(pin) }
        } else {
            map.removeAnnotation(pin)
        }
        guard let frame else { return }
        if owner.time != frame.observation.id {
            map.removeOverlays(map.overlays)
            owner.time = frame.observation.id
            let images = frame.observation.tiles.compactMap { tile in
                frame.images[tile.url].map { CloudImage(tile: tile, image: $0) }
            }
            map.addOverlays(images, level: .aboveRoads)
        }
        if owner.opacity != opacity {
            owner.opacity = opacity
            for overlay in map.overlays { map.renderer(for: overlay)?.alpha = opacity }
        }
    }
}
#endif
