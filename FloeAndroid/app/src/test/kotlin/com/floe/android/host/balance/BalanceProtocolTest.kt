// SPDX-License-Identifier: MPL-2.0
// Offline synthetic contract vectors for the ten provider balance protocols.
// Mirrors FloeAgent/Tests/FloeProvidersTests/ProviderBalanceTests.swift plus
// JVM-specific origin, precision, nesting and fail-closed boundary vectors.
package com.floe.android.host.balance

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.math.BigDecimal

class BalanceProtocolTest {
    private fun parse(method: BalanceMethod, json: String, base: String? = null): List<BalanceItem> =
        method.parse(json.toByteArray(Charsets.UTF_8), base)

    private fun assertAmount(expected: String, actual: BigDecimal?) {
        assertNotNull("Expected amount $expected but was null", actual)
        assertEquals("Numeric mismatch for $expected vs $actual", 0, BigDecimal(expected).compareTo(actual!!))
    }

    private fun assertRejected(method: BalanceMethod, json: String, base: String? = null) {
        assertThrows(BalanceRejected::class.java) { parse(method, json, base) }
    }

    private fun assertInvalid(method: BalanceMethod, json: String, base: String? = null) {
        assertThrows(IllegalArgumentException::class.java) { parse(method, json, base) }
    }

    @Test
    fun resetUsesMillisecondsForSecondsAndRejectsOverflow() {
        fun at(time: String) = parse(BalanceMethod.kimiCode,
            """{"limits":[{"limit":10,"remaining":5,"resetTime":$time}]}""").single().resetAt
        assertEquals(1800000000123L, at("1800000000.123"))
        assertEquals(at("1800000000.123"), at("1800000000123"))
        assertEquals(253402300799999L, at("253402300799999"))
        assertNull(at("253402300800000"))
        assertNull(at("99999999999999999999"))
    }

    @Test
    fun enumMembersAndAuthorizationMatchSwiftContract() {
        assertEquals(
            listOf(
                "deepSeek", "moonshot", "stepFun", "mimo", "openRouter",
                "newAPI", "sub2API", "kimiCode", "zhipu", "miniMax",
            ),
            BalanceMethod.entries.map { it.name },
        )
        assertEquals(listOf(BalanceMethod.zhipu), BalanceMethod.entries.filter { it.rawAuthorization })
        val item = BalanceItem(label = "USD", unit = "USD")
        assertNull(item.remaining)
        assertNull(item.total)
        assertNull(item.resetAt)
        assertFalse(item.unlimited)
        assertNull(item.toppedUp)
        assertNull(item.granted)
    }

    @Test
    fun exactHostsProductsAndAuthorization() {
        val contracts = listOf(
            Triple(BalanceMethod.deepSeek, "api.deepseek.com/v1", "/user/balance"),
            Triple(BalanceMethod.moonshot, "api.moonshot.ai/v1", "/v1/users/me/balance"),
            Triple(BalanceMethod.stepFun, "api.stepfun.com/v1", "/v1/accounts"),
            Triple(BalanceMethod.openRouter, "openrouter.ai/api/v1", "/api/v1/key"),
            Triple(BalanceMethod.mimo, "api.xiaomimimo.com/anthropic", "/v1/platform/balance"),
            Triple(BalanceMethod.kimiCode, "api.kimi.com/coding/v1/", "/coding/v1/usages"),
            Triple(BalanceMethod.zhipu, "api.z.ai/api/coding/paas/v4", "/api/monitor/usage/quota/limit"),
            Triple(BalanceMethod.miniMax, "api.minimax.io/v1", "/v1/token_plan/remains"),
        )
        for ((method, address, path) in contracts) {
            val base = "https://$address"
            val expectedOrigin = "https://" + address.substringBefore("/")
            assertEquals(method, BalanceMethod.suggested(base))
            assertEquals(expectedOrigin + path, method.endpoint(base))
        }
        // Regional siblings and default-port / case normalization.
        assertEquals(BalanceMethod.moonshot, BalanceMethod.suggested("https://api.moonshot.cn"))
        assertEquals(BalanceMethod.stepFun, BalanceMethod.suggested("https://api.stepfun.ai/v1/"))
        assertEquals(BalanceMethod.kimiCode, BalanceMethod.suggested("https://api.kimi.ai/coding"))
        assertEquals(BalanceMethod.zhipu, BalanceMethod.suggested("https://open.bigmodel.cn/api/coding"))
        assertEquals(BalanceMethod.miniMax, BalanceMethod.suggested("https://api.minimaxi.com/anthropic"))
        assertEquals(BalanceMethod.miniMax, BalanceMethod.suggested("https://api.minimax.cn/v1"))
        assertEquals(BalanceMethod.deepSeek, BalanceMethod.suggested("HTTPS://API.DEEPSEEK.COM:443/beta"))
        assertEquals("https://API.DEEPSEEK.COM:443/user/balance", BalanceMethod.deepSeek.endpoint("HTTPS://API.DEEPSEEK.COM:443/beta"))
        assertEquals("https://api.deepseek.com/user/balance", BalanceMethod.deepSeek.endpoint("https://api.deepseek.com/"))
    }

