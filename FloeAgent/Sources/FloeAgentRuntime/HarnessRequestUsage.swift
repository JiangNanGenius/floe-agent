// FloeAgentRuntime — unique-request usage accounting for parent and child runs.
//
// Provider usage frames are cumulative snapshots of ONE logical request (or a
// split input/output pair such as Anthropic's message_start/message_delta),
// never per-frame deltas. Keying every frame by its logical request identity
// makes parent turns, delegated child turns and the child's reserved wrap-up
// pass additive across requests while idempotent within one request.

import Foundation
import Crypto
import FloeModels

/// Real provider-reported usage for ONE logical model request.
public struct HarnessRequestUsage: Sendable, Codable, Hashable, Identifiable {
    /// Unique logical request identity. Parent requests use
    /// `parent:<runID>:<requestUUID>`; child turns use
    /// `child:<childID>:turn:<n>` and the wrap-up pass uses
    /// `child:<childID>:wrapup`. A resumed child continues numbering after
    /// its persisted `iterationsUsed`, so a resumed turn never collides with
    /// a pre-interruption turn.
    public var requestID: String
    /// Root/parent run that owns this consumption.
    public var runID: UUID
    /// Delegated child that issued the request; nil for the parent run.
    public var childRunID: UUID?
    /// True for the child's reserved tool-free wrap-up request.
    public var isWrapUp: Bool
    /// Exact user-selected model binding that served this request.
    public var providerID: UUID
    public var modelID: UUID
    public var remoteModelID: String
    public var report: AgentEvent.UsageReport
    public var recordedAt: Date

    public var id: String { requestID }

    public init(
        requestID: String,
        runID: UUID,
        childRunID: UUID? = nil,
        isWrapUp: Bool = false,
        providerID: UUID,
        modelID: UUID,
        remoteModelID: String,
        report: AgentEvent.UsageReport,
        recordedAt: Date = Date()
    ) {
        self.requestID = requestID
        self.runID = runID
        self.childRunID = childRunID
        self.isWrapUp = isWrapUp
        self.providerID = providerID
        self.modelID = modelID
        self.remoteModelID = remoteModelID
        self.report = report
        self.recordedAt = recordedAt
    }

    /// Deterministic durable row identity derived from `requestID`. A replayed
    /// or re-delivered frame for the same request carries the same UUID, so
    /// both the SQLite primary key and the service dedup set reject a second
    /// billing row even across process death and resume.
    public var persistenceID: UUID {
        Self.persistenceID(for: requestID)
    }

