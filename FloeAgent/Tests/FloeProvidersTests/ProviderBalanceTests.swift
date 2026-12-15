// SPDX-License-Identifier: MPL-2.0
// Offline contract tests with synthetic, credential-free data.
import Foundation
import Testing
import FloeProviders

@Suite("FloeProviders.ProviderBalance")
struct ProviderBalanceTests {
    private func parse(_ method: BalanceMethod, _ json: String, base: String? = nil) throws -> [BalanceItem] {
        try method.parse(Data(json.utf8), for: base.flatMap(URL.init(string:)))
    }

    @Test func exactHostsProductsAndAuthorization() throws {
        let contracts: [(BalanceMethod, String, String)] = [
            (.deepSeek, "api.deepseek.com/v1", "/user/balance"),
            (.moonshot, "api.moonshot.ai/v1", "/v1/users/me/balance"),
            (.stepFun, "api.stepfun.com/v1", "/v1/accounts"),
            (.openRouter, "openrouter.ai/api/v1", "/api/v1/key"),
            (.mimo, "api.xiaomimimo.com/anthropic", "/v1/platform/balance"),
            (.kimiCode, "api.kimi.com/coding/v1/", "/coding/v1/usages"),
            (.zhipu, "api.z.ai/api/coding/paas/v4", "/api/monitor/usage/quota/limit"),
            (.miniMax, "api.minimax.io/v1", "/v1/token_plan/remains")
        ]
        for (method, address, path) in contracts {
            let url = try #require(URL(string: "https://" + address))
            #expect(BalanceMethod.suggested(for: url) == method)
            let endpoint = try method.endpoint(for: url)
            #expect(endpoint.host == url.host)
            #expect(endpoint.path == path)
        }
        #expect(BalanceMethod.allCases.filter(\.rawAuthorization) == [.zhipu])
    }

    @Test func mismatchedOriginsAndUnrecognizedProductsFailClosed() throws {
        for string in [
            "https://api.deepseek.com.example/v1", "https://relay.example/api.deepseek.com/v1",
            "https://api.deepseek.com@relay.example/", "https://api.deepseek.com:9443/v1",
            "https://api.deepseek.com/v1?route=tenant", "https://api.deepseek.com/v1#test",
            "http://api.deepseek.com/v1", "https://api.kimi.com/v1", "https://api.kimi.com/coding/v2",
            "https://api.z.ai/api/paas/v4", "https://token-plan-cn.xiaomimimo.com/v1",
            "https://api.siliconflow.cn/v1", "https://api.moonshot.cn/v1/session"
        ] {
            let url = try #require(URL(string: string))
            #expect(BalanceMethod.suggested(for: url) == nil)
            #expect(throws: BalanceError.invalidEndpoint) { try BalanceMethod.deepSeek.endpoint(for: url) }
        }
        let official = try #require(URL(string: "https://api.deepseek.com"))
        #expect(throws: BalanceError.invalidEndpoint) { try BalanceMethod.moonshot.endpoint(for: official) }
    }

    @Test func gatewayRetainsTenantPortAndEncodedPrefix() throws {
        for suffix in ["", "/", "/v1", "/v1/"] {
            let prefix = "https://relay.example:9443/v1/tenant%20A"
            let url = try #require(URL(string: prefix + suffix))
            #expect(BalanceMethod.suggested(for: url) == nil)
            #expect(try BalanceMethod.newAPI.endpoint(for: url).absoluteString == prefix + "/api/usage/token")
            #expect(try BalanceMethod.sub2API.endpoint(for: url).absoluteString == prefix + "/v1/usage")
        }
        for path in ["v1?token=dummy", "a/%2E%2E/v1", "a%2Fb/v1", "a%5Cb/v1", "a//b/v1", "%252E%252E/a"] {
            let url = try #require(URL(string: "https://relay.example/" + path))
            #expect(throws: BalanceError.invalidEndpoint) { try BalanceMethod.newAPI.endpoint(for: url) }
        }
    }

