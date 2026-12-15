// SPDX-License-Identifier: MPL-2.0
//
// Read-only provider balance protocol adapters (ten methods), ported from
// FloeProviders/ProviderBalance.swift (v1.8.105). Pure protocol only: no
// transport, credential storage, persistence or UI. Labels identify known
// currencies, windows or product groups, never arbitrary server text.
package com.floe.android.host.balance

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import java.io.ByteArrayOutputStream
import java.math.BigDecimal
import java.math.RoundingMode
import java.net.URI
import java.net.URISyntaxException
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.time.Instant
import java.time.format.DateTimeParseException
import java.util.Currency
import java.util.Locale

/** A single independent amount. A null amount is never an inferred zero. */
internal data class BalanceItem(
    val label: String,
    val unit: String,
    val remaining: BigDecimal? = null,
    val total: BigDecimal? = null,
    val resetAt: Long? = null,
    val unlimited: Boolean = false,
    val toppedUp: BigDecimal? = null,
    val granted: BigDecimal? = null,
)

/** The upstream explicitly rejected the query or reported an invalid key/plan. */
internal class BalanceRejected : Exception("Provider rejected the balance query")

internal enum class BalanceMethod {
    deepSeek,
    moonshot,
    stepFun,
    mimo,
    openRouter,
    newAPI,
    sub2API,
    kimiCode,
    zhipu,
    miniMax;

    val rawAuthorization: Boolean
        get() = this == zhipu

    /**
     * Builds the balance endpoint bound to [base], or returns null when the
     * base URL is invalid or does not match this method's official product.
     * The caller must bind the credential to this origin and refuse redirects.
     */
    fun endpoint(base: String): String? {
        val parts = checkedOrigin(base) ?: return null
        if (this == newAPI || this == sub2API) {
            // Explicit gateway choice: only strip the final API version,
            // preserving the existing port, deployment prefix and encoding.
            var prefix = parts.path
            if (prefix.endsWith("/")) prefix = prefix.dropLast(1)
            if (prefix.endsWith("/v1")) prefix = prefix.dropLast(3)
            val suffix = if (this == newAPI) "/api/usage/token" else "/v1/usage"
            return "https://" + parts.authority + prefix + suffix
        }
        if (suggested(parts) != this) return null
        val path = when (this) {
            deepSeek -> "/user/balance"
            moonshot -> "/v1/users/me/balance"
            stepFun -> "/v1/accounts"
            mimo -> "/v1/platform/balance"
            openRouter -> "/api/v1/key"
            kimiCode -> "/coding/v1/usages"
            zhipu -> "/api/monitor/usage/quota/limit"
            miniMax -> "/v1/token_plan/remains"
            newAPI, sub2API -> return null
        }
        return "https://" + parts.authority + path
    }

    /**
     * Parses a bounded JSON response. [base] selects the regional wallet for
     * Moonshot/StepFun when the body omits currency and, when non-null, must
     * itself be a valid endpoint for this method.
     *
     * @throws BalanceRejected when the upstream reports a business rejection.
     * @throws IllegalArgumentException for an invalid base or malformed/invalid payload.
     */
    fun parse(data: ByteArray, base: String? = null): List<BalanceItem> {
        if (base != null && endpoint(base) == null) {
            throw IllegalArgumentException("Invalid balance base URL")
        }
        if (data.size > MAX_RESPONSE_BYTES) {
            throw IllegalArgumentException("Balance response exceeds 512 KiB")
        }
        val root = decodeObject(data)
        if (root.containsKey("error") && root["error"] !is JsonNull) {
            throw BalanceRejected()
        }
        if (root.containsKey("success") && root["success"] != JsonPrimitive(true)) {
            throw BalanceRejected()
        }
        val code = root["code"]
        if (code != null) {
            val numeric = number(code)
            val accepted = flag(code) == true ||
                numeric?.let { it.compareTo(ZERO) == 0 || it.compareTo(TWO_HUNDRED) == 0 } == true
            if (!accepted) throw BalanceRejected()
        }
        val rows: List<BalanceItem> = when (this) {
            deepSeek, mimo -> walletRows(root)
            moonshot, stepFun -> regionalRows(root, base)
            openRouter -> listOf(openRouterRow(root))
            newAPI -> listOf(newApiRow(root))
            sub2API -> listOf(sub2Row(root))
            kimiCode -> kimiRows(root)
            zhipu -> zhipuRows(root)
            miniMax -> miniMaxRows(root)
        }
        if (rows.isEmpty() || rows.size > MAX_ITEMS) {
            throw IllegalArgumentException("Balance response has no usable rows")
        }
        return rows
    }

