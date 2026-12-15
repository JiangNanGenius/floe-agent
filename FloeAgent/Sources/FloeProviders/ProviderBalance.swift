// SPDX-License-Identifier: MPL-2.0
// FloeProviders — Read-only provider balances, key caps and plan windows.
// No credential storage, transport or model calls. See docs/FLOE_PROVIDER_BALANCE_METHODS_20261216.csv.

import CoreFoundation
import Foundation

/// A single independent amount. A nil amount is never an inferred zero.
/// Labels identify known currencies, windows or product groups, never untrusted response text.
public struct BalanceItem: Codable, Equatable, Sendable {
    public let label: String
    public let unit: String
    public let remaining: Decimal?
    public let total: Decimal?
    public let resetAt: Date?
    public let unlimited: Bool
    public let toppedUp: Decimal?
    public let granted: Decimal?

    public init(label: String, unit: String, remaining: Decimal? = nil, total: Decimal? = nil,
                resetAt: Date? = nil, unlimited: Bool = false, toppedUp: Decimal? = nil,
                granted: Decimal? = nil) {
        self.label = label
        self.unit = unit
        self.remaining = remaining
        self.total = total
        self.resetAt = resetAt
        self.unlimited = unlimited
        self.toppedUp = toppedUp
        self.granted = granted
    }
}

public enum BalanceError: Error, Sendable {
    case invalidEndpoint, invalidResponse, rejected
}

public enum BalanceMethod: String, CaseIterable, Codable, Sendable {
    case deepSeek, moonshot, stepFun, mimo, openRouter, newAPI, sub2API, kimiCode, zhipu, miniMax

    public var rawAuthorization: Bool { self == .zhipu }

    /// A custom server never inherits an upstream wallet lookup from its model names.
    public static func suggested(for baseURL: URL) -> Self? {
        guard let parts = try? checkedOrigin(baseURL), parts.port == nil || parts.port == 443 else { return nil }
        let path = parts.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch parts.host?.lowercased() {
        case "api.deepseek.com" where ["", "v1", "anthropic", "beta"].contains(path): return .deepSeek
        case "api.moonshot.cn", "api.moonshot.ai":
            return ["", "v1", "anthropic"].contains(path) ? .moonshot : nil
        case "api.stepfun.com", "api.stepfun.ai":
            return ["", "v1"].contains(path) ? .stepFun : nil
        case "api.xiaomimimo.com" where ["", "v1", "anthropic"].contains(path): return .mimo
        case "openrouter.ai" where ["", "api", "api/v1"].contains(path): return .openRouter
        case "api.kimi.com", "api.kimi.ai":
            return ["coding", "coding/v1"].contains(path) ? .kimiCode : nil
        case "open.bigmodel.cn", "api.z.ai":
            return ["api/coding", "api/coding/paas/v4"].contains(path) ? .zhipu : nil
        case "api.minimaxi.com", "api.minimax.cn", "api.minimax.io":
            return ["", "v1", "anthropic"].contains(path) ? .miniMax : nil
        default: return nil
        }
    }

