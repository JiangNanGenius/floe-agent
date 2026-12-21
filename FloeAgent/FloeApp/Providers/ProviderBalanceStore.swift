// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) || FLOE_UNIFIED_MAC
import Foundation
import SwiftUI
import CryptoKit
import FloeCore
#if !FLOE_UNIFIED_MAC
import FloeSync
#endif
import FloeProviders

enum BalanceIssue: Error, Equatable, Sendable {
    case credentials, forbidden, unsupported, offline, limited(TimeInterval)
}

private final class BalanceNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum BalanceHTTP {
    static func fetch(_ method: BalanceMethod, _ base: URL, _ key: String,
                      protocols: [AnyClass]? = nil) async throws -> [BalanceItem] {
        let url = try method.endpoint(for: base)
        guard base.scheme?.lowercased() == "https", base.host?.lowercased() == url.host?.lowercased(),
              url.scheme == "https", (base.port ?? 443) == (url.port ?? 443),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw BalanceIssue.unsupported
        }
        guard !key.isEmpty, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw BalanceIssue.credentials
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue(method.rawAuthorization ? key : "Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        if let protocols { config.protocolClasses = protocols }
        let session = URLSession(configuration: config, delegate: BalanceNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw BalanceIssue.unsupported }
        switch http.statusCode {
        case 200:
            guard http.expectedContentLength <= 262144 else { throw BalanceIssue.unsupported }
        case 401: throw BalanceIssue.credentials
        case 403: throw BalanceIssue.forbidden
        case 429,503:
            let value = http.value(forHTTPHeaderField: "Retry-After") ?? ""
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            let delay = TimeInterval(value) ?? formatter.date(from: value)?.timeIntervalSinceNow ?? 300
            throw BalanceIssue.limited(delay.isFinite ? max(30, delay) : 300)
        case 500...599: throw BalanceIssue.offline
        default: throw BalanceIssue.unsupported
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < 262144 else { throw BalanceIssue.unsupported }
            data.append(byte)
        }
        try Task.checkCancellation()
        do {
            let rows = try method.parse(data, for: base)
            guard !rows.isEmpty, rows.count <= 128 else { throw BalanceIssue.unsupported }
            return rows
        } catch BalanceError.rejected { throw BalanceIssue.forbidden }
        catch { throw BalanceIssue.unsupported }
    }
}