    private fun walletRows(root: JsonObject): List<BalanceItem> =
        objects(root["balance_infos"]).mapNotNull { wallet ->
            val unit = currency(wallet["currency"]) ?: return@mapNotNull null
            if (this == mimo) {
                val total = number(wallet["total_available"]) ?: return@mapNotNull null
                val frozen = number(wallet["frozen_balance"])?.takeIf { it >= ZERO }
                    ?: return@mapNotNull null
                BalanceItem(label = unit, unit = unit, remaining = total.subtract(frozen))
            } else {
                val total = number(wallet["total_balance"]) ?: return@mapNotNull null
                BalanceItem(
                    label = unit,
                    unit = unit,
                    remaining = total,
                    toppedUp = number(wallet["topped_up_balance"]),
                    granted = number(wallet["granted_balance"]),
                )
            }
        }

    private fun regionalRows(root: JsonObject, base: String?): List<BalanceItem> {
        val isMoonshot = this == moonshot
        val body = (if (isMoonshot) root["data"] as? JsonObject else root)
            ?: throw IllegalArgumentException("Missing regional balance data")
        val balance = number(body[if (isMoonshot) "available_balance" else "balance"])
            ?: throw IllegalArgumentException("Missing regional balance")
        // Never assume a Chinese wallet and its international sibling match.
        val unit = currency(body["currency"]) ?: base?.let {
            val host = URI(it).host?.lowercase(Locale.ROOT)
            if (host?.endsWith(".ai") == true) "USD" else "CNY"
        } ?: throw IllegalArgumentException("Missing wallet currency")
        return listOf(BalanceItem(label = unit, unit = unit, remaining = balance))
    }

    private fun openRouterRow(root: JsonObject): BalanceItem {
        val key = root["data"] as? JsonObject
            ?: throw IllegalArgumentException("Missing OpenRouter key data")
        if (key["limit"] is JsonNull) {
            return BalanceItem(label = "OpenRouter", unit = "USD", unlimited = true)
        }
        val cap = number(key["limit"])?.takeIf { it >= ZERO }
            ?: throw IllegalArgumentException("Invalid OpenRouter key limit")
        var left = number(key["limit_remaining"])
        val limitReset = key["limit_reset"]
        // Periodic caps must not subtract cumulative usage.
        if (left == null && (limitReset == null || limitReset is JsonNull)) {
            val used = number(key["usage"])?.takeIf { it >= ZERO }
            if (used != null) left = cap.subtract(used)
        }
        val remaining = left ?: throw IllegalArgumentException("Missing OpenRouter remaining quota")
        return BalanceItem(label = "OpenRouter", unit = "USD", remaining = remaining, total = cap)
    }

    private fun newApiRow(root: JsonObject): BalanceItem {
        val key = root["data"] as? JsonObject
            ?: throw IllegalArgumentException("Missing New API token data")
        val total = number(key["total_granted"])
        if (flag(key["unlimited_quota"]) == true || total?.compareTo(MINUS_ONE) == 0) {
            return BalanceItem(label = "New API", unit = "points", unlimited = true)
        }
        val left = number(key["total_available"])
            ?: throw IllegalArgumentException("Missing New API available quota")
        return BalanceItem(label = "New API", unit = "points", remaining = left, total = total)
    }

    private fun sub2Row(root: JsonObject): BalanceItem {
        val valid = flag(root["isValid"])
            ?: throw IllegalArgumentException("Missing Sub2API isValid")
        if (!valid) throw BalanceRejected()
        val quota = root["quota"] as? JsonObject
        val unit = currency(root["unit"] ?: quota?.get("unit")) ?: "points"
        if (string(root["mode"]) == "quota_limited" || quota?.get("remaining") != null) {
            val left = number(quota?.get("remaining"))
                ?: throw IllegalArgumentException("Missing Sub2API quota remaining")
            return BalanceItem(
                label = "Sub2API",
                unit = unit,
                remaining = left,
                total = number(quota?.get("limit")),
            )
        }
        number(root["balance"])?.let { wallet ->
            return BalanceItem(label = "Sub2API", unit = unit, remaining = wallet)
        }
        val remaining = number(root["remaining"])
            ?.takeIf { it >= ZERO || it.compareTo(MINUS_ONE) == 0 }
            ?: throw IllegalArgumentException("Invalid Sub2API remaining quota")
        val unlimited = remaining.compareTo(MINUS_ONE) == 0
        return BalanceItem(
            label = "Sub2API",
            unit = unit,
            remaining = if (unlimited) null else remaining,
            unlimited = unlimited,
        )
    }