    @Test
    fun mismatchedOriginsAndUnrecognizedProductsFailClosed() {
        val invalid = listOf(
            "https://api.deepseek.com.example/v1",
            "https://relay.example/api.deepseek.com/v1",
            "https://api.deepseek.com@relay.example/",
            "https://api.deepseek.com:9443/v1",
            "https://api.deepseek.com/v1?route=tenant",
            "https://api.deepseek.com/v1#test",
            "http://api.deepseek.com/v1",
            "https://api.kimi.com/v1",
            "https://api.kimi.com/coding/v2",
            "https://api.z.ai/api/paas/v4",
            "https://token-plan-cn.xiaomimimo.com/v1",
            "https://api.siliconflow.cn/v1",
            "https://api.moonshot.cn/v1/session",
            "https://openrouter.ai/v1",
            "https://open.bigmodel.cn/api/coding/v1",
            "",
            "api.deepseek.com/v1",
            "ftp://api.deepseek.com/v1",
            "https:///v1",
            "https://api.deepseek.com:0/v1",
            "https://api.deepseek.com:99999/v1",
            "https://api.deepseek.com:/v1",
            "https://api.deepseek.com:abc/v1",
            "https://user:pw@api.deepseek.com/v1",
            "https://@api.deepseek.com/v1",
            "https://api.deepseek.com/v1?",
            "https://api.deepseek.com/v1#",
            " https://api.deepseek.com/v1",
            "https://api.deepseek.com/v1\n",
        )
        for (base in invalid) {
            assertNull("suggested must reject $base", BalanceMethod.suggested(base))
            assertNull("endpoint must reject $base", BalanceMethod.deepSeek.endpoint(base))
        }
        assertNull(BalanceMethod.moonshot.endpoint("https://api.deepseek.com"))
        assertNull(BalanceMethod.openRouter.endpoint("https://api.kimi.com/coding"))
    }

    @Test
    fun gatewayRetainsTenantPortAndEncodedPrefix() {
        val prefix = "https://relay.example:9443/v1/tenant%20A"
        for (suffix in listOf("", "/", "/v1", "/v1/")) {
            val base = prefix + suffix
            assertNull(BalanceMethod.suggested(base))
            assertEquals("$prefix/api/usage/token", BalanceMethod.newAPI.endpoint(base))
            assertEquals("$prefix/v1/usage", BalanceMethod.sub2API.endpoint(base))
        }
        for (base in listOf("https://relay.example", "https://relay.example/", "https://relay.example/v1", "https://relay.example/v1/")) {
            assertEquals("https://relay.example/api/usage/token", BalanceMethod.newAPI.endpoint(base))
            assertEquals("https://relay.example/v1/usage", BalanceMethod.sub2API.endpoint(base))
        }
        assertEquals("https://[::1]:8443/tenant/api/usage/token", BalanceMethod.newAPI.endpoint("https://[::1]:8443/tenant/v1"))
        assertEquals("https://relay.example/a+b/api/usage/token", BalanceMethod.newAPI.endpoint("https://relay.example/a+b/v1"))

        val badPaths = listOf(
            "v1?token=dummy",
            "a/%2E%2E/v1",
            "a%2Fb/v1",
            "a%5Cb/v1",
            "a//b/v1",
            "%252E%252E/a",
            "a/./v1",
            "a/../v1",
            "a/%2e/v1",
            "a%2fb/v1",
            "%00/v1",
            "%1F/v1",
            "%7F/v1",
            "%C2%85/v1",
            "%FF/v1",
            "%C3%28/v1",
            "a%25b/v1",
            "a%2/v1",
            "a%ZZ/v1",
            "a b/v1",
        )
        for (path in badPaths) {
            val base = "https://relay.example/$path"
            assertNull("newAPI must reject $base", BalanceMethod.newAPI.endpoint(base))
            assertNull("sub2API must reject $base", BalanceMethod.sub2API.endpoint(base))
        }
    }

