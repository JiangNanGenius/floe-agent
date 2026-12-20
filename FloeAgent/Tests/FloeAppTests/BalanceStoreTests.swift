#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeProviders
@testable import FloeApp

private final class BalanceFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let valid = request.httpMethod == "GET" && url.path == "/user/balance"
        let code: Int
        switch request.value(forHTTPHeaderField: "Authorization") {
        case "Bearer test-wallet": code = valid ? 200 : 400
        case "Bearer throttled": code = 429
        case "Bearer denied": code = 403
        default: code = 401
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
            headerFields: ["Retry-After":"480","Content-Type":"application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"7.80"}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor BalanceRequestCounter {
    var count = 0
    func hit() async throws -> [BalanceItem] {
        count += 1
        try await Task.sleep(for: .milliseconds(50))
        return [.init(label: "CNY", unit: "CNY", remaining: 128)]
    }
}

@MainActor struct BalanceStoreTests {
    let address = URL(string: "https://api.deepseek.com/v1")!
    @Test func walletSummaryKeepsCurrenciesSeparateAndMasksEveryAmount() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderBalanceStore(defaults: defaults, read: { _ in Data("fixture".utf8) },
            request: { _,_,_ in [.init(label: "CNY", unit: "CNY", remaining: 17),
                                  .init(label: "USD", unit: "USD", remaining: 9)] })
        let p = ProviderProfile(kind: .custom, wireProtocol: .openAIChatCompletions, baseURL: address)
        store.set(.deepSeek, for: p)
        await store.refresh(p)
        #expect(store.summary(p)?.contains("CNY 17") == true)
        #expect(store.summary(p)?.contains("USD 9") == true)
        #expect(store.summary(p, compact: true)?.contains("+1") == true)
        store.hidden = true
        #expect(store.summary(p, compact: true) == "••••")
        #expect(store.summary(p)?.contains("17") == false)
    }

    @Test func limitingWindowShownWithLabel() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderBalanceStore(defaults: defaults, read: { _ in Data("fixture".utf8) },
            request: { _,_,_ in [.init(label: "Week", unit: "count", remaining: 700, total: 1000),
                                  .init(label: "5h", unit: "count", remaining: 10, total: 100)] })
        let p = ProviderProfile(kind: .custom, wireProtocol: .openAIChatCompletions,
                                baseURL: URL(string: "https://api.kimi.com/coding/v1")!)
        store.set(.kimiCode, for: p)
        await store.refresh(p)
        let text = store.summary(p, compact: true)
        #expect(text?.hasPrefix("5h") == true)
        #expect(text?.contains("10") == true)
        #expect(text?.contains("700") == false)
    }

    @Test func compactBadgeNeverDiscardsAmountOrRevealsHiddenValue() {
        let profile = ProviderProfile(kind: .custom, wireProtocol: .openAIChatCompletions, baseURL: address)
        var entry = ProviderBalanceStore.Entry()
        entry.items = [.init(label: "CNY", unit: "CNY", remaining: 128)]
        entry.observed = Date()
        func badge(_ hidden: Bool = false) -> ComposerBalanceSummary {
            ComposerBalanceSummary(entry: entry, provider: profile, hidden: hidden, enabled: true)
        }
        #expect(badge().text.hasPrefix("¥128"))
        entry.busy = true
        #expect(badge().text.contains("128"))
        entry.busy = false
        entry.issue = .offline
        #expect(badge().warning && badge().text.contains("128"))
        #expect(badge(true).text == "••••")
        entry.issue = nil
        entry.items = [.init(label: "Week", unit: "count", remaining: 700, total: 1000),
                       .init(label: "Hour", unit: "count", remaining: 10, total: 100)]
        #expect(badge().warning && badge().text.contains("10"))
        entry.observed = .distantPast
        #expect(!badge().warning && badge().symbol == "clock")
        entry.items = []
        entry.issue = .credentials
        #expect(badge().warning && !badge().text.contains("10"))
    }

    @Test func thresholdDecimalsSurviveRegionChanges() {
        #expect(BalanceThresholdInput.value("0,5") == Decimal(0.5))
        #expect(BalanceThresholdInput.value("0.5") == Decimal(0.5))
        #expect(BalanceThresholdInput.value("1.200,34") == nil)
        #expect(BalanceThresholdInput.value("12oops") == nil)
    }

    @Test func expiredWindowIsNotLiveQuota() {
        var entry = ProviderBalanceStore.Entry()
        entry.observed = Date()
        entry.items = [.init(label: "5h", unit: "percent", remaining: 12, total: 100, resetAt: .distantPast)]
        #expect(entry.stale)
    }

    @Test func isolatedTransport() async throws {
        let rows = try await BalanceHTTP.fetch(.deepSeek, address, "test-wallet", protocols: [BalanceFixture.self])
        #expect(rows.first?.remaining == Decimal(string: "7.80"))
        for (key, issue) in [("throttled", BalanceIssue.limited(480)), ("denied", .forbidden), ("other", .credentials)] {
            do {
                _ = try await BalanceHTTP.fetch(.deepSeek, address, key, protocols: [BalanceFixture.self])
                Issue.record("Request should have failed")
            } catch { #expect(error as? BalanceIssue == issue) }
        }
    }
    @Test func optInAndInvalidation() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = BalanceRequestCounter()
        let store = ProviderBalanceStore(defaults: defaults, read: { _ in Data("fixture".utf8) },
                                         request: { _,_,_ in try await counter.hit() })
        let p = ProviderProfile(kind: .custom, wireProtocol: .openAIChatCompletions, baseURL: address)
        await store.refresh(p)
        #expect(await counter.count == 0)
        store.set(.deepSeek, for: p)
        async let first: Void = store.refresh(p)
        async let second: Void = store.refresh(p)
        _ = await (first,second)
        await store.refresh(p, manual: true)
        #expect(await counter.count == 1)
        #expect(store.summary(p)?.contains("128") == true)
        store.hidden = true
        #expect(store.summary(p)?.contains("128") == false)
        var changed = p
        changed.baseURL = URL(string: "https://example.com")!
        #expect(store.summary(changed) == nil)
        store.reconcile(previous: [p], updated: [changed])
        #expect(store.method(p) == nil)
        #expect(store.entries.isEmpty)
        store.set(.deepSeek, for: p)
        store.reconcile(previous: [changed], updated: [p])
        #expect(store.method(p) == nil)
        store.set(.deepSeek, for: p)
        let job = Task { await store.refresh(p) }
        for _ in 0..<100 {
            if await counter.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await counter.count == 2)
        store.invalidate(p.id, forget: true)
        await job.value
        #expect(store.entries.isEmpty)
    }
}
#endif
