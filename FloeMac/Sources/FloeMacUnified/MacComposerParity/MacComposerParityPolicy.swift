// SPDX-License-Identifier: MPL-2.0
//
// FloeMacUnified MacComposerParity — deterministic ownership, balance-chip
// and continuation-latch rules shared by the Mac chat composer. Kept free of
// SwiftUI/AppKit so the exact production rules can be exercised by a
// standalone lightweight test binary.

import Foundation

enum MacComposerParityPolicy {
    /// Identity of the composer owner at the instant a control is activated.
    /// Every asynchronous completion re-checks this token before publishing UI
    /// state, so switching tasks mid-flight never attributes a balance query
    /// or a continuation error to another task.
    struct OwnerToken: Equatable, Sendable {
        let conversationID: UUID?
        let draftSelectionID: UUID
        let modelID: UUID?

        func stillOwns(conversationID currentConversation: UUID?, draftSelectionID currentDraft: UUID) -> Bool {
            conversationID == currentConversation && draftSelectionID == currentDraft
        }
    }

    // MARK: - Account balance chip

    struct BalanceChipInput: Equatable, Sendable {
        var hidden: Bool
        var enabled: Bool
        var busy: Bool
        var stale: Bool
        var hasIssue: Bool
        var remaining: Decimal?
        var total: Decimal?
        var unit: String
        var unlimited: Bool
        var lowThreshold: Decimal?
        var resetAt: Date?
    }

    struct BalanceChipOutput: Equatable, Sendable {
        var text: String
        var symbol: String
        var warning: Bool
    }

    static func isLowBalance(remaining: Decimal?, total: Decimal?, unlimited: Bool,
                             stale: Bool, hidden: Bool, threshold: Decimal?) -> Bool {
        guard !stale, !hidden, !unlimited, let left = remaining else { return false }
        if let threshold { return left < threshold }
        if left <= 0 { return true }
        guard let total, total > 0 else { return false }
        let fraction = (left as NSDecimalNumber).dividing(by: total as NSDecimalNumber).doubleValue
        return fraction < 0.2
    }

    static func formatBalanceAmount(_ value: Decimal, unit: String, isChinese: Bool) -> String {
        let rounded = value.formatted(.number.precision(.fractionLength(0...8)))
        let text = value != 0 && abs(value) < Decimal(sign: .plus, exponent: -8, significand: 1)
            ? NSDecimalNumber(decimal: value).stringValue : rounded
        switch unit {
        case "percent": return text + "%"
        case "points": return isChinese ? text + " 点" : text + " points"
        case "count": return isChinese ? text + " 次" : text + " uses"
        default: return unit + " " + text
        }
    }

    static func balanceItemHeadline(remaining: Decimal?, total: Decimal?, unit: String,
                                    unlimited: Bool, isChinese: Bool) -> String {
        func bt(_ zh: String, _ en: String) -> String { isChinese ? zh : en }
        if unlimited { return bt("未设上限", "No limit") }
        if let remaining { return formatBalanceAmount(remaining, unit: unit, isChinese: isChinese) }
        if let total { return bt("上限 ", "Limit ") + formatBalanceAmount(total, unit: unit, isChinese: isChinese) }
        return bt("暂时查不到", "Unavailable")
    }

    static func balanceChip(_ input: BalanceChipInput, now: Date = Date(), isChinese: Bool) -> BalanceChipOutput {
        func bt(_ zh: String, _ en: String) -> String { isChinese ? zh : en }
        let expired = input.resetAt.map { $0 <= now } ?? false
        let remaining = expired ? nil : input.remaining
        let total = expired ? nil : input.total
        let low = input.enabled && !input.hasIssue && isLowBalance(
            remaining: remaining, total: total, unlimited: input.unlimited,
            stale: input.stale, hidden: input.hidden, threshold: input.lowThreshold)
        let warning = input.enabled && !input.hidden && (low || input.hasIssue)
        let symbol: String
        if input.busy { symbol = "arrow.triangle.2.circlepath" }
        else if warning { symbol = "exclamationmark.circle" }
        else if input.stale, remaining != nil { symbol = "clock" }
        else { symbol = "creditcard" }

        let text: String
        if !input.enabled { text = bt("余额", "Balance") }
        else if input.hidden { text = "••••" }
        else if input.unlimited, remaining != nil || total != nil {
            text = (input.stale ? bt("上次 ", "Last ") : "") + bt("未设上限", "No limit")
        } else if let amount = remaining {
            let prefix = input.stale ? bt("上次 ", "Last ") : ""
            if ["CNY", "USD"].contains(input.unit) {
                let rounded = amount.formatted(.number.precision(.fractionLength(2...6)))
                let tiny = amount != 0 && abs(amount) < Decimal(sign: .plus, exponent: -6, significand: 1)
                let number = tiny ? NSDecimalNumber(decimal: amount).stringValue : rounded
                text = prefix + (input.unit == "CNY" ? "¥" : "$") + number
            } else if input.unit == "percent" {
                text = prefix + amount.formatted(.number.precision(.fractionLength(0...8))) + "%"
            } else {
                text = prefix + amount.formatted(.number.precision(.fractionLength(0...8)))
            }
        } else if input.hasIssue { text = bt("查询失败", "Check failed") }
        else { text = input.busy ? bt("查询中", "Checking") : bt("余额", "Balance") }
        return BalanceChipOutput(text: text, symbol: symbol, warning: warning)
    }

    /// Seconds until a manual refresh is allowed (30s per-account cooldown and
    /// any server Retry-After backoff).
    static func manualRefreshCooldownSeconds(next: Date, last: Date, now: Date = Date()) -> Int {
        let ready = max(next, last.addingTimeInterval(30))
        return max(0, Int(ceil(ready.timeIntervalSince(now))))
    }

    // MARK: - Truncated-answer continuation latch

    struct ContinuationRequest: Equatable, Sendable {
        let runID: UUID
        let owner: OwnerToken
    }

    enum ContinuationBegin: Equatable, Sendable {
        case started(ContinuationRequest)
        case rejected
    }

    static func beginContinuation(runID: UUID, latestRunID: UUID?, owner: OwnerToken,
                                  inFlight: ContinuationRequest?, isSending: Bool,
                                  isLoadingHistory: Bool, isTerminating: Bool,
                                  provenTruncated: Bool) -> ContinuationBegin {
        guard inFlight == nil, !isSending, !isLoadingHistory, !isTerminating,
              provenTruncated, latestRunID == runID, owner.modelID != nil else { return .rejected }
        return .started(ContinuationRequest(runID: runID, owner: owner))
    }

    /// Only the request that is still in flight may clear the latch; only the
    /// exact visible owner may receive a late error. A completion arriving after
    /// the user switched tasks never clears or writes into the new task.
    static func finishContinuation(_ request: ContinuationRequest, inFlight: ContinuationRequest?,
                                   currentConversation: UUID?, currentDraft: UUID) -> (clearLatch: Bool, publishToVisibleOwner: Bool) {
        guard inFlight == request else { return (false, false) }
        return (true, request.owner.stillOwns(conversationID: currentConversation, draftSelectionID: currentDraft))
    }
}
