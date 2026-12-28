// SPDX-License-Identifier: MPL-2.0
import Foundation
#if os(iOS)
import FloeBuildingResources
#endif

private final class BuildingAssetRequest: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Anonymous, length-limited transfer shared with the existing Poly Haven
/// importer. Callers verify the content against their own immutable pins.
actor BuildingAssetTransport {
    static let shared = BuildingAssetTransport()
    private let configuration: URLSessionConfiguration
    private let thumbnails: URL
    private var routes: BuildingFurnitureCollection.Routes?
    static let updateURL = URL(string: "https://raw.githubusercontent.com/JiangNanGenius/floe-building-library/main/routes.json")!
    private var routeFile: URL { thumbnails.appendingPathComponent("routes.json") }
    private var retryAfter: Date?
    private var refresh: Task<Void, Never>?

    init(configuration: URLSessionConfiguration = .ephemeral,
         thumbnails: URL = URL.cachesDirectory.appending(path: "Building/Thumbnails"),
         routes: BuildingFurnitureCollection.Routes? = nil) {
        self.configuration = configuration
        self.thumbnails = thumbnails
        #if os(iOS)
        self.routes = routes ?? (try? BuildingResourceCatalog.collectionDirectory())
            .flatMap { BuildingFurnitureCollection.readRoutes(in: $0) }
        #else
        self.routes = routes
        #endif
    }

    /// The first visit restores the last verified delta. The service owns the
    /// request so closing the picker never interrupts a shared refresh.
    func refreshAddressesIfNeeded(for catalog: BuildingFurnitureCollection) async {
        if let refresh { await refresh.value; return }
        let now = Date()
        if let retryAfter {
            if now < retryAfter { return }
        } else if let meta = try? routeFile.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey,
                                                                    .isRegularFileKey, .isSymbolicLinkKey]),
                  meta.isRegularFile == true, meta.isSymbolicLink != true,
                  let size = meta.fileSize, size <= BuildingFurnitureCollection.routeLimit,
                  let data = try? Data(contentsOf: routeFile), let saved = catalog.verifiedRoutes(data) {
            routes = saved
            if let date = meta.contentModificationDate, (0..<86_400).contains(now.timeIntervalSince(date)) {
                retryAfter = date.addingTimeInterval(86_400)
                return
            }
        }
        let job = Task {
            retryAfter = now.addingTimeInterval(3_600)
            guard let data = try? await transfer(Self.updateURL, size: BuildingFurnitureCollection.routeLimit,
                                                 exact: false, progress: nil),
                  let verified = catalog.verifiedRoutes(data) else { return }
            do {
                try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
                try data.write(to: routeFile, options: .atomic)
                routes = verified
                retryAfter = now.addingTimeInterval(86_400)
            } catch {
                // Keep the previous usable routes when the cache cannot be updated.
            }
        }
        refresh = job
        await job.value
        refresh = nil
    }

    func preview(_ item: BuildingFurnitureCollection.Item) async throws -> Data {
        try Task.checkCancellation()
        let file = thumbnails.appendingPathComponent(item.icon.hash)
        if let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
           values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == item.icon.size,
           let data = try? Data(contentsOf: file), item.icon.accepts(data) { return data }
        let data = try await fetch(item, preview: true)
        try Task.checkCancellation()
        try? FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        return data
    }

    func fetch(_ item: BuildingFurnitureCollection.Item, preview: Bool,
               progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> Data {
        let pin = preview ? item.icon : item.model
        let original = preview ? item.thumbnail : item.source
        var targets = [original]
        if let alternate = routes?.alternative(for: item, preview: preview) {
            targets.insert(alternate, at: 0)
        }
        for url in targets {
            do {
                let data = try await download(url, size: pin.size, progress: progress)
                guard pin.accepts(data) else { throw CocoaError(.fileReadCorruptFile) }
                return data
            } catch {
                try Task.checkCancellation()
                if url == original { throw error }
            }
        }
        throw URLError(.badServerResponse)
    }

    func download(_ url: URL, size: Int, progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> Data {
        try await transfer(url, size: size, exact: true, progress: progress)
    }

    private func transfer(_ url: URL, size: Int, exact: Bool,
                          progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> Data {
        try Task.checkCancellation()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = exact ? 25 : 10
        configuration.timeoutIntervalForResource = exact ? 90 : 20
        let session = URLSession(configuration: configuration, delegate: BuildingAssetRequest(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, result) = try await session.bytes(from: url)
        guard let response = result as? HTTPURLResponse, response.statusCode == 200,
              response.url == url,
              response.expectedContentLength < 0 || (exact ? response.expectedContentLength == Int64(size)
                                                         : response.expectedContentLength <= Int64(size))
        else { throw URLError(.badServerResponse) }
        var data = Data()
        data.reserveCapacity(size)
        for try await byte in stream {
            if data.count.isMultiple(of: 8192) { try Task.checkCancellation() }
            guard data.count < size else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
            if let progress, data.count.isMultiple(of: 32_768) {
                await progress(Double(data.count) / Double(size))
            }
        }
        guard !exact || data.count == size else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        return data
    }
}