    private static func checkedOrigin(_ url: URL) throws -> URLComponents {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.percentEncodedPath.contains("//") else { throw BalanceError.invalidEndpoint }
        for raw in parts.percentEncodedPath.split(separator: "/") {
            guard let segment = raw.removingPercentEncoding, segment != ".", segment != "..",
                  !segment.contains("/"), !segment.contains("\\"), !segment.contains("%"),
                  segment.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw BalanceError.invalidEndpoint
            }
        }
        return parts
    }

    /// The caller must bind the credential to this origin and refuse redirects.
    public func endpoint(for baseURL: URL) throws -> URL {
        var parts = try Self.checkedOrigin(baseURL)
        if self == .newAPI || self == .sub2API {
            // These require an explicit choice. Only remove the final API version,
            // preserving the existing port, deployment prefix and path encoding.
            var prefix = parts.percentEncodedPath
            if prefix.hasSuffix("/") { prefix.removeLast() }
            if prefix.hasSuffix("/v1") { prefix.removeLast(3) }
            parts.percentEncodedPath = prefix + (self == .newAPI ? "/api/usage/token" : "/v1/usage")
        } else {
            guard Self.suggested(for: baseURL) == self else { throw BalanceError.invalidEndpoint }
            switch self {
            case .deepSeek: parts.path = "/user/balance"
            case .moonshot: parts.path = "/v1/users/me/balance"
            case .stepFun: parts.path = "/v1/accounts"
            case .mimo: parts.path = "/v1/platform/balance"
            case .openRouter: parts.path = "/api/v1/key"
            case .kimiCode: parts.path = "/coding/v1/usages"
            case .zhipu: parts.path = "/api/monitor/usage/quota/limit"
            case .miniMax: parts.path = "/v1/token_plan/remains"
            case .newAPI, .sub2API: throw BalanceError.invalidEndpoint
            }
        }
        guard let url = parts.url else { throw BalanceError.invalidEndpoint }
        return url
    }

    /// Pass the configured base URL for regional accounts. Without a region or explicit
    /// currency, never assume that a Chinese wallet and its international sibling match.
    public func parse(_ data: Data) throws -> [BalanceItem] {
        try parse(data, for: nil)
    }

    public func parse(_ data: Data, for baseURL: URL?) throws -> [BalanceItem] {
        if let baseURL { _ = try endpoint(for: baseURL) }
        guard data.count <= 512 * 1024,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? Object else {
            throw BalanceError.invalidResponse
        }
        if let error = root["error"], !(error is NSNull) { throw BalanceError.rejected }
        if let success = root["success"], flag(success) != true { throw BalanceError.rejected }
        if let code = root["code"], flag(code) != true, ![0, 200].contains(number(code)) {
            throw BalanceError.rejected
        }
        let rows: [BalanceItem]
        switch self {
        case .deepSeek, .mimo:
            rows = objects(root["balance_infos"]).compactMap { wallet in
                guard let unit = currency(wallet["currency"]) else { return nil }
                if self == .mimo {
                    guard let total = number(wallet["total_available"]),
                          let frozen = number(wallet["frozen_balance"]), frozen >= 0 else { return nil }
                    return BalanceItem(label: unit, unit: unit, remaining: total - frozen)
                }
                guard let total = number(wallet["total_balance"]) else { return nil }
                return BalanceItem(label: unit, unit: unit, remaining: total,
                                   toppedUp: number(wallet["topped_up_balance"]),
                                   granted: number(wallet["granted_balance"]))
            }
        case .moonshot, .stepFun:
            let body = self == .moonshot ? root["data"] as? Object : root
            guard let body, let balance = number(body[self == .moonshot ? "available_balance" : "balance"]) else {
                throw BalanceError.invalidResponse
            }
            guard let unit = currency(body["currency"]) ?? baseURL.map({
                $0.host?.lowercased().hasSuffix(".ai") == true ? "USD" : "CNY"
            }) else { throw BalanceError.invalidResponse }
            rows = [BalanceItem(label: unit, unit: unit, remaining: balance)]
        case .openRouter:
            guard let key = root["data"] as? Object else { throw BalanceError.invalidResponse }
            if key["limit"] is NSNull {
                rows = [BalanceItem(label: "OpenRouter", unit: "USD", unlimited: true)]
            } else {
                guard let cap = number(key["limit"]), cap >= 0 else { throw BalanceError.invalidResponse }
                var left = number(key["limit_remaining"])
                if left == nil, key["limit_reset"] == nil || key["limit_reset"] is NSNull,
                   let used = number(key["usage"]), used >= 0 { left = cap - used }
                guard let left else { throw BalanceError.invalidResponse }
                rows = [BalanceItem(label: "OpenRouter", unit: "USD", remaining: left, total: cap)]
            }
        case .newAPI:
            guard let key = root["data"] as? Object else { throw BalanceError.invalidResponse }
            let total = number(key["total_granted"])
            if flag(key["unlimited_quota"]) == true || total == -1 {
                rows = [BalanceItem(label: "New API", unit: "points", unlimited: true)]
            } else {
                guard let left = number(key["total_available"]) else { throw BalanceError.invalidResponse }
                rows = [BalanceItem(label: "New API", unit: "points", remaining: left, total: total)]
            }
        case .sub2API: rows = [try sub2Item(root)]
        case .kimiCode: rows = kimiItems(root)
        case .zhipu: rows = zhipuItems(root)
        case .miniMax: rows = try miniMaxItems(root)
        }
        guard !rows.isEmpty, rows.count <= 128, rows.allSatisfy({ $0.remaining?.isNaN != true }) else {
            throw BalanceError.invalidResponse
        }
        return rows
    }

    private func sub2Item(_ root: Object) throws -> BalanceItem {
        guard let valid = flag(root["isValid"]) else { throw BalanceError.invalidResponse }
        guard valid else { throw BalanceError.rejected }
        let quota = root["quota"] as? Object
        let unit = currency(root["unit"] ?? quota?["unit"]) ?? "points"
        if root["mode"] as? String == "quota_limited" || quota?["remaining"] != nil {
            guard let left = number(quota?["remaining"]) else { throw BalanceError.invalidResponse }
            return BalanceItem(label: "Sub2API", unit: unit, remaining: left, total: number(quota?["limit"]))
        }
        if let wallet = number(root["balance"]) {
            return BalanceItem(label: "Sub2API", unit: unit, remaining: wallet)
        }
        guard let remaining = number(root["remaining"]), remaining >= 0 || remaining == -1 else {
            throw BalanceError.invalidResponse
        }
        return BalanceItem(label: "Sub2API", unit: unit, remaining: remaining == -1 ? nil : remaining,
                           unlimited: remaining == -1)
    }

    private func kimiItems(_ root: Object) -> [BalanceItem] {
        var items: [BalanceItem] = []
        func append(_ detail: Object, label: String) {
            guard let limit = number(detail["limit"]), limit > 0 else { return }
            var left = number(detail["remaining"])
            if left == nil, let used = number(detail["used"]), used >= 0 { left = limit - used }
            guard let left, left >= 0, left <= limit else { return }
            items.append(BalanceItem(label: label, unit: "count", remaining: left, total: limit,
                                     resetAt: reset(detail["resetTime"] ?? detail["reset_at"])))
        }
        if let usage = root["usage"] as? Object { append(usage, label: "Kimi Code") }
        for (index, item) in objects(root["limits"]).enumerated() {
            let detail = item["detail"] as? Object ?? item
            let window = item["window"] as? Object ?? [:]
            let suffix = ["MINUTE": "m", "HOUR": "h", "DAY": "d", "SECOND": "s"]
            let unit = (window["timeUnit"] ?? item["timeUnit"] ?? detail["timeUnit"]) as? String
            let rawDuration = window["duration"] ?? item["duration"] ?? detail["duration"]
            if let duration = number(rawDuration), duration > 0, duration <= 86400, let symbol = suffix[unit?.uppercased() ?? ""] {
                append(detail, label: "\(duration)\(symbol)")
            } else {
                append(detail, label: "Kimi Code · \(index + 1)")
            }
        }
        return items
    }

    private func zhipuItems(_ root: Object) -> [BalanceItem] {
        guard let data = root["data"] as? Object else { return [] }
        return objects(data["limits"]).compactMap { item in
            guard let used = percent(item["percentage"]), let type = item["type"] as? String else { return nil }
            let group: String
            switch type.uppercased() {
            case "TIME_LIMIT": group = "GLM · Tools"
            case "CREDIT_LIMIT": group = "GLM · Credits"
            case "TOKENS_LIMIT": group = "GLM · Tokens"
            default: return nil
            }
            var label = group
            if number(item["unit"]) == 6 { label += " · 7d" }
            if number(item["unit"]) == 3, let hours = number(item["number"]), hours > 0, hours <= 168 {
                label += " · \(hours)h"
            }
            return BalanceItem(label: label, unit: "percent", remaining: 100 - used, total: 100,
                               resetAt: reset(item["nextResetTime"]))
        }
    }

    private func miniMaxItems(_ root: Object) throws -> [BalanceItem] {
        guard let response = root["base_resp"] as? Object, let code = number(response["status_code"]) else {
            throw BalanceError.invalidResponse
        }
        guard code == 0 else { throw BalanceError.rejected }
        var items: [BalanceItem] = []
        for (index, model) in objects(root["model_remains"]).enumerated() {
            guard let name = model["model_name"] as? String, !name.isEmpty else { continue }
            let known = ["general": "MiniMax", "video": "Video", "image": "Image", "audio": "Audio"]
            let label = known[name.lowercased()] ?? "MiniMax · \(index + 1)"
            if number(model["current_interval_status"]) == 3, number(model["current_weekly_status"]) == 3,
               number(model["current_interval_total_count"]) == 0, number(model["current_weekly_total_count"]) == 0 {
                continue
            }
            for weekly in [false, true] {
                let key = weekly ? "current_weekly" : "current_interval"
                let state = number(model[key + "_status"])
                let value = state == 2 ? 0 : percent(model[key + "_remaining_percent"])
                guard state == 3 || value != nil else { continue }
                items.append(BalanceItem(label: label + (weekly ? " · 7d" : ""), unit: "percent",
                                         remaining: state == 3 ? nil : value, total: state == 3 ? nil : 100,
                                         resetAt: reset(model[weekly ? "weekly_end_time" : "end_time"]),
                                         unlimited: state == 3))
            }
        }
        return items
    }
}