    @Test
    fun parseValidatesProvidedBaseUrl() {
        val deepSeekBody = """{"balance_infos":[{"currency":"USD","total_balance":"1"}]}"""
        assertInvalid(BalanceMethod.deepSeek, deepSeekBody, "http://api.deepseek.com")
        assertInvalid(BalanceMethod.deepSeek, deepSeekBody, "https://api.deepseek.com/v1?x=1")
        assertInvalid(BalanceMethod.moonshot, """{"code":0,"data":{"available_balance":1}}""", "https://api.deepseek.com")
        assertInvalid(BalanceMethod.newAPI, """{"data":{"total_available":1}}""", "https://relay.example/v1?x=1")
        val gatewayRows = parse(BalanceMethod.newAPI, """{"data":{"total_available":1}}""", "https://relay.example:9443/tenant/v1")
        assertAmount("1", gatewayRows.single().remaining)
    }

    @Test
    fun deepSeekSeparatesCurrenciesAndComponents() {
        val rows = parse(
            BalanceMethod.deepSeek,
            """{"is_available":false,"balance_infos":[
                {"currency":"CNY","total_balance":"0.0001","granted_balance":"0.0001","topped_up_balance":"0"},
                {"currency":"USD","total_balance":"-0.25"}
            ]}""",
        )
        assertEquals(listOf("CNY", "USD"), rows.map { it.unit })
        assertEquals(listOf("CNY", "USD"), rows.map { it.label })
        assertAmount("0.0001", rows[0].remaining)
        assertAmount("0.0001", rows[0].granted)
        assertAmount("0", rows[0].toppedUp)
        assertAmount("-0.25", rows[1].remaining)
        assertNull(rows[1].granted)
        assertNull(rows[1].toppedUp)

        val precise = parse(
            BalanceMethod.deepSeek,
            """{"balance_infos":[
                {"currency":"usd","total_balance":"123456789012345678901234567890.12345678"},
                {"currency":"EUR","total_balance":"0.000000000001"},
                {"currency":"JPY","total_balance":"1e-7"}
            ]}""",
        )
        assertEquals(listOf("USD", "EUR", "JPY"), precise.map { it.unit })
        assertAmount("123456789012345678901234567890.12345678", precise[0].remaining)
        assertAmount("0.000000000001", precise[1].remaining)
        assertAmount("0.0000001", precise[2].remaining)

        // Malformed wallets are skipped; non-wallet array elements are ignored.
        val mixed = parse(
            BalanceMethod.deepSeek,
            """{"balance_infos":[
                null, 7, "wallet",
                {"currency":"USDT","total_balance":"5"},
                {"currency":840,"total_balance":"5"},
                {"currency":"USD","total_balance":true},
                {"currency":"USD","total_balance":"1."},
                {"currency":"USD","total_balance":".5"},
                {"currency":"USD","total_balance":"+1"},
                {"currency":"USD","total_balance":"1e1234"},
                {"currency":"USD","total_balance":" 2.50 "}
            ]}""",
        )
        assertEquals(1, mixed.size)
        assertAmount("2.50", mixed.single().remaining)
        assertInvalid(BalanceMethod.deepSeek, """{"balance_infos":[]}""")
        assertInvalid(BalanceMethod.deepSeek, """{"balance_infos":"USD"}""")
    }