    private fun kimiRows(root: JsonObject): List<BalanceItem> {
        val items = mutableListOf<BalanceItem>()
        fun append(detail: JsonObject, label: String) {
            val limit = number(detail["limit"])?.takeIf { it > ZERO } ?: return
            var left = number(detail["remaining"])
            if (left == null) {
                val used = number(detail["used"])?.takeIf { it >= ZERO }
                if (used != null) left = limit.subtract(used)
            }
            if (left == null || left < ZERO || left > limit) return
            items.add(
                BalanceItem(
                    label = label,
                    unit = "count",
                    remaining = left,
                    total = limit,
                    resetAt = reset(detail["resetTime"] ?: detail["reset_at"]),
                )
            )
        }
        (root["usage"] as? JsonObject)?.let { append(it, "Kimi Code") }
        objects(root["limits"]).forEachIndexed { index, item ->
            val detail = item["detail"] as? JsonObject ?: item
            val window = item["window"] as? JsonObject ?: JsonObject(emptyMap())
            val unit = string(window["timeUnit"] ?: item["timeUnit"] ?: detail["timeUnit"])
            val rawDuration = window["duration"] ?: item["duration"] ?: detail["duration"]
            val duration = number(rawDuration)
            val symbol = unit?.uppercase(Locale.ROOT)?.let { WINDOW_SUFFIXES[it] }
            if (duration != null && duration > ZERO && duration <= SECONDS_PER_DAY && symbol != null) {
                append(detail, "${duration.stripTrailingZeros().toPlainString()}$symbol")
            } else {
                append(detail, "Kimi Code · ${index + 1}")
            }
        }
        return items
    }

    private fun zhipuRows(root: JsonObject): List<BalanceItem> {
        val data = root["data"] as? JsonObject ?: return emptyList()
        return objects(data["limits"]).mapNotNull { item ->
            val used = percent(item["percentage"]) ?: return@mapNotNull null
            val type = string(item["type"]) ?: return@mapNotNull null
            val group = when (type.uppercase(Locale.ROOT)) {
                "TIME_LIMIT" -> "GLM · Tools"
                "CREDIT_LIMIT" -> "GLM · Credits"
                "TOKENS_LIMIT" -> "GLM · Tokens"
                else -> return@mapNotNull null
            }
            var label = group
            if (number(item["unit"])?.compareTo(SIX) == 0) label += " · 7d"
            if (number(item["unit"])?.compareTo(THREE) == 0) {
                val hours = number(item["number"])
                if (hours != null && hours > ZERO && hours <= MAX_WINDOW_HOURS) {
                    label += " · ${hours.stripTrailingZeros().toPlainString()}h"
                }
            }
            BalanceItem(
                label = label,
                unit = "percent",
                remaining = HUNDRED.subtract(used),
                total = HUNDRED,
                resetAt = reset(item["nextResetTime"]),
            )
        }
    }

    private fun miniMaxRows(root: JsonObject): List<BalanceItem> {
        val response = root["base_resp"] as? JsonObject
            ?: throw IllegalArgumentException("Missing MiniMax base_resp")
        val code = number(response["status_code"])
            ?: throw IllegalArgumentException("Missing MiniMax status_code")
        if (code.compareTo(ZERO) != 0) throw BalanceRejected()
        val items = mutableListOf<BalanceItem>()
        objects(root["model_remains"]).forEachIndexed { index, model ->
            val name = string(model["model_name"])?.takeIf { it.isNotEmpty() }
                ?: return@forEachIndexed
            val label = MINIMAX_GROUPS[name.lowercase(Locale.ROOT)] ?: "MiniMax · ${index + 1}"
            if (number(model["current_interval_status"])?.compareTo(THREE) == 0 &&
                number(model["current_weekly_status"])?.compareTo(THREE) == 0 &&
                number(model["current_interval_total_count"])?.compareTo(ZERO) == 0 &&
                number(model["current_weekly_total_count"])?.compareTo(ZERO) == 0
            ) {
                return@forEachIndexed
            }
            for (weekly in listOf(false, true)) {
                val key = if (weekly) "current_weekly" else "current_interval"
                val state = number(model[key + "_status"])
                val unlimited = state?.compareTo(THREE) == 0
                val value = when {
                    state?.compareTo(TWO) == 0 -> ZERO
                    else -> percent(model[key + "_remaining_percent"])
                }
                if (!unlimited && value == null) continue
                items.add(
                    BalanceItem(
                        label = label + if (weekly) " · 7d" else "",
                        unit = "percent",
                        remaining = if (unlimited) null else value,
                        total = if (unlimited) null else HUNDRED,
                        resetAt = reset(model[if (weekly) "weekly_end_time" else "end_time"]),
                        unlimited = unlimited,
                    )
                )
            }
        }
        return items
    }