    public static func persistenceID(for requestID: String) -> UUID {
        let digest = SHA256.hash(data: Data(requestID.utf8))
        var bytes = Array(digest.prefix(16))
        // RFC 4122 version 8 (deterministic custom) + variant bits.
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    public static func parentRequestID(runID: UUID, requestUUID: UUID) -> String {
        "parent:\(runID.uuidString.lowercased()):\(requestUUID.uuidString.lowercased())"
    }

    public static func childTurnRequestID(childID: UUID, turn: Int) -> String {
        "child:\(childID.uuidString.lowercased()):turn:\(max(1, turn))"
    }

    public static func childWrapUpRequestID(childID: UUID) -> String {
        "child:\(childID.uuidString.lowercased()):wrapup"
    }

    /// Merges another usage frame for the SAME logical request. Idempotent:
    /// replaying an identical frame leaves every dimension unchanged, while a
    /// later frame that adds output/reasoning/cache detail raises only the
    /// dimensions it actually reports.
    public func merged(with newer: AgentEvent.UsageReport) -> HarnessRequestUsage {
        var copy = self
        copy.report = Self.merge(report, newer)
        return copy
    }

    public static func merge(
        _ first: AgentEvent.UsageReport,
        _ second: AgentEvent.UsageReport
    ) -> AgentEvent.UsageReport {
        func maxOptional(_ lhs: Int?, _ rhs: Int?) -> Int? {
            switch (lhs, rhs) {
            case let (l?, r?): max(l, r)
            case let (l?, nil): l
            case let (nil, r?): r
            case (nil, nil): nil
            }
        }
        let mergedCost: Decimal?
        switch (first.costEstimate, second.costEstimate) {
        case let (l?, r?): mergedCost = max(l, r)
        case let (l?, nil): mergedCost = l
        case let (nil, r?): mergedCost = r
        case (nil, nil): mergedCost = nil
        }
        return AgentEvent.UsageReport(
            inputTokens: max(first.inputTokens, second.inputTokens),
            outputTokens: max(first.outputTokens, second.outputTokens),
            cacheReadTokens: maxOptional(first.cacheReadTokens, second.cacheReadTokens),
            cacheMissTokens: maxOptional(first.cacheMissTokens, second.cacheMissTokens),
            cacheWriteTokens: maxOptional(first.cacheWriteTokens, second.cacheWriteTokens),
            reasoningTokens: maxOptional(first.reasoningTokens, second.reasoningTokens),
            totalDurationMs: maxOptional(first.totalDurationMs, second.totalDurationMs),
            timeToFirstTokenMs: maxOptional(first.timeToFirstTokenMs, second.timeToFirstTokenMs),
            tokensPerSecond: second.tokensPerSecond ?? first.tokensPerSecond,
            costEstimate: mergedCost
        )
    }

    public func usageSnapshot(modelCalls: Int = 1) -> UsageSnapshot {
        UsageSnapshot(
            inputTokens: report.inputTokens,
            outputTokens: report.outputTokens,
            modelCalls: modelCalls,
            cacheReadTokens: report.cacheReadTokens,
            cacheWriteTokens: report.cacheWriteTokens,
            reasoningTokens: report.reasoningTokens,
            totalDurationMs: report.totalDurationMs,
            timeToFirstTokenMs: report.timeToFirstTokenMs,
            tokensPerSecond: report.tokensPerSecond,
            costEstimate: report.costEstimate
        )
    }

    public func runUsageRecord() -> RunUsageRecord {
        RunUsageRecord(
            id: persistenceID,
            runID: runID,
            inputTokens: report.inputTokens,
            outputTokens: report.outputTokens,
            cacheReadTokens: report.cacheReadTokens,
            cacheMissTokens: report.cacheMissTokens,
            cacheWriteTokens: report.cacheWriteTokens,
            reasoningTokens: report.reasoningTokens,
            totalDurationMs: report.totalDurationMs,
            timeToFirstTokenMs: report.timeToFirstTokenMs,
            tokensPerSecond: report.tokensPerSecond,
            isEstimated: false,
            costEstimate: report.costEstimate.map { "\($0)" },
            recordedAt: recordedAt
        )
    }

    /// Compact durable projection for the bounded 8 KiB child `.result` row.
    /// Keys stay short so 21 child turns (20 tool turns + 1 wrap-up) occupy
    /// roughly 2 KiB and never crowd out the required `status` field.
    public func compactPayload() -> [String: Any] {
        var object: [String: Any] = [
            "id": requestID,
            "in": report.inputTokens,
            "out": report.outputTokens,
        ]
        if let childRunID { object["child"] = childRunID.uuidString }
        if isWrapUp { object["wrap"] = true }
        if let value = report.cacheReadTokens { object["cr"] = value }
        if let value = report.cacheMissTokens { object["cm"] = value }
        if let value = report.cacheWriteTokens { object["cw"] = value }
        if let value = report.reasoningTokens { object["rr"] = value }
        if let value = report.totalDurationMs { object["ms"] = value }
        if let value = report.timeToFirstTokenMs { object["ttft"] = value }
        if let value = report.tokensPerSecond { object["tps"] = value }
        if let value = report.costEstimate { object["cost"] = "\(value)" }
        return object
    }

    public static func fromCompactPayload(
        _ object: [String: Any],
        runID: UUID,
        providerID: UUID,
        modelID: UUID,
        remoteModelID: String,
        recordedAt: Date = Date()
    ) -> HarnessRequestUsage? {
        guard let requestID = object["id"] as? String, !requestID.isEmpty,
              let input = (object["in"] as? NSNumber)?.intValue,
              let output = (object["out"] as? NSNumber)?.intValue else { return nil }
        func optionalInt(_ key: String) -> Int? {
            (object[key] as? NSNumber)?.intValue
        }
        let cost = (object["cost"] as? String).flatMap { Decimal(string: $0) }
        return HarnessRequestUsage(
            requestID: requestID,
            runID: runID,
            childRunID: (object["child"] as? String).flatMap(UUID.init(uuidString:)),
            isWrapUp: object["wrap"] as? Bool ?? false,
            providerID: providerID,
            modelID: modelID,
            remoteModelID: remoteModelID,
            report: AgentEvent.UsageReport(
                inputTokens: input,
                outputTokens: output,
                cacheReadTokens: optionalInt("cr"),
                cacheMissTokens: optionalInt("cm"),
                cacheWriteTokens: optionalInt("cw"),
                reasoningTokens: optionalInt("rr"),
                totalDurationMs: optionalInt("ms"),
                timeToFirstTokenMs: optionalInt("ttft"),
                tokensPerSecond: (object["tps"] as? NSNumber)?.doubleValue,
                costEstimate: cost
            ),
            recordedAt: recordedAt
        )
    }
}

/// Run-scoped in-process usage fan-out. `ConversationRunService` attaches for
/// its exact `runID`; `SubagentRunnerRegistry` publishes child request usage
/// here so foreground, background and resumed children all reach the owning
/// run's service without a UI singleton or any model-visible state.
public actor HarnessUsageHub {
    public static let shared = HarnessUsageHub()

    private var observers: [UUID: [UUID: @Sendable (HarnessRequestUsage) async -> Void]] = [:]

    public init() {}

    @discardableResult
    public func attach(
        runID: UUID,
        _ observer: @escaping @Sendable (HarnessRequestUsage) async -> Void
    ) -> UUID {
        let token = UUID()
        observers[runID, default: [:]][token] = observer
        return token
    }

    public func detach(runID: UUID, token: UUID) {
        observers[runID]?[token] = nil
        if observers[runID]?.isEmpty == true {
            observers[runID] = nil
        }
    }

    public func publish(_ usage: HarnessRequestUsage) async {
        let active = Array(observers[usage.runID, default: [:]].values)
        for observer in active {
            await observer(usage)
        }
    }
}