    @Test
    fun regionalWalletsUseTheSelectedHost() {
        assertInvalid(BalanceMethod.stepFun, """{"balance":12}""")
        assertInvalid(BalanceMethod.moonshot, """{"code":0,"data":{"available_balance":0}}""")
        for ((address, currency) in listOf("api.moonshot.cn" to "CNY", "api.moonshot.ai" to "USD")) {
            val rows = parse(BalanceMethod.moonshot, """{"code":0,"data":{"available_balance":0}}""", "https://$address")
            assertEquals(listOf(BalanceItem(label = currency, unit = currency, remaining = BigDecimal.ZERO)), rows)
        }
        for ((address, currency) in listOf("api.stepfun.com" to "CNY", "api.stepfun.ai" to "USD")) {
            val rows = parse(BalanceMethod.stepFun, """{"balance":1,"total_voucher_balance":7}""", "https://$address/v1")
            assertEquals(1, rows.size)
            assertEquals(currency, rows[0].unit)
            assertAmount("1", rows[0].remaining)
        }
        // Explicit response currency wins over the regional default.
        val explicit = parse(BalanceMethod.moonshot, """{"data":{"available_balance":"3.25","currency":"eur"}}""", "https://api.moonshot.cn")
        assertEquals("EUR", explicit.single().unit)
        assertAmount("3.25", explicit.single().remaining)
        assertInvalid(BalanceMethod.moonshot, """{"code":0,"data":{}}""", "https://api.moonshot.ai")
        assertInvalid(BalanceMethod.moonshot, """{"code":0,"data":{"available_balance":false}}""", "https://api.moonshot.ai")
    }

    @Test
    fun mimoDeductsFrozenExactlyOnce() {
        val rows = parse(
            BalanceMethod.mimo,
            """{"balance_infos":[{"currency":"CNY","total_available":"1.41","frozen_balance":"0.31","gift_balance":"0.55"}]}""",
        )
        assertAmount("1.10", rows.single().remaining)
        assertNull(rows.single().total)
        assertInvalid(
            BalanceMethod.mimo,
            """{"balance_infos":[{"currency":"CNY","total_available":30}]}""",
        )
        assertInvalid(
            BalanceMethod.mimo,
            """{"balance_infos":[{"currency":"CNY","total_available":30,"frozen_balance":-1}]}""",
        )
        assertInvalid(
            BalanceMethod.mimo,
            """{"balance_infos":[{"currency":"CNY","frozen_balance":0}]}""",
        )
    }

    @Test
    fun openRouterKeyCapIsNotWalletBalance() {
        val rows = parse(
            BalanceMethod.openRouter,
            """{"data":{"limit":20,"limit_remaining":3.7,"limit_reset":"monthly","usage":502}}""",
        )
        assertAmount("3.7", rows.single().remaining)
        assertAmount("20", rows.single().total)
        assertEquals("OpenRouter", rows.single().label)
        assertEquals("USD", rows.single().unit)

        val unlimited = parse(BalanceMethod.openRouter, """{"data":{"limit":null}}""").single()
        assertTrue(unlimited.unlimited)
        assertNull(unlimited.remaining)
        assertNull(unlimited.total)

        val derived = parse(BalanceMethod.openRouter, """{"data":{"limit":10,"usage":2.5,"limit_reset":null}}""").single()
        assertAmount("7.5", derived.remaining)
        assertAmount("10", derived.total)

        assertInvalid(BalanceMethod.openRouter, """{"data":{"limit":20,"limit_reset":"monthly","usage":502}}""")
        assertInvalid(BalanceMethod.openRouter, """{"data":{"usage":12}}""")
        assertInvalid(BalanceMethod.openRouter, """{"data":{"limit":-1,"limit_remaining":0}}""")
        assertInvalid(BalanceMethod.openRouter, """{"data":{}}""")
    }

    @Test
    fun relayQuotaPreservesNativeUnits() {
        val rows = parse(
            BalanceMethod.newAPI,
            """{"code":true,"data":{"total_available":12500,"total_granted":40000,"unlimited_quota":false}}""",
        )
        assertEquals("points", rows.single().unit)
        assertEquals("New API", rows.single().label)
        assertAmount("12500", rows.single().remaining)
        assertAmount("40000", rows.single().total)

        assertTrue(parse(BalanceMethod.newAPI, """{"data":{"unlimited_quota":true,"total_available":0}}""").single().unlimited)
        assertTrue(parse(BalanceMethod.newAPI, """{"data":{"total_granted":-1}}""").single().unlimited)
        assertTrue(parse(BalanceMethod.newAPI, """{"data":{"total_granted":"-1.0"}}""").single().unlimited)
        assertInvalid(BalanceMethod.newAPI, """{"data":{"total_granted":100}}""")
        assertInvalid(BalanceMethod.newAPI, """{"data":{"unlimited_quota":"true","total_granted":100}}""")
    }