    @Test func deepSeekSeparatesCurrenciesAndComponents() throws {
        let rows = try parse(.deepSeek, #"""
        {"is_available":false,"balance_infos":[
            {"currency":"CNY","total_balance":"0.0001","granted_balance":"0.0001","topped_up_balance":"0"},
            {"currency":"USD","total_balance":"-0.25"}
        ]}
        """#)
        #expect(rows.map(\.unit) == ["CNY", "USD"])
        #expect(rows[0].remaining == Decimal(string: "0.0001"))
        #expect(rows[0].granted == rows[0].remaining)
        #expect(rows[0].toppedUp == 0)
        #expect(rows[1].remaining == Decimal(string: "-0.25"))
    }

    @Test func regionalWalletsUseTheSelectedHost() throws {
        #expect(throws: BalanceError.invalidResponse) { try parse(.stepFun, #"{"balance":12}"#) }
        for (address, currency) in [("api.moonshot.cn", "CNY"), ("api.moonshot.ai", "USD")] {
            let rows = try parse(.moonshot, #"{"code":0,"data":{"available_balance":0}}"#, base: "https://" + address)
            #expect(rows == [BalanceItem(label: currency, unit: currency, remaining: 0)])
        }
        for (address, currency) in [("api.stepfun.com", "CNY"), ("api.stepfun.ai", "USD")] {
            let rows = try parse(.stepFun, #"{"balance":1,"total_voucher_balance":7}"#, base: "https://" + address)
            #expect(rows == [BalanceItem(label: currency, unit: currency, remaining: 1)])
        }
    }

    @Test func mimoDeductsFrozenExactlyOnce() throws {
        let rows = try parse(.mimo, #"{"balance_infos":[{"currency":"CNY","total_available":"1.41","frozen_balance":"0.31","gift_balance":"0.55"}]}"#)
        #expect(rows.first?.remaining == Decimal(string: "1.10"))
    }

    @Test func openRouterKeyCapIsNotWalletBalance() throws {
        let rows = try parse(.openRouter, #"{"data":{"limit":20,"limit_remaining":3.7,"limit_reset":"monthly","usage":502}}"#)
        #expect(rows.first?.remaining == Decimal(string: "3.7"))
        #expect(rows.first?.total == 20)
        #expect(try parse(.openRouter, #"{"data":{"limit":null}}"#).first?.unlimited == true)
        #expect(throws: BalanceError.invalidResponse) {
            try parse(.openRouter, #"{"data":{"limit":20,"limit_reset":"monthly","usage":502}}"#)
        }
    }

    @Test func relayQuotaPreservesNativeUnits() throws {
        let rows = try parse(.newAPI, #"{"code":true,"data":{"total_available":12500,"total_granted":40000,"unlimited_quota":false}}"#)
        #expect(rows.first?.unit == "points")
        #expect(rows.first?.remaining == 12500)
        #expect(rows.first?.total == 40000)
        #expect(try parse(.newAPI, #"{"data":{"unlimited_quota":true,"total_available":0}}"#).first?.unlimited == true)
    }

    @Test func sub2SeparatesWalletFromKeyAndSubscription() throws {
        let rows = try parse(.sub2API, #"{"isValid":true,"mode":"quota_limited","balance":99,"quota":{"unit":"USD","limit":70,"remaining":60}}"#)
        #expect(rows.first?.remaining == 60)
        #expect(rows.first?.total == 70)
        #expect(rows.first?.unit == "USD")
        #expect(try parse(.sub2API, #"{"isValid":true,"balance":-1}"#).first?.remaining == -1)
        #expect(try parse(.sub2API, #"{"isValid":true,"remaining":-1}"#).first?.unlimited == true)
    }

    @Test func kimiWindowsAreIndependent() throws {
        let rows = try parse(.kimiCode, #"""
        {"usage":{"limit":100,"remaining":68,"resetTime":"2026-12-16T06:45:34.123456789Z"},
         "limits":[{"window":{"duration":5,"timeUnit":"HOUR"},"detail":{"limit":50,"remaining":6,"resetTime":1800000000000}}]}
        """#)
        #expect(rows.map(\.remaining) == [68, 6])
        #expect(rows.map(\.total) == [100, 50])
        #expect(rows[0].resetAt != nil)
        #expect(rows[1].label == "5h")
        #expect(rows[1].resetAt == Date(timeIntervalSince1970: 1800000000))
    }

    @Test func cacheRoundTripPreservesExactAmountsAndWindows() throws {
        let tiny = try parse(.deepSeek, #"{"balance_infos":[{"currency":"USD","total_balance":"0.000000000001"}]}"#)
        let timed = try parse(.kimiCode, #"{"limits":[{"detail":{"timeUnit":"DAY","duration":7,"limit":100,"used":30,"resetTime":1800000000}}]}"#)
        #expect(timed.first?.label == "7d")
        #expect(timed.first?.remaining == 70)
        let stored = try JSONEncoder().encode(tiny + timed)
        #expect(try JSONDecoder().decode([BalanceItem].self, from: stored) == tiny + timed)
    }

    @Test func zhipuConvertsSpentAndResets() throws {
        let rows = try parse(.zhipu, #"""
        {"success":true,"code":200,"data":{"limits":[
            {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":80,"nextResetTime":1800000000000},
            {"type":"CREDIT_LIMIT","unit":6,"percentage":25,"nextResetTime":1800000000},
            {"type":"TIME_LIMIT","percentage":100}]}}
        """#)
        #expect(rows.map(\.remaining) == [20, 75, 0])
        #expect(rows[0].resetAt == rows[1].resetAt)
        #expect(rows[0].label != rows[1].label)
    }

    @Test func miniMaxRespectsWindowStatus() throws {
        let rows = try parse(.miniMax, #"""
        {"base_resp":{"status_code":0},"model_remains":[
            {"model_name":"general","current_interval_remaining_percent":72,"end_time":1800000000,
             "current_weekly_remaining_percent":75,"current_weekly_status":2},
            {"model_name":"internal-id","current_interval_status":3},
            {"model_name":"video","current_interval_total_count":0,"current_weekly_total_count":0,
             "current_interval_status":3,"current_weekly_status":3}]}
        """#)
        #expect(rows.map(\.remaining) == [72, 0, nil])
        #expect(rows[0].resetAt == Date(timeIntervalSince1970: 1800000000))
        #expect(rows[2].unlimited)
        #expect(!rows[2].label.contains("internal-id"))
    }

    @Test func failuresNeverBecomeZeroOrUnlimited() {
        let failures: [BalanceMethod: String] = [
            .deepSeek: #"{"balance_infos":[{"currency":"USD","total_balance":"0 unavailable"}]}"#,
            .moonshot: #"{"code":401,"data":{"available_balance":99}}"#,
            .stepFun: #"{"balance":false}"#,
            .mimo: #"{"balance_infos":[{"currency":"CNY","total_available":30}]}"#,
            .openRouter: #"{"data":{"usage":12}}"#,
            .newAPI: #"{"success":false,"data":{"total_available":50}}"#,
            .sub2API: #"{"isValid":false,"remaining":8}"#,
            .kimiCode: #"{"usage":{"limit":100}}"#,
            .zhipu: #"{"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":101}]}}"#,
            .miniMax: #"{"base_resp":{"status_code":1004},"model_remains":[{"model_name":"general","current_interval_remaining_percent":50}]}"#
        ]
        #expect(failures.count == BalanceMethod.allCases.count)
        for (method, body) in failures {
            #expect(throws: BalanceError.self) { try parse(method, body) }
            #expect(throws: BalanceError.self) { try parse(method, "{}") }
        }
    }
}
