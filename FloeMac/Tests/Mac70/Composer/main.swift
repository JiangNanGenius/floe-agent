import Foundation

var failures: [String] = []
var checks = 0

@MainActor func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    checks += 1
    if !condition() {
        failures.append(name)
        print("FAIL: \(name)")
    }
}

typealias Policy = MacComposerParityPolicy

let conversationA = UUID()
let conversationB = UUID()
let draftA = UUID()
let draftB = UUID()
let modelA = UUID()
let modelB = UUID()
let runA = UUID()
let runB = UUID()

// 1. OwnerToken fencing
let ownerA = Policy.OwnerToken(conversationID: conversationA, draftSelectionID: draftA, modelID: modelA)
check(ownerA.stillOwns(conversationID: conversationA, draftSelectionID: draftA), "owner matches exact conversation + draft selection")
check(!ownerA.stillOwns(conversationID: conversationB, draftSelectionID: draftA), "owner rejects switched conversation")
check(!ownerA.stillOwns(conversationID: conversationA, draftSelectionID: draftB), "owner rejects switched draft selection")
let newDraftOwner = Policy.OwnerToken(conversationID: nil, draftSelectionID: draftA, modelID: nil)
check(newDraftOwner.stillOwns(conversationID: nil, draftSelectionID: draftA), "unsaved draft owner matches nil conversation + draft UUID")

// 2. Low-balance detection
check(Policy.isLowBalance(remaining: Decimal(10), total: Decimal(100), unlimited: false, stale: false, hidden: false, threshold: nil), "10% fraction is low")
check(!Policy.isLowBalance(remaining: Decimal(25), total: Decimal(100), unlimited: false, stale: false, hidden: false, threshold: nil), "25% fraction is not low")
check(Policy.isLowBalance(remaining: Decimal(0), total: nil, unlimited: false, stale: false, hidden: false, threshold: nil), "zero remaining is low")
check(Policy.isLowBalance(remaining: Decimal(50), total: Decimal(100), unlimited: false, stale: false, hidden: false, threshold: Decimal(60)), "saved threshold overrides default fraction")
check(!Policy.isLowBalance(remaining: Decimal(10), total: Decimal(100), unlimited: false, stale: true, hidden: false, threshold: nil), "stale balance never warns as current low")
check(!Policy.isLowBalance(remaining: Decimal(10), total: Decimal(100), unlimited: false, stale: false, hidden: true, threshold: nil), "hidden balance never warns")
check(!Policy.isLowBalance(remaining: Decimal(10), total: Decimal(100), unlimited: true, stale: false, hidden: false, threshold: nil), "unlimited balance never warns")

// 3. Balance chip presentation
func chip(_ input: Policy.BalanceChipInput, now: Date = Date(), zh: Bool = true) -> Policy.BalanceChipOutput {
    Policy.balanceChip(input, now: now, isChinese: zh)
}
let base = Policy.BalanceChipInput(hidden: false, enabled: true, busy: false, stale: false, hasIssue: false,
                                   remaining: Decimal(12850) / 100, total: nil, unit: "CNY",
                                   unlimited: false, lowThreshold: nil, resetAt: nil)
check(chip(base).text == "¥128.50" && !chip(base).warning && chip(base).symbol == "creditcard", "CNY chip formats ¥128.50")
check(chip(base, zh: false).text == "¥128.50", "CNY chip English keeps ¥ symbol")
var usd = base; usd.unit = "USD"; usd.remaining = Decimal(12)
check(chip(usd).text == "$12.00", "USD chip formats $12.00")
var tiny = base; tiny.remaining = Decimal(sign: .plus, exponent: -7, significand: 5)
check(chip(tiny).text.contains("0.0000005"), "tiny positive balance is not rounded to zero")
var pct = base; pct.unit = "percent"; pct.remaining = Decimal(45)
check(chip(pct).text == "45%", "percent chip appends %")
var unlimited = base; unlimited.unlimited = true
check(chip(unlimited).text == "未设上限" && chip(unlimited, zh: false).text == "No limit", "unlimited chip is bilingual")
var noTotalSmall = base; noTotalSmall.remaining = Decimal(1)
check(!chip(noTotalSmall).warning, "unknown total without explicit threshold does not guess low (iPad parity)")
var low = base; low.remaining = Decimal(1); low.total = Decimal(100)
check(chip(low).warning && chip(low).symbol == "exclamationmark.circle", "low balance chip warns")
var hidden = low; hidden.hidden = true
check(chip(hidden).text == "••••" && !chip(hidden).warning, "masked chip hides amount and warning")
var disabled = base; disabled.enabled = false
check(chip(disabled).text == "余额" && chip(disabled, zh: false).text == "Balance", "disabled query chip shows Balance")
var busy = base; busy.busy = true; busy.remaining = nil
check(chip(busy).text == "查询中" && chip(busy).symbol == "arrow.triangle.2.circlepath", "busy chip shows spinner symbol")
var failed = base; failed.hasIssue = true; failed.remaining = nil
check(chip(failed).text == "查询失败" && chip(failed).warning, "failed query chip warns")
var stale = low; stale.stale = true
check(chip(stale).text.hasPrefix("上次 ") && !chip(stale).warning && chip(stale).symbol == "clock", "stale chip prefixes Last and suppresses low warning")
var expired = base; expired.resetAt = Date(timeIntervalSince1970: 100)
check(chip(expired, now: Date(timeIntervalSince1970: 200)).text == "余额", "expired rate window is not shown as remaining balance")