    @Test
    fun sub2SeparatesWalletFromKeyAndSubscription() {
        val quota = parse(
            BalanceMethod.sub2API,
            """{"isValid":true,"mode":"quota_limited","balance":99,"quota":{"unit":"USD","limit":70,"remaining":60}}""",
        ).single()
        assertAmount("60", quota.remaining)
        assertAmount("70", quota.total)
        assertEquals("USD", quota.unit)
        assertEquals("Sub2API", quota.label)

        val wallet = parse(BalanceMethod.sub2API, """{"isValid":true,"balance":-1}""").single()
        assertAmount("-1", wallet.remaining)
        assertFalse(wallet.unlimited)

        val unlimited = parse(BalanceMethod.sub2API, """{"isValid":true,"remaining":-1}""").single()
        assertTrue(unlimited.unlimited)
        assertNull(unlimited.remaining)
        assertEquals("points", unlimited.unit)

        val walletWithRootUnit = parse(BalanceMethod.sub2API, """{"isValid":true,"unit":"cny","balance":"8.5"}""").single()
        assertEquals("CNY", walletWithRootUnit.unit)
        assertAmount("8.5", walletWithRootUnit.remaining)

        assertRejected(BalanceMethod.sub2API, """{"isValid":false,"remaining":8}""")
        assertInvalid(BalanceMethod.sub2API, """{"remaining":8}""")
        assertInvalid(BalanceMethod.sub2API, """{"isValid":"true","remaining":8}""")
        assertInvalid(BalanceMethod.sub2API, """{"isValid":true,"remaining":-2}""")
        assertInvalid(BalanceMethod.sub2API, """{"isValid":true,"mode":"quota_limited","quota":{"remaining":null}}""")
    }

    @Test
    fun kimiWindowsAreIndependent() {
        val rows = parse(
            BalanceMethod.kimiCode,
            """{"usage":{"limit":100,"remaining":68,"resetTime":"2026-12-16T06:45:34.123456789Z"},
               "limits":[{"window":{"duration":5,"timeUnit":"HOUR"},"detail":{"limit":50,"remaining":6,"resetTime":1800000000000}}]}""",
        )
        assertEquals(2, rows.size)
        assertEquals("Kimi Code", rows[0].label)
        assertEquals("count", rows[0].unit)
        assertAmount("68", rows[0].remaining)
        assertAmount("100", rows[0].total)
        assertEquals(1797403534123L, rows[0].resetAt)
        assertEquals("5h", rows[1].label)
        assertAmount("6", rows[1].remaining)
        assertAmount("50", rows[1].total)
        assertEquals(1800000000000L, rows[1].resetAt)

        val cached = parse(
            BalanceMethod.kimiCode,
            """{"limits":[
                {"detail":{"timeUnit":"DAY","duration":7,"limit":100,"used":30,"resetTime":1800000000}},
                {"window":{"duration":1,"timeUnit":"MINUTE"},"limit":10,"used":4,"reset_at":"2026-12-16T06:45:34Z"},
                {"duration":30,"timeUnit":"SECOND","limit":5,"remaining":5},
                {"window":{"duration":90000,"timeUnit":"HOUR"},"limit":10,"remaining":3},
                {"window":{"duration":2,"timeUnit":"FORTNIGHT"},"limit":10,"remaining":3}
            ]}""",
        )
        assertEquals(listOf("7d", "1m", "30s", "Kimi Code · 4", "Kimi Code · 5"), cached.map { it.label })
        assertAmount("70", cached[0].remaining)
        assertEquals(1800000000000L, cached[0].resetAt)
        assertAmount("6", cached[1].remaining)
        assertEquals(1797403534000L, cached[1].resetAt)
        assertNull(cached[3].resetAt)
        assertNull(cached[4].resetAt)

        // Out-of-range windows and timestamps are never coerced into zero.
        val outOfRange = parse(
            BalanceMethod.kimiCode,
            """{"limits":[
                {"limit":0,"remaining":0},
                {"limit":10,"remaining":11},
                {"limit":10,"remaining":-1},
                {"limit":10},
                {"limit":10,"remaining":5,"resetTime":0},
                {"limit":10,"remaining":5,"resetTime":-5},
                {"limit":10,"remaining":5,"resetTime":253402300800},
                {"limit":10,"remaining":5,"resetTime":"not-a-date"}
            ]}""",
        )
        assertEquals(4, outOfRange.size)
        assertTrue(outOfRange.all { it.resetAt == null })
        assertInvalid(BalanceMethod.kimiCode, """{"usage":{"limit":100}}""")
    }