    companion object {
        fun suggested(base: String): BalanceMethod? {
            val parts = checkedOrigin(base) ?: return null
            return suggested(parts)
        }

        private fun suggested(parts: CheckedOrigin): BalanceMethod? {
            if (parts.port != -1 && parts.port != 443) return null
            val path = parts.path.trim('/')
            return when (parts.host.lowercase(Locale.ROOT)) {
                "api.deepseek.com" ->
                    if (path in DEEPSEEK_PATHS) deepSeek else null
                "api.moonshot.cn", "api.moonshot.ai" ->
                    if (path in MOONSHOT_PATHS) moonshot else null
                "api.stepfun.com", "api.stepfun.ai" ->
                    if (path in STEPFUN_PATHS) stepFun else null
                "api.xiaomimimo.com" ->
                    if (path in MIMO_PATHS) mimo else null
                "openrouter.ai" ->
                    if (path in OPENROUTER_PATHS) openRouter else null
                "api.kimi.com", "api.kimi.ai" ->
                    if (path in KIMI_PATHS) kimiCode else null
                "open.bigmodel.cn", "api.z.ai" ->
                    if (path in ZHIPU_PATHS) zhipu else null
                "api.minimaxi.com", "api.minimax.cn", "api.minimax.io" ->
                    if (path in MINIMAX_PATHS) miniMax else null
                else -> null
            }
        }
    }
}

private const val MAX_RESPONSE_BYTES = 512 * 1024
private const val MAX_ITEMS = 128
private const val MAX_JSON_DEPTH = 128

private val ZERO = BigDecimal.ZERO
private val TWO = BigDecimal(2)
private val THREE = BigDecimal(3)
private val SIX = BigDecimal(6)
private val HUNDRED = BigDecimal(100)
private val TWO_HUNDRED = BigDecimal(200)
private val MINUS_ONE = BigDecimal(-1)
private val SECONDS_PER_DAY = BigDecimal(86_400)
private val MAX_WINDOW_HOURS = BigDecimal(168)
private val MILLIS_THRESHOLD = BigDecimal("1000000000000")
private val MAX_RESET_SECONDS = BigDecimal("253402300800")
private val MAX_RESET_MILLIS = MAX_RESET_SECONDS.multiply(MILLIS_THRESHOLD)

private val DEEPSEEK_PATHS = setOf("", "v1", "anthropic", "beta")
private val MOONSHOT_PATHS = setOf("", "v1", "anthropic")
private val STEPFUN_PATHS = setOf("", "v1")
private val MIMO_PATHS = setOf("", "v1", "anthropic")
private val OPENROUTER_PATHS = setOf("", "api", "api/v1")
private val KIMI_PATHS = setOf("coding", "coding/v1")
private val ZHIPU_PATHS = setOf("api/coding", "api/coding/paas/v4")
private val MINIMAX_PATHS = setOf("", "v1", "anthropic")

private val WINDOW_SUFFIXES = mapOf(
    "MINUTE" to "m",
    "HOUR" to "h",
    "DAY" to "d",
    "SECOND" to "s",
)
private val MINIMAX_GROUPS = mapOf(
    "general" to "MiniMax",
    "video" to "Video",
    "image" to "Image",
    "audio" to "Audio",
)

private val json = Json {
    isLenient = false
    allowTrailingComma = false
}

private val numberPattern = Regex("^-?[0-9]+(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]{1,3})?$")

private val isoCurrencies: Set<String> by lazy(LazyThreadSafetyMode.PUBLICATION) {
    Currency.getAvailableCurrencies().mapTo(HashSet()) { it.currencyCode }
}

private data class CheckedOrigin(
    val authority: String,
    val host: String,
    val port: Int,
    val path: String,
)

private fun checkedOrigin(base: String): CheckedOrigin? {
    val uri = try {
        URI(base)
    } catch (_: URISyntaxException) {
        return null
    } catch (_: IllegalArgumentException) {
        return null
    }
    if (!uri.scheme.equals("https", ignoreCase = true)) return null
    val host = uri.host?.takeIf { it.isNotEmpty() } ?: return null
    if (uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null) return null
    val port = uri.port
    if (port != -1 && port !in 1..65535) return null
    val authority = uri.rawAuthority ?: return null
    if (authority.endsWith(":") || authority.contains("@")) return null
    val path = uri.rawPath ?: ""
    if (path.contains("//")) return null
    for (rawSegment in path.split('/')) {
        if (rawSegment.isEmpty()) continue
        val segment = decodePathSegment(rawSegment) ?: return null
        if (segment == "." || segment == ".." || segment.contains('/') ||
            segment.contains('\\') || segment.contains('%') ||
            segment.any { Character.isISOControl(it) }
        ) {
            return null
        }
    }
    return CheckedOrigin(authority = authority, host = host, port = port, path = path)
}