// 4. Detail amount formatting
check(Policy.formatBalanceAmount(Decimal(120), unit: "points", isChinese: true) == "120 点", "points zh")
check(Policy.formatBalanceAmount(Decimal(120), unit: "points", isChinese: false) == "120 points", "points en")
check(Policy.formatBalanceAmount(Decimal(3), unit: "count", isChinese: true) == "3 次", "count zh")
check(Policy.formatBalanceAmount(Decimal(3), unit: "count", isChinese: false) == "3 uses", "count en")
check(Policy.balanceItemHeadline(remaining: nil, total: Decimal(100), unit: "CNY", unlimited: false, isChinese: true) == "上限 CNY 100", "limit-only headline")
check(Policy.balanceItemHeadline(remaining: nil, total: nil, unit: "CNY", unlimited: false, isChinese: false) == "Unavailable", "unavailable headline")

// 5. Manual refresh cooldown
let now = Date(timeIntervalSince1970: 1_000)
check(Policy.manualRefreshCooldownSeconds(next: .distantPast, last: now.addingTimeInterval(-10), now: now) == 20, "30s cooldown remaining")
check(Policy.manualRefreshCooldownSeconds(next: .distantPast, last: now.addingTimeInterval(-45), now: now) == 0, "cooldown elapsed")
check(Policy.manualRefreshCooldownSeconds(next: now.addingTimeInterval(120), last: now.addingTimeInterval(-40), now: now) == 120, "Retry-After backoff wins over 30s cooldown")

// 6. Continuation latch and cross-task isolation
check(Policy.beginContinuation(runID: runA, latestRunID: runA, owner: ownerA, inFlight: nil,
                               isSending: false, isLoadingHistory: false, isTerminating: false,
                               provenTruncated: true) == .started(.init(runID: runA, owner: ownerA)), "proven latest truncated run starts")
let requestA = Policy.ContinuationRequest(runID: runA, owner: ownerA)
check(Policy.beginContinuation(runID: runA, latestRunID: runA, owner: ownerA, inFlight: requestA,
                               isSending: false, isLoadingHistory: false, isTerminating: false,
                               provenTruncated: true) == .rejected, "double-tap while in flight is rejected")
check(Policy.beginContinuation(runID: runA, latestRunID: runB, owner: ownerA, inFlight: nil,
                               isSending: false, isLoadingHistory: false, isTerminating: false,
                               provenTruncated: true) == .rejected, "superseded run is rejected")
check(Policy.beginContinuation(runID: runA, latestRunID: runA, owner: ownerA, inFlight: nil,
                               isSending: true, isLoadingHistory: false, isTerminating: false,
                               provenTruncated: true) == .rejected, "running task is rejected")
check(Policy.beginContinuation(runID: runA, latestRunID: runA, owner: ownerA, inFlight: nil,
                               isSending: false, isLoadingHistory: false, isTerminating: false,
                               provenTruncated: false) == .rejected, "unproven run is rejected")
check(Policy.beginContinuation(runID: runA, latestRunID: runA,
                               owner: .init(conversationID: conversationA, draftSelectionID: draftA, modelID: nil),
                               inFlight: nil, isSending: false, isLoadingHistory: false, isTerminating: false,
                               provenTruncated: true) == .rejected, "missing model is rejected")

let sameOwnerFinish = Policy.finishContinuation(requestA, inFlight: requestA,
                                                currentConversation: conversationA, currentDraft: draftA)
check(sameOwnerFinish.clearLatch && sameOwnerFinish.publishToVisibleOwner, "same-owner completion clears latch and publishes")
let switchedFinish = Policy.finishContinuation(requestA, inFlight: requestA,
                                               currentConversation: conversationB, currentDraft: draftB)
check(switchedFinish.clearLatch && !switchedFinish.publishToVisibleOwner, "late completion after task switch never writes into new task")
let newerRequest = Policy.ContinuationRequest(runID: runB, owner: ownerA)
let staleFinish = Policy.finishContinuation(requestA, inFlight: newerRequest,
                                            currentConversation: conversationA, currentDraft: draftA)
check(!staleFinish.clearLatch && !staleFinish.publishToVisibleOwner, "stale completion never clears a newer in-flight continuation")

print("CHECKS: \(checks), FAILURES: \(failures.count)")
if !failures.isEmpty { exit(1) }