    @Test
    fun zhipuConvertsSpentAndResets() {
        val rows = parse(
            BalanceMethod.zhipu,
            """{"success":true,"code":200,"data":{"limits":[
                {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":80,"nextResetTime":1800000000000},
                {"type":"CREDIT_LIMIT","unit":6,"percentage":25,"nextResetTime":1800000000},
                {"type":"TIME_LIMIT","percentage":100}
            ]}}""",
        )
        assertEquals(3, rows.size)
        assertAmount("20", rows[0].remaining)
        assertAmount("75", rows[1].remaining)
        assertAmount("0", rows[2].remaining)
        assertEquals("percent", rows[0].unit)
        assertAmount("100", rows[0].total)
        assertEquals(1800000000000L, rows[0].resetAt)
        assertEquals(rows[0].resetAt, rows[1].resetAt)
        assertNull(rows[2].resetAt)
        assertNotEquals(rows[0].label, rows[1].label)
        assertEquals("GLM · Tokens · 5h", rows[0].label)
        assertEquals("GLM · Credits · 7d", rows[1].label)
        assertEquals("GLM · Tools", rows[2].label)

        val boundedHours = parse(
            BalanceMethod.zhipu,
            """{"data":{"limits":[
                {"type":"TOKENS_LIMIT","unit":3,"number":200,"percentage":10},
                {"type":"UNKNOWN_SERVER_TYPE","percentage":10}
            ]}}""",
        )
        assertEquals(listOf("GLM · Tokens"), boundedHours.map { it.label })
        assertInvalid(BalanceMethod.zhipu, """{"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":101}]}}""")
        assertInvalid(BalanceMethod.zhipu, """{"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":-1}]}}""")
        assertInvalid(BalanceMethod.zhipu, """{"data":{"limits":[{"type":"UNKNOWN","percentage":10}]}}""")
    }

    @Test
    fun miniMaxRespectsWindowStatus() {
        val rows = parse(
            BalanceMethod.miniMax,
            """{"base_resp":{"status_code":0},"model_remains":[
                {"model_name":"general","current_interval_remaining_percent":72,"end_time":1800000000,
                 "current_weekly_remaining_percent":75,"current_weekly_status":2},
                {"model_name":"internal-id","current_interval_status":3},
                {"model_name":"video","current_interval_total_count":0,"current_weekly_total_count":0,
                 "current_interval_status":3,"current_weekly_status":3}
            ]}""",
        )
        assertEquals(3, rows.size)
        assertAmount("72", rows[0].remaining)
        assertAmount("0", rows[1].remaining)
        assertNull(rows[2].remaining)
        assertEquals("MiniMax", rows[0].label)
        assertEquals("MiniMax · 7d", rows[1].label)
        assertEquals(1800000000000L, rows[0].resetAt)
        assertTrue(rows[2].unlimited)
        assertNull(rows[2].total)
        assertFalse(rows[2].label.contains("internal-id"))

        val hostileName = parse(
            BalanceMethod.miniMax,
            """{"base_resp":{"status_code":0},"model_remains":[
                {"model_name":"<script>alert(1)</script>","current_interval_remaining_percent":40},
                {"model_name":"audio","current_interval_status":3,"current_weekly_remaining_percent":120},
                {"model_name":"","current_interval_remaining_percent":50}
            ]}""",
        )
        assertEquals(listOf("MiniMax · 1", "Audio"), hostileName.map { it.label })
        assertAmount("40", hostileName[0].remaining)
        assertTrue(hostileName[1].unlimited)

        assertRejected(
            BalanceMethod.miniMax,
            """{"base_resp":{"status_code":1004},"model_remains":[{"model_name":"general","current_interval_remaining_percent":50}]}""",
        )
        assertInvalid(BalanceMethod.miniMax, """{"model_remains":[]}""")
        assertInvalid(BalanceMethod.miniMax, """{"base_resp":{"status_code":0},"model_remains":[]}""")
    }