/** Strictly decodes one percent-encoded path segment without treating '+' as space. */
private fun decodePathSegment(raw: String): String? {
    if (!raw.contains('%')) return raw
    val bytes = ByteArrayOutputStream(raw.length)
    var index = 0
    while (index < raw.length) {
        if (raw[index] == '%') {
            if (index + 2 >= raw.length) return null
            val hi = raw[index + 1].digitToIntOrNull(16) ?: return null
            val lo = raw[index + 2].digitToIntOrNull(16) ?: return null
            bytes.write((hi shl 4) or lo)
            index += 3
        } else {
            val start = index
            while (index < raw.length && raw[index] != '%') index++
            bytes.write(raw.substring(start, index).toByteArray(Charsets.UTF_8))
        }
    }
    return decodeUtf8(bytes.toByteArray())
}

private fun decodeUtf8(bytes: ByteArray): String? = try {
    Charsets.UTF_8.newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
        .decode(ByteBuffer.wrap(bytes))
        .toString()
} catch (_: CharacterCodingException) {
    null
}

private fun decodeObject(data: ByteArray): JsonObject {
    val text = decodeUtf8(data)
        ?: throw IllegalArgumentException("Balance response is not valid UTF-8")
    if (!hasBoundedDepth(text, MAX_JSON_DEPTH)) {
        throw IllegalArgumentException("Balance response nesting is too deep")
    }
    val element = try {
        json.parseToJsonElement(text)
    } catch (_: Exception) {
        throw IllegalArgumentException("Malformed balance JSON")
    }
    return element as? JsonObject
        ?: throw IllegalArgumentException("Balance response must be a JSON object")
}

private fun hasBoundedDepth(text: String, maxDepth: Int): Boolean {
    var depth = 0
    var inString = false
    var escaped = false
    for (c in text) {
        if (inString) {
            when {
                escaped -> escaped = false
                c == '\\' -> escaped = true
                c == '"' -> inString = false
            }
        } else {
            when (c) {
                '"' -> inString = true
                '{', '[' -> if (++depth > maxDepth) return false
                '}', ']' -> if (depth > 0) depth--
            }
        }
    }
    return true
}

private fun objects(value: JsonElement?): List<JsonObject> =
    (value as? JsonArray)?.mapNotNull { it as? JsonObject } ?: emptyList()

private fun string(value: JsonElement?): String? =
    (value as? JsonPrimitive)?.takeIf { it.isString }?.content

private fun flag(value: JsonElement?): Boolean? =
    (value as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull

private fun number(value: JsonElement?): BigDecimal? {
    val primitive = value as? JsonPrimitive ?: return null
    val raw = if (primitive.isString) {
        primitive.content.trim()
    } else {
        if (primitive is JsonNull || primitive.booleanOrNull != null) return null
        primitive.content
    }
    if (raw.length > 64 || !numberPattern.matches(raw)) return null
    return try {
        BigDecimal(raw)
    } catch (_: NumberFormatException) {
        null
    }
}

private fun percent(value: JsonElement?): BigDecimal? =
    number(value)?.takeIf { it >= ZERO && it <= HUNDRED }

private fun currency(value: JsonElement?): String? {
    val code = string(value)?.uppercase(Locale.ROOT) ?: return null
    return code.takeIf { it in isoCurrencies }
}

/** Numeric values are epoch seconds or milliseconds; strings are ISO-8601 instants. */
private fun reset(value: JsonElement?): Long? {
    val numeric = number(value)
    if (numeric != null) {
        if (numeric >= MILLIS_THRESHOLD) {
            if (numeric <= ZERO || numeric >= MAX_RESET_MILLIS) return null
            return numeric.setScale(0, RoundingMode.DOWN).toLong()
        }
        if (numeric <= ZERO || numeric >= MAX_RESET_SECONDS) return null
        return numeric.multiply(MILLIS_THRESHOLD).setScale(0, RoundingMode.DOWN).toLong()
    }
    val text = string(value)?.takeIf { it.length <= 64 } ?: return null
    return try {
        Instant.parse(text).toEpochMilli()
    } catch (_: DateTimeParseException) {
        null
    } catch (_: ArithmeticException) {
        null
    }
}