private typealias Object = [String: Any]

private func objects(_ value: Any?) -> [Object] {
    (value as? [Any] ?? []).compactMap { $0 as? Object }
}

private func flag(_ value: Any?) -> Bool? {
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
}

private func number(_ value: Any?) -> Decimal? {
    let raw: String
    if let s = value as? String { raw = s.trimmingCharacters(in: .whitespacesAndNewlines) }
    else if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { raw = n.stringValue }
    else { return nil }
    // Decimal(string:) accepts numeric prefixes, including "0 unavailable".
    guard raw.utf8.count <= 64,
          raw.range(of: #"^-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]{1,3})?$"#, options: .regularExpression) != nil,
          let amount = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")), !amount.isNaN else { return nil }
    return amount
}

private func percent(_ value: Any?) -> Decimal? {
    guard let amount = number(value), (0...100).contains(amount) else { return nil }
    return amount
}

private func currency(_ value: Any?) -> String? {
    guard let code = (value as? String)?.uppercased(), Locale.Currency.isoCurrencies.contains(where: { $0.identifier == code })
    else { return nil }
    return code
}

private func reset(_ value: Any?) -> Date? {
    if let raw = number(value) {
        let n = NSDecimalNumber(decimal: raw).doubleValue
        let seconds = n >= 1_000_000_000_000 ? n / 1000 : n
        guard seconds > 0 && seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
    guard let s = value as? String, s.utf8.count <= 64 else { return nil }
    if let date = try? Date(s, strategy: .iso8601) { return date }
    return try? Date(s, strategy: .iso8601.time(includingFractionalSeconds: true))
}