    @Test
    fun failuresNeverBecomeZeroOrUnlimited() {
        val failures = mapOf(
            BalanceMethod.deepSeek to """{"balance_infos":[{"currency":"USD","total_balance":"0 unavailable"}]}""",
            BalanceMethod.moonshot to """{"code":401,"data":{"available_balance":99}}""",
            BalanceMethod.stepFun to """{"balance":false}""",
            BalanceMethod.mimo to """{"balance_infos":[{"currency":"CNY","total_available":30}]}""",
            BalanceMethod.openRouter to """{"data":{"usage":12}}""",
            BalanceMethod.newAPI to """{"success":false,"data":{"total_available":50}}""",
            BalanceMethod.sub2API to """{"isValid":false,"remaining":8}""",
            BalanceMethod.kimiCode to """{"usage":{"limit":100}}""",
            BalanceMethod.zhipu to """{"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":101}]}}""",
            BalanceMethod.miniMax to """{"base_resp":{"status_code":1004},"model_remains":[{"model_name":"general","current_interval_remaining_percent":50}]}""",
        )
        assertEquals(BalanceMethod.entries.size, failures.size)
        val rejected = setOf(BalanceMethod.moonshot, BalanceMethod.newAPI, BalanceMethod.sub2API, BalanceMethod.miniMax)
        for ((method, body) in failures) {
            if (method in rejected) {
                assertRejected(method, body)
            } else {
                assertInvalid(method, body)
            }
            assertInvalid(method, "{}")
        }
    }

    @Test
    fun commonEnvelopeSeparatesRejectionFromMalformedPayload() {
        val validDeepSeek = """"balance_infos":[{"currency":"USD","total_balance":"1"}]"""
        assertRejected(BalanceMethod.deepSeek, """{"error":{"message":"bad key"},$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"error":"bad key",$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"error":false,$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"success":false,$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"success":"true",$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"success":1,$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"success":null,$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"code":401,$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"code":"401",$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"code":false,$validDeepSeek}""")
        assertRejected(BalanceMethod.deepSeek, """{"code":null,$validDeepSeek}""")

        for (envelope in listOf("""{"error":null}""", """{"code":0}""", """{"code":0.0}""", """{"code":200}""", """{"code":"200"}""", """{"code":true,"success":true}""")) {
            val body = envelope.dropLast(1) + ",$validDeepSeek}"
            assertAmount("1", parse(BalanceMethod.deepSeek, body).single().remaining)
        }
    }

    @Test
    fun malformedOversizedDeepAndExcessiveResponsesFailClosed() {
        for (body in listOf("", "[]", "null", "123", "\"str\"", "true", "{bad", """{"a":1,}""", """{"a":1} trailing""")) {
            assertInvalid(BalanceMethod.deepSeek, body)
        }
        assertThrows(IllegalArgumentException::class.java) {
            BalanceMethod.deepSeek.parse(byteArrayOf(0x7B, 0x22, 0xFF.toByte(), 0x22, 0x3A, 0x31, 0x7D))
        }

        // Exactly 512 KiB of whitespace-padded valid JSON is accepted; +1 byte is rejected.
        val compact = """{"balance_infos":[{"currency":"USD","total_balance":"1"}]}"""
        val exactLimit = compact + " ".repeat(512 * 1024 - compact.toByteArray(Charsets.UTF_8).size)
        assertAmount("1", parse(BalanceMethod.deepSeek, exactLimit).single().remaining)
        assertInvalid(BalanceMethod.deepSeek, exactLimit + " ")

        // Deep nesting is bounded even inside an otherwise valid wallet row.
        val deepExtra = """{"balance_infos":[{"currency":"USD","total_balance":"1","extra":""" +
            "[".repeat(150) + "]".repeat(150) + "}]}"
        assertInvalid(BalanceMethod.deepSeek, deepExtra)
        // Braces inside JSON strings never count toward nesting depth.
        val bracesInString = """{"balance_infos":[{"currency":"USD","total_balance":"1","note":"${"{{".repeat(200)}"}]}"""
        assertAmount("1", parse(BalanceMethod.deepSeek, bracesInString).single().remaining)

        val wallet = """{"currency":"USD","total_balance":"1"}"""
        val maxRows = """{"balance_infos":[${List(128) { wallet }.joinToString(",")}]}"""
        assertEquals(128, parse(BalanceMethod.deepSeek, maxRows).size)
        val tooManyRows = """{"balance_infos":[${List(129) { wallet }.joinToString(",")}]}"""
        assertInvalid(BalanceMethod.deepSeek, tooManyRows)
    }
}