@MainActor
final class ProviderBalanceStore: ObservableObject {
    struct Entry {
        var items: [BalanceItem] = []
        var observed: Date?
        var issue: BalanceIssue?
        var next = Date.distantPast
        var last = Date.distantPast
        var busy = false
        var stale: Bool {
            issue != nil || (observed?.timeIntervalSinceNow ?? 0) < -600 ||
                items.contains { ($0.resetAt?.timeIntervalSinceNow ?? 1) <= 0 }
        }
    }
    #if !FLOE_UNIFIED_MAC
    static let shared = ProviderBalanceStore()
    #endif
    private let defaults: UserDefaults
    private let read: @Sendable (ProviderProfile) async throws -> Data
    private let request: @Sendable (BalanceMethod, URL, String) async throws -> [BalanceItem]
    @Published private(set) var entries: [UUID: Entry] = [:]
    @Published private var methods: [String: String]
    @Published var hidden: Bool { didSet { defaults.set(hidden, forKey: "balance.hidden") } }
    private var currentBindings: [UUID: String]?
    private var operations: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: UUID] = [:]
    private var fingerprints: [UUID: SHA256.Digest] = [:]
    private static let preference = "balance.methods.v1"

    #if !FLOE_UNIFIED_MAC
    convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, read: { p in
            guard p.secretRef != nil else { throw BalanceIssue.credentials }
            return try await KeychainSecretStore().readSecret(scope: .provider(p.id))
        })
    }
    #endif

    init(defaults: UserDefaults = .standard,
         read: @escaping @Sendable (ProviderProfile) async throws -> Data,
         request: @escaping @Sendable (BalanceMethod, URL, String) async throws -> [BalanceItem] = {
             try await BalanceHTTP.fetch($0, $1, $2)
         }) {
        self.defaults = defaults
        self.read = read
        self.request = request
        methods = defaults.dictionary(forKey: Self.preference) as? [String: String] ?? [:]
        hidden = defaults.bool(forKey: "balance.hidden")
    }

    // Opt-in belongs to one exact saved origin/path. Never persist the URL or the key.
    private func binding(_ p: ProviderProfile) -> String {
        let bytes = Data((p.baseURL.absoluteString + "|" + (p.secretRef?.keychainAccount ?? "")).utf8)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func method(_ p: ProviderProfile) -> BalanceMethod? {
        guard let saved = methods[p.id.uuidString], saved.hasPrefix(binding(p) + "|"),
              currentBindings == nil || currentBindings?[p.id] == binding(p) else { return nil }
        return BalanceMethod(rawValue: String(saved.dropFirst(65)))
    }

    func set(_ value: BalanceMethod?, for p: ProviderProfile) {
        guard currentBindings == nil || currentBindings?[p.id] == binding(p) else { return }
        invalidate(p.id)
        methods[p.id.uuidString] = value.map { binding(p) + "|" + $0.rawValue }
        defaults.set(methods, forKey: Self.preference)
    }

    func invalidate(_ id: UUID, forget: Bool = false) {
        generations[id] = nil
        operations.removeValue(forKey: id)?.cancel()
        fingerprints[id] = nil
        entries[id] = nil
        if forget, methods.removeValue(forKey: id.uuidString) != nil {
            defaults.set(methods, forKey: Self.preference)
        }
    }

    func reconcile(previous: [ProviderProfile], updated: [ProviderProfile]) {
        currentBindings = Dictionary(updated.map { ($0.id, binding($0)) }, uniquingKeysWith: { _, new in new })
        for old in previous where methods[old.id.uuidString] != nil {
            guard let fresh = updated.first(where: { $0.id == old.id }), method(fresh) != nil else {
                invalidate(old.id, forget: true)
                continue
            }
            if fresh != old { invalidate(old.id) }
        }
    }

    /// True when this exact profile snapshot still owns the account's saved
    /// origin and query method. A late response from a replaced endpoint or
    /// template must never paint into the account that is configured now.
    private func stillCurrent(_ p: ProviderProfile, generation: UUID, adapter: BalanceMethod, origin: String) -> Bool {
        generations[p.id] == generation
            && binding(p) == origin
            && (currentBindings?[p.id] ?? origin) == origin
            && method(p) == adapter
    }

    func refresh(_ p: ProviderProfile, manual: Bool = false) async {
        guard let adapter = method(p), p.isEnabled, p.id != ProviderProfile.onDeviceProviderID else { return }
        // Join an in-flight read/manual refresh for this account instead of
        // issuing a second request (e.g. composer chip + open detail sheet).
        if let operation = operations[p.id] { await operation.value; return }
        let generation = UUID()
        let origin = binding(p)
        generations[p.id] = generation
        let job = Task { [self] in
            defer {
                if generations[p.id] == generation {
                    operations[p.id] = nil
                    entries[p.id]?.busy = false
                }
            }
            do {
                let bytes: Data
                do { bytes = try await read(p) } catch { throw BalanceIssue.credentials }
                guard stillCurrent(p, generation: generation, adapter: adapter, origin: origin) else { return }
                let fingerprint = SHA256.hash(data: bytes)
                if fingerprints[p.id] != fingerprint {
                    entries[p.id] = nil
                    fingerprints[p.id] = fingerprint
                }
                let now = Date()
                var entry = entries[p.id] ?? Entry()
                guard now >= entry.next, now.timeIntervalSince(entry.last) >= (manual ? 30 : 600) else { return }
                guard let key = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !key.isEmpty else { throw BalanceIssue.credentials }
                entry.last = now
                entry.busy = true
                entries[p.id] = entry
                let rows = try await request(adapter, p.baseURL, key)
                guard stillCurrent(p, generation: generation, adapter: adapter, origin: origin) else { return }
                guard let latest = try? await read(p), latest == bytes else {
                    if generations[p.id] == generation { invalidate(p.id) }
                    return
                }
                guard stillCurrent(p, generation: generation, adapter: adapter, origin: origin) else { return }
                entry.items = rows
                entry.observed = Date()
                entry.issue = nil
                entries[p.id] = entry
            } catch {
                guard generations[p.id] == generation else { return }
                // A cancelled watch/sheet is not a connectivity failure.
                if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                let issue = error as? BalanceIssue ?? .offline
                var entry = entries[p.id] ?? Entry()
                if issue == .credentials || issue == .forbidden {
                    entry.items = []
                    entry.observed = nil
                }
                if case .limited(let delay) = issue { entry.next = Date().addingTimeInterval(delay) }
                entry.issue = issue
                entries[p.id] = entry
            }
        }
        operations[p.id] = job
        await job.value
    }

    func clearCachedBalances() {
        for id in Set(entries.keys).union(operations.keys) { invalidate(id) }
    }

    func refreshAll(_ providers: [ProviderProfile], manual: Bool) async {
        let eligible = providers.filter { method($0) != nil && $0.isEnabled }
        for start in stride(from: 0, to: eligible.count, by: 3) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for p in eligible[start..<min(start + 3, eligible.count)] {
                    group.addTask { await self.refresh(p, manual: manual) }
                }
            }
        }
    }
}
#endif
