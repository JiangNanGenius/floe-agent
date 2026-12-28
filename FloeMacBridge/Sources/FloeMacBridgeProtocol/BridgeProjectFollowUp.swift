import Foundation
import CryptoKit

/// Project-scoped background continuation and proactive quote-draft follow-up
/// over the authenticated same-Mac Bridge pairing channel.
///
/// Security invariants:
/// - Only `quoteDraft` exists as an action. Notes, titles and rule labels are
///   untrusted data and can never grant shell, network, send or approval rights.
/// - Every task and rule is bound to the authenticated pairing `clientID`, one
///   `workspaceID` and one `projectID`.
/// - Paths are workspace-relative Markdown files/directories; traversal,
///   symlinks, internal bridge state, dependency folders and credential files
///   are rejected before any disk access.
public enum BridgeProjectFollowUp {
    public static let capability = "projectFollowUpV1"
    public static let protocolRevision = 1
    public static let maximumNotesBytes = 256 * 1_024
    public static let maximumDraftBytes = 512 * 1_024
    public static let maximumTitleBytes = 160
    public static let maximumOwnerLabelBytes = 80
    public static let maximumPathBytes = 1_024
    public static let maximumWatchFiles = 500
    public static let maximumScanDepth = 4
    public static let minimumIntervalSeconds: Int64 = 60
    public static let maximumIntervalSeconds: Int64 = 7 * 24 * 3_600
    public static let maximumExpiryHorizonSeconds: Int64 = 90 * 24 * 3_600
    public static let maximumRulesPerClient = 32
    public static let maximumTasksPerClient = 500
    public static let maximumSeenItemsPerRule = 2_000
    public static let maximumLineItems = 200
    public static let internalDirectory = ".floe/project-follow-up"

    /// Closed action set. Adding an action requires a new capability version.
    public enum Action: String, Codable, Sendable, Equatable, CaseIterable {
        case quoteDraft = "quoteDraft"
    }

    public enum TaskSource: Codable, Sendable, Equatable {
        case continuation
        case proactive(ruleID: String, ruleVersion: Int64)

        public var ruleID: String? {
            if case .proactive(let id, _) = self { return id }
            return nil
        }

        public var isProactive: Bool { ruleID != nil }

        private enum CodingKeys: String, CodingKey { case kind, ruleID, ruleVersion }
        private enum Kind: String, Codable { case continuation, proactive }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(Kind.self, forKey: .kind) {
            case .continuation:
                self = .continuation
            case .proactive:
                let id = try container.decode(String.self, forKey: .ruleID)
                let version = try container.decode(Int64.self, forKey: .ruleVersion)
                guard BridgeWire.validID(id), version >= 1 else {
                    throw DecodingError.dataCorruptedError(forKey: .ruleID, in: container, debugDescription: "Invalid proactive source.")
                }
                self = .proactive(ruleID: id, ruleVersion: version)
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .continuation:
                try container.encode(Kind.continuation, forKey: .kind)
            case .proactive(let id, let version):
                try container.encode(Kind.proactive, forKey: .kind)
                try container.encode(id, forKey: .ruleID)
                try container.encode(version, forKey: .ruleVersion)
            }
        }

        var wireValue: BridgeValue {
            switch self {
            case .continuation:
                return .object(["kind": .string("continuation")])
            case .proactive(let id, let version):
                return .object(["kind": .string("proactive"), "ruleID": .string(id), "ruleVersion": .integer(version)])
            }
        }

        static func fromWire(_ value: BridgeValue?) throws -> TaskSource {
            guard let object = value?.object, let kind = object["kind"]?.string else {
                throw BridgeFailure.invalidResponse
            }
            switch kind {
            case "continuation": return .continuation
            case "proactive":
                guard let id = object["ruleID"]?.string, BridgeWire.validID(id),
                      let version = object["ruleVersion"]?.integer, version >= 1 else { throw BridgeFailure.invalidResponse }
                return .proactive(ruleID: id, ruleVersion: version)
            default: throw BridgeFailure.invalidResponse
            }
        }
    }

    public enum TaskState: String, Codable, Sendable, Equatable, CaseIterable {
        /// Draft prepared locally; awaits explicit user confirmation.
        case pendingConfirmation = "pendingConfirmation"
        /// Draft confirmed by the user (or explicitly requested as a continuation).
        case completed = "completed"
        case cancelled = "cancelled"
        case failed = "failed"

        public var isTerminal: Bool { self != .pendingConfirmation }
    }

    public struct QuoteDraftLineItem: Codable, Sendable, Equatable {
        public var item: String
        public var quantity: Double?
        public var unit: String?
        public var unitPrice: Double?
        public var amount: Double?
        public var currency: String?

        public init(item: String, quantity: Double? = nil, unit: String? = nil,
                    unitPrice: Double? = nil, amount: Double? = nil, currency: String? = nil) {
            self.item = item; self.quantity = quantity; self.unit = unit
            self.unitPrice = unitPrice; self.amount = amount; self.currency = currency
        }

        var wireValue: BridgeValue {
            var result: [String: BridgeValue] = ["item": .string(item)]
            if let quantity { result["quantity"] = .string(BridgeProjectFollowUp.decimal(quantity)) }
            if let unit { result["unit"] = .string(unit) }
            if let unitPrice { result["unitPrice"] = .string(BridgeProjectFollowUp.decimal(unitPrice)) }
            if let amount { result["amount"] = .string(BridgeProjectFollowUp.decimal(amount)) }
            if let currency { result["currency"] = .string(currency) }
            return .object(result)
        }

        static func fromWire(_ value: BridgeValue) throws -> QuoteDraftLineItem {
            guard let object = value.object, let item = object["item"]?.string,
                  validShortText(item, maximumBytes: 300) else { throw BridgeFailure.invalidResponse }
            func number(_ key: String) throws -> Double? {
                switch object[key] {
                case nil, .null?: return nil
                case .string(let text)?:
                    guard let parsed = parseDecimal(text) else { throw BridgeFailure.invalidResponse }
                    return parsed
                case .integer(let integer)?:
                    let parsed = Double(integer)
                    guard parsed.isFinite else { throw BridgeFailure.invalidResponse }
                    return parsed
                default: throw BridgeFailure.invalidResponse
                }
            }
            let currency = object["currency"]?.string
            if let currency, !validCurrency(currency) { throw BridgeFailure.invalidResponse }
            return QuoteDraftLineItem(item: item, quantity: try number("quantity"),
                unit: object["unit"]?.string, unitPrice: try number("unitPrice"),
                amount: try number("amount"), currency: currency)
        }
    }

    public struct QuoteDraftTask: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var projectID: String
        public var workspaceID: String
        public var ownerClientID: String
        public var action: Action
        public var source: TaskSource
        public var sourcePath: String
        public var sourceSHA256: String
        public var title: String
        public var state: TaskState
        public var createdAt: Date
        public var updatedAt: Date
        public var confirmedAt: Date?
        public var cancelledAt: Date?
        public var failureReason: String?
        public var draftRelativePath: String?
        public var receiptRelativePath: String?
        public var draftSHA256: String?

        public init(id: String, projectID: String, workspaceID: String, ownerClientID: String,
                    action: Action = .quoteDraft, source: TaskSource, sourcePath: String,
                    sourceSHA256: String, title: String, state: TaskState,
                    createdAt: Date, updatedAt: Date, confirmedAt: Date? = nil,
                    cancelledAt: Date? = nil, failureReason: String? = nil,
                    draftRelativePath: String? = nil, receiptRelativePath: String? = nil,
                    draftSHA256: String? = nil) {
            self.id = id; self.projectID = projectID; self.workspaceID = workspaceID
            self.ownerClientID = ownerClientID; self.action = action; self.source = source
            self.sourcePath = sourcePath; self.sourceSHA256 = sourceSHA256; self.title = title
            self.state = state; self.createdAt = createdAt; self.updatedAt = updatedAt
            self.confirmedAt = confirmedAt; self.cancelledAt = cancelledAt
            self.failureReason = failureReason; self.draftRelativePath = draftRelativePath
            self.receiptRelativePath = receiptRelativePath; self.draftSHA256 = draftSHA256
        }

        public var requiresConfirmation: Bool { state == .pendingConfirmation }
    }

    public struct QuoteDraftReceipt: Codable, Sendable, Equatable {
        public var taskID: String
        public var projectID: String
        public var workspaceID: String
        public var ownerClientID: String
        public var action: Action
        public var source: TaskSource
        public var sourcePath: String
        public var sourceSHA256: String
        public var draftRelativePath: String
        public var draftSHA256: String
        public var title: String
        public var customer: String?
        public var currency: String?
        public var lineItems: [QuoteDraftLineItem]
        public var totalAmount: Double?
        public var notes: [String]
        public var requiresConfirmation: Bool
        public var confirmedAt: Date?
        public var createdAt: Date
        /// Receipt attestation: a quote draft never sends anything externally.
        public var sentExternally: Bool
        /// Receipt attestation: preparing a quote draft never runs a command.
        public var executedCommand: Bool

        public init(taskID: String, projectID: String, workspaceID: String, ownerClientID: String,
                    action: Action = .quoteDraft, source: TaskSource, sourcePath: String,
                    sourceSHA256: String, draftRelativePath: String, draftSHA256: String,
                    title: String, customer: String?, currency: String?,
                    lineItems: [QuoteDraftLineItem], totalAmount: Double?, notes: [String],
                    requiresConfirmation: Bool, confirmedAt: Date?, createdAt: Date,
                    sentExternally: Bool = false, executedCommand: Bool = false) {
            self.taskID = taskID; self.projectID = projectID; self.workspaceID = workspaceID
            self.ownerClientID = ownerClientID; self.action = action; self.source = source
            self.sourcePath = sourcePath; self.sourceSHA256 = sourceSHA256
            self.draftRelativePath = draftRelativePath; self.draftSHA256 = draftSHA256
            self.title = title; self.customer = customer; self.currency = currency
            self.lineItems = lineItems; self.totalAmount = totalAmount; self.notes = notes
            self.requiresConfirmation = requiresConfirmation; self.confirmedAt = confirmedAt
            self.createdAt = createdAt; self.sentExternally = sentExternally
            self.executedCommand = executedCommand
        }
    }

    public struct FollowUpRule: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var version: Int64
        public var projectID: String
        public var workspaceID: String
        public var ownerClientID: String
        public var ownerLabel: String
        public var action: Action
        public var watchPath: String
        public var intervalSeconds: Int64
        public var expiresAt: Date
        public var isPaused: Bool
        public var isRevoked: Bool
        public var createdAt: Date
        public var updatedAt: Date
        public var lastScanAt: Date?
        public var nextScanAt: Date?
        public var seenItemDigests: [String]

        public init(id: String, version: Int64, projectID: String, workspaceID: String,
                    ownerClientID: String, ownerLabel: String, action: Action = .quoteDraft,
                    watchPath: String, intervalSeconds: Int64, expiresAt: Date,
                    isPaused: Bool = false, isRevoked: Bool = false,
                    createdAt: Date, updatedAt: Date, lastScanAt: Date? = nil,
                    nextScanAt: Date? = nil, seenItemDigests: [String] = []) {
            self.id = id; self.version = version; self.projectID = projectID
            self.workspaceID = workspaceID; self.ownerClientID = ownerClientID
            self.ownerLabel = ownerLabel; self.action = action; self.watchPath = watchPath
            self.intervalSeconds = intervalSeconds; self.expiresAt = expiresAt
            self.isPaused = isPaused; self.isRevoked = isRevoked
            self.createdAt = createdAt; self.updatedAt = updatedAt
            self.lastScanAt = lastScanAt; self.nextScanAt = nextScanAt
            self.seenItemDigests = seenItemDigests
        }

        public func isActive(at date: Date) -> Bool {
            !isPaused && !isRevoked && expiresAt > date && action == .quoteDraft
        }
    }

    public struct ValidatedSubmission: Sendable, Equatable {
        public let taskID: String
        public let projectID: String
        public let workspaceID: String
        public let action: Action
        public let sourcePath: String
        public let notes: Data
        public let sourceSHA256: String
        public let title: String
        public let requireConfirmation: Bool
        public let submissionDigest: String
    }

    public struct RuleSaveInput: Sendable, Equatable {
        public let ruleID: String
        public let version: Int64
        public let projectID: String
        public let workspaceID: String
        public let ownerLabel: String
        public let watchPath: String
        public let intervalSeconds: Int64
        public let expiresAt: Date
        public let isPaused: Bool
    }

    // MARK: - Validation

    public static func validProjectID(_ value: String) -> Bool {
        validShortText(value, maximumBytes: 128) && !value.contains("/") && !value.contains("\\")
    }

    public static func validWorkspaceID(_ value: String) -> Bool {
        BridgeWire.validID(value)
    }

    public static func validShortText(_ value: String, maximumBytes: Int) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf8.count <= maximumBytes
            && !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    public static func sanitizedTitle(_ value: String, fallback: String) -> String? {
        let cleaned = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return validShortText(fallback, maximumBytes: maximumTitleBytes) ? fallback : nil }
        guard cleaned.utf8.count <= maximumTitleBytes else {
            let prefix = String(cleaned.prefix(maximumTitleBytes))
            return prefix.utf8.count <= maximumTitleBytes ? prefix : String(cleaned.prefix(80))
        }
        return cleaned
    }

    /// Lexical workspace-relative check shared by source files and watch folders.
    public static func validRelativePath(_ path: String, allowRoot: Bool = false) -> Bool {
        if allowRoot && path == "." { return true }
        guard !path.isEmpty, path.utf8.count <= maximumPathBytes,
              !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\\"), !path.contains("\0"),
              !path.hasSuffix("/") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && !part.hasPrefix(".")
                && !part.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        }
    }

    /// Rejects bridge-internal state, host dependency folders and credential paths.
    public static func isSafeWorkspacePath(_ path: String, allowRoot: Bool = false) -> Bool {
        guard validRelativePath(path, allowRoot: allowRoot) else { return false }
        if allowRoot && path == "." { return true }
        guard path != ".floe", !path.hasPrefix(".floe/"),
              !BridgeWorkspaceTransferPolicy.excludes(path),
              !BridgeAbsoluteFileRead.isSecretPath("/" + path) else { return false }
        return true
    }

    public static func isMarkdownPath(_ path: String) -> Bool {
        guard isSafeWorkspacePath(path) else { return false }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return ext == "md" || ext == "markdown"
    }

    public static func isSafeWatchPath(_ path: String) -> Bool {
        isSafeWorkspacePath(path, allowRoot: true)
    }

    public static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func validInterval(_ seconds: Int64) -> Bool {
        (minimumIntervalSeconds...maximumIntervalSeconds).contains(seconds)
    }

    public static func validExpiry(_ date: Date, now: Date) -> Bool {
        date > now && date.timeIntervalSince(now) <= TimeInterval(maximumExpiryHorizonSeconds)
    }

    public static func validCurrency(_ value: String) -> Bool {
        value.utf8.count == 3 && value.utf8.allSatisfy { (65...90).contains($0) }
    }

    public static func parseDecimal(_ text: String) -> Double? {
        let cleaned = text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 32, let value = Double(cleaned),
              value.isFinite, abs(value) <= 1_000_000_000_000 else { return nil }
        return value
    }

    static func decimal(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value.rounded() == value, abs(value) < 9_007_199_254_740_992 {
            return String(Int64(value))
        }
        var text = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    public static func draftPath(taskID: String) -> String {
        "\(internalDirectory)/drafts/\(taskID).md"
    }

    public static func receiptPath(taskID: String) -> String {
        "\(internalDirectory)/receipts/\(taskID).json"
    }

    public static func submissionDigest(_ submission: ValidatedSubmission) throws -> String {
        try submissionDigest(
            taskID: submission.taskID, projectID: submission.projectID,
            workspaceID: submission.workspaceID, action: submission.action,
            sourcePath: submission.sourcePath, sourceSHA256: submission.sourceSHA256,
            title: submission.title, requireConfirmation: submission.requireConfirmation)
    }

    public static func submissionDigest(taskID: String, projectID: String, workspaceID: String,
                                        action: Action, sourcePath: String, sourceSHA256: String,
                                        title: String, requireConfirmation: Bool) throws -> String {
        let canonical: [String: BridgeValue] = [
            "version": .integer(Int64(protocolRevision)),
            "taskID": .string(taskID), "projectID": .string(projectID),
            "workspaceID": .string(workspaceID), "action": .string(action.rawValue),
            "sourcePath": .string(sourcePath), "sourceSHA256": .string(sourceSHA256),
            "title": .string(title), "requireConfirmation": .bool(requireConfirmation),
        ]
        return BridgeWire.digest(try BridgeWire.encode(canonical))
    }

    public static func itemDigest(ruleID: String, sourcePath: String, sourceSHA256: String) -> String {
        BridgeWire.digest(Data("floe-followup-item-v1\0\(ruleID)\0\(sourcePath)\0\(sourceSHA256)".utf8))
    }

    /// Stable RFC-4122-shaped task ID derived from `(ruleID, sourcePath,
    /// sourceSHA256)`. Re-discovering the same note version after a crash or
    /// restart always addresses the exact same task, draft and receipt.
    public static func deterministicTaskID(for itemDigest: String) -> String {
        var hex = Array(itemDigest.lowercased().prefix(32))
        guard hex.count == 32 else { return UUID().uuidString }
        hex[12] = "5"
        let nibble = Int(String(hex[16]), radix: 16) ?? 0
        hex[16] = Character(String((nibble & 0x3) | 0x8, radix: 16))
        let raw = String(hex)
        return "\(raw.prefix(8))-\(raw.dropFirst(8).prefix(4))-\(raw.dropFirst(12).prefix(4))-\(raw.dropFirst(16).prefix(4))-\(raw.dropFirst(20).prefix(12))".uppercased()
    }

    // MARK: - Request builders and strict parsers

    public static func submitRequest(taskID: String, projectID: String, workspaceID: String,
                                     sourcePath: String, notes: Data, title: String,
                                     requireConfirmation: Bool = false) throws -> [String: BridgeValue] {
        guard let text = String(data: notes, encoding: .utf8) else { throw BridgeFailure.unsafePath }
        return [
            "version": .integer(Int64(protocolRevision)),
            "taskID": .string(taskID), "projectID": .string(projectID),
            "workspaceID": .string(workspaceID), "action": .string(Action.quoteDraft.rawValue),
            "sourcePath": .string(sourcePath), "sourceSHA256": .string(BridgeWire.digest(notes)),
            "title": .string(title), "requireConfirmation": .bool(requireConfirmation),
            "markdown": .string(text),
        ]
    }

    public static func parseSubmitRequest(_ payload: [String: BridgeValue]) throws -> ValidatedSubmission {
        guard payload["version"]?.integer == Int64(protocolRevision),
              let taskID = payload["taskID"]?.string, UUID(uuidString: taskID) != nil,
              let projectID = payload["projectID"]?.string, validProjectID(projectID),
              let workspaceID = payload["workspaceID"]?.string, validWorkspaceID(workspaceID),
              let actionRaw = payload["action"]?.string, let action = Action(rawValue: actionRaw),
              let sourcePath = payload["sourcePath"]?.string, isMarkdownPath(sourcePath),
              let expectedHash = payload["sourceSHA256"]?.string, validDigest(expectedHash),
              let markdown = payload["markdown"]?.string else { throw BridgeFailure.unsafePath }
        let notes = Data(markdown.utf8)
        guard !notes.isEmpty, notes.count <= maximumNotesBytes,
              BridgeWire.digest(notes) == expectedHash else { throw BridgeFailure.unsafePath }
        let fallback = URL(fileURLWithPath: sourcePath).deletingPathExtension().lastPathComponent
        guard let title = sanitizedTitle(payload["title"]?.string ?? "", fallback: fallback) else {
            throw BridgeFailure.unsafePath
        }
        let requireConfirmation = payload["requireConfirmation"]?.bool ?? false
        let submission = ValidatedSubmission(
            taskID: taskID, projectID: projectID, workspaceID: workspaceID, action: action,
            sourcePath: sourcePath, notes: notes, sourceSHA256: expectedHash,
            title: title, requireConfirmation: requireConfirmation, submissionDigest: "")
        return ValidatedSubmission(
            taskID: taskID, projectID: projectID, workspaceID: workspaceID, action: action,
            sourcePath: sourcePath, notes: notes, sourceSHA256: expectedHash,
            title: title, requireConfirmation: requireConfirmation,
            submissionDigest: try submissionDigest(submission))
    }

    public static func ruleSaveRequest(ruleID: String, version: Int64, projectID: String,
                                       workspaceID: String, ownerLabel: String, watchPath: String,
                                       intervalSeconds: Int64, expiresAt: Date,
                                       isPaused: Bool = false) -> [String: BridgeValue] {
        [
            "version": .integer(Int64(protocolRevision)),
            "ruleID": .string(ruleID), "ruleVersion": .integer(version),
            "projectID": .string(projectID), "workspaceID": .string(workspaceID),
            "action": .string(Action.quoteDraft.rawValue), "ownerLabel": .string(ownerLabel),
            "watchPath": .string(watchPath), "intervalSeconds": .integer(intervalSeconds),
            "expiresAt": .integer(Int64((expiresAt.timeIntervalSince1970 * 1_000).rounded())),
            "isPaused": .bool(isPaused),
        ]
    }

    public static func parseRuleSaveRequest(_ payload: [String: BridgeValue], now: Date) throws -> RuleSaveInput {
        guard payload["version"]?.integer == Int64(protocolRevision),
              let ruleID = payload["ruleID"]?.string, UUID(uuidString: ruleID) != nil,
              let version = payload["ruleVersion"]?.integer, version >= 1, version <= 1_000_000,
              let projectID = payload["projectID"]?.string, validProjectID(projectID),
              let workspaceID = payload["workspaceID"]?.string, validWorkspaceID(workspaceID),
              payload["action"]?.string == Action.quoteDraft.rawValue,
              let watchPath = payload["watchPath"]?.string, isSafeWatchPath(watchPath),
              let interval = payload["intervalSeconds"]?.integer, validInterval(interval),
              let expiryMS = payload["expiresAt"]?.integer, expiryMS > 0 else {
            throw BridgeFailure.unsafePath
        }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(expiryMS) / 1_000)
        guard validExpiry(expiresAt, now: now) else { throw BridgeFailure.unsafePath }
        let fallback = "Mac"
        guard let ownerLabel = sanitizedTitle(payload["ownerLabel"]?.string ?? fallback, fallback: fallback),
              ownerLabel.utf8.count <= maximumOwnerLabelBytes else { throw BridgeFailure.unsafePath }
        return RuleSaveInput(
            ruleID: ruleID, version: version, projectID: projectID, workspaceID: workspaceID,
            ownerLabel: ownerLabel, watchPath: watchPath, intervalSeconds: interval,
            expiresAt: expiresAt, isPaused: payload["isPaused"]?.bool ?? false)
    }

    // MARK: - Wire responses

    public static func taskPayload(_ task: QuoteDraftTask, deduplicated: Bool = false) -> [String: BridgeValue] {
        var result: [String: BridgeValue] = [
            "taskID": .string(task.id), "projectID": .string(task.projectID),
            "workspaceID": .string(task.workspaceID), "ownerClientID": .string(task.ownerClientID),
            "action": .string(task.action.rawValue), "source": task.source.wireValue,
            "sourcePath": .string(task.sourcePath), "sourceSHA256": .string(task.sourceSHA256),
            "title": .string(task.title), "state": .string(task.state.rawValue),
            "createdAt": .integer(Int64((task.createdAt.timeIntervalSince1970 * 1_000).rounded())),
            "updatedAt": .integer(Int64((task.updatedAt.timeIntervalSince1970 * 1_000).rounded())),
            "requiresConfirmation": .bool(task.requiresConfirmation),
            "deduplicated": .bool(deduplicated),
        ]
        if let confirmedAt = task.confirmedAt { result["confirmedAt"] = .integer(Int64((confirmedAt.timeIntervalSince1970 * 1_000).rounded())) }
        if let cancelledAt = task.cancelledAt { result["cancelledAt"] = .integer(Int64((cancelledAt.timeIntervalSince1970 * 1_000).rounded())) }
        if let failureReason = task.failureReason { result["failureReason"] = .string(failureReason) }
        if let draftRelativePath = task.draftRelativePath { result["draftRelativePath"] = .string(draftRelativePath) }
        if let receiptRelativePath = task.receiptRelativePath { result["receiptRelativePath"] = .string(receiptRelativePath) }
        if let draftSHA256 = task.draftSHA256 { result["draftSHA256"] = .string(draftSHA256) }
        return result
    }

    public static func parseTask(_ payload: [String: BridgeValue]) throws -> QuoteDraftTask {
        guard let id = payload["taskID"]?.string, UUID(uuidString: id) != nil,
              let projectID = payload["projectID"]?.string, validProjectID(projectID),
              let workspaceID = payload["workspaceID"]?.string, validWorkspaceID(workspaceID),
              let ownerClientID = payload["ownerClientID"]?.string, validDigest(ownerClientID),
              let actionRaw = payload["action"]?.string, let action = Action(rawValue: actionRaw),
              let sourcePath = payload["sourcePath"]?.string, isMarkdownPath(sourcePath),
              let sourceSHA256 = payload["sourceSHA256"]?.string, validDigest(sourceSHA256),
              let title = payload["title"]?.string, validShortText(title, maximumBytes: maximumTitleBytes),
              let stateRaw = payload["state"]?.string, let state = TaskState(rawValue: stateRaw),
              let createdMS = payload["createdAt"]?.integer, createdMS > 0,
              let updatedMS = payload["updatedAt"]?.integer, updatedMS > 0 else {
            throw BridgeFailure.invalidResponse
        }
        func date(_ key: String) throws -> Date? {
            switch payload[key] {
            case nil, .null?: return nil
            case .integer(let ms)? where ms > 0: return Date(timeIntervalSince1970: TimeInterval(ms) / 1_000)
            default: throw BridgeFailure.invalidResponse
            }
        }
        let draftPath = payload["draftRelativePath"]?.string
        let receiptPath = payload["receiptRelativePath"]?.string
        if let draftPath, draftPath != Self.draftPath(taskID: id) { throw BridgeFailure.invalidResponse }
        if let receiptPath, receiptPath != Self.receiptPath(taskID: id) { throw BridgeFailure.invalidResponse }
        let draftSHA256 = payload["draftSHA256"]?.string
        if let draftSHA256, !validDigest(draftSHA256) { throw BridgeFailure.invalidResponse }
        if payload["requiresConfirmation"]?.bool != (state == .pendingConfirmation) { throw BridgeFailure.invalidResponse }
        return QuoteDraftTask(
            id: id, projectID: projectID, workspaceID: workspaceID, ownerClientID: ownerClientID,
            action: action, source: try TaskSource.fromWire(payload["source"]),
            sourcePath: sourcePath, sourceSHA256: sourceSHA256, title: title, state: state,
            createdAt: Date(timeIntervalSince1970: TimeInterval(createdMS) / 1_000),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(updatedMS) / 1_000),
            confirmedAt: try date("confirmedAt"), cancelledAt: try date("cancelledAt"),
            failureReason: payload["failureReason"]?.string,
            draftRelativePath: draftPath, receiptRelativePath: receiptPath, draftSHA256: draftSHA256)
    }

    public static func receiptPayload(_ receipt: QuoteDraftReceipt, markdown: String) -> [String: BridgeValue] {
        var result: [String: BridgeValue] = [
            "taskID": .string(receipt.taskID), "projectID": .string(receipt.projectID),
            "workspaceID": .string(receipt.workspaceID), "ownerClientID": .string(receipt.ownerClientID),
            "action": .string(receipt.action.rawValue), "source": receipt.source.wireValue,
            "sourcePath": .string(receipt.sourcePath), "sourceSHA256": .string(receipt.sourceSHA256),
            "draftRelativePath": .string(receipt.draftRelativePath), "draftSHA256": .string(receipt.draftSHA256),
            "title": .string(receipt.title),
            "lineItems": .array(receipt.lineItems.map(\.wireValue)),
            "notes": .array(receipt.notes.map(BridgeValue.string)),
            "requiresConfirmation": .bool(receipt.requiresConfirmation),
            "createdAt": .integer(Int64((receipt.createdAt.timeIntervalSince1970 * 1_000).rounded())),
            "sentExternally": .bool(receipt.sentExternally),
            "executedCommand": .bool(receipt.executedCommand),
            "markdown": .string(markdown),
        ]
        if let customer = receipt.customer { result["customer"] = .string(customer) }
        if let currency = receipt.currency { result["currency"] = .string(currency) }
        if let total = receipt.totalAmount { result["totalAmount"] = .string(decimal(total)) }
        if let confirmedAt = receipt.confirmedAt { result["confirmedAt"] = .integer(Int64((confirmedAt.timeIntervalSince1970 * 1_000).rounded())) }
        return result
    }

    /// Verifies that the returned Markdown is the exact bytes named by the
    /// signed receipt and that no send/command capability was asserted.
    public static func parseReceipt(_ payload: [String: BridgeValue]) throws -> (QuoteDraftReceipt, String) {
        guard let taskID = payload["taskID"]?.string, UUID(uuidString: taskID) != nil,
              let projectID = payload["projectID"]?.string, validProjectID(projectID),
              let workspaceID = payload["workspaceID"]?.string, validWorkspaceID(workspaceID),
              let ownerClientID = payload["ownerClientID"]?.string, validDigest(ownerClientID),
              let actionRaw = payload["action"]?.string, let action = Action(rawValue: actionRaw),
              let sourcePath = payload["sourcePath"]?.string, isMarkdownPath(sourcePath),
              let sourceSHA256 = payload["sourceSHA256"]?.string, validDigest(sourceSHA256),
              let draftRelativePath = payload["draftRelativePath"]?.string,
              draftRelativePath == Self.draftPath(taskID: taskID),
              let draftSHA256 = payload["draftSHA256"]?.string, validDigest(draftSHA256),
              let title = payload["title"]?.string, validShortText(title, maximumBytes: maximumTitleBytes),
              let itemValues = payload["lineItems"]?.array, itemValues.count <= maximumLineItems,
              let noteValues = payload["notes"]?.array, noteValues.count <= 40,
              let requiresConfirmation = payload["requiresConfirmation"]?.bool,
              requiresConfirmation == (payload["confirmedAt"] == nil),
              let createdMS = payload["createdAt"]?.integer, createdMS > 0,
              payload["sentExternally"]?.bool == false,
              payload["executedCommand"]?.bool == false,
              let markdown = payload["markdown"]?.string else { throw BridgeFailure.invalidResponse }
        let draftBytes = Data(markdown.utf8)
        guard !draftBytes.isEmpty, draftBytes.count <= maximumDraftBytes,
              BridgeWire.digest(draftBytes) == draftSHA256 else { throw BridgeFailure.invalidResponse }
        let notes = try noteValues.map { value -> String in
            guard let text = value.string, text.utf8.count <= 1_000 else { throw BridgeFailure.invalidResponse }
            return text
        }
        let total: Double?
        switch payload["totalAmount"] {
        case nil, .null?: total = nil
        case .string(let text)?: total = parseDecimal(text)
        default: throw BridgeFailure.invalidResponse
        }
        let currency = payload["currency"]?.string
        if let currency, !validCurrency(currency) { throw BridgeFailure.invalidResponse }
        let confirmedAt: Date?
        switch payload["confirmedAt"] {
        case nil, .null?: confirmedAt = nil
        case .integer(let ms)? where ms > 0: confirmedAt = Date(timeIntervalSince1970: TimeInterval(ms) / 1_000)
        default: throw BridgeFailure.invalidResponse
        }
        let receipt = QuoteDraftReceipt(
            taskID: taskID, projectID: projectID, workspaceID: workspaceID, ownerClientID: ownerClientID,
            action: action, source: try TaskSource.fromWire(payload["source"]),
            sourcePath: sourcePath, sourceSHA256: sourceSHA256,
            draftRelativePath: draftRelativePath, draftSHA256: draftSHA256,
            title: title, customer: payload["customer"]?.string, currency: currency,
            lineItems: try itemValues.map(QuoteDraftLineItem.fromWire),
            totalAmount: total, notes: notes, requiresConfirmation: requiresConfirmation,
            confirmedAt: confirmedAt, createdAt: Date(timeIntervalSince1970: TimeInterval(createdMS) / 1_000))
        return (receipt, markdown)
    }

    public static func rulePayload(_ rule: FollowUpRule) -> [String: BridgeValue] {
        var result: [String: BridgeValue] = [
            "ruleID": .string(rule.id), "ruleVersion": .integer(rule.version),
            "projectID": .string(rule.projectID), "workspaceID": .string(rule.workspaceID),
            "ownerClientID": .string(rule.ownerClientID), "ownerLabel": .string(rule.ownerLabel),
            "action": .string(rule.action.rawValue), "watchPath": .string(rule.watchPath),
            "intervalSeconds": .integer(rule.intervalSeconds),
            "expiresAt": .integer(Int64((rule.expiresAt.timeIntervalSince1970 * 1_000).rounded())),
            "isPaused": .bool(rule.isPaused), "isRevoked": .bool(rule.isRevoked),
            "createdAt": .integer(Int64((rule.createdAt.timeIntervalSince1970 * 1_000).rounded())),
            "updatedAt": .integer(Int64((rule.updatedAt.timeIntervalSince1970 * 1_000).rounded())),
            "seenCount": .integer(Int64(rule.seenItemDigests.count)),
        ]
        if let lastScanAt = rule.lastScanAt { result["lastScanAt"] = .integer(Int64((lastScanAt.timeIntervalSince1970 * 1_000).rounded())) }
        if let nextScanAt = rule.nextScanAt { result["nextScanAt"] = .integer(Int64((nextScanAt.timeIntervalSince1970 * 1_000).rounded())) }
        return result
    }

    public static func parseRule(_ payload: [String: BridgeValue]) throws -> FollowUpRule {
        guard let id = payload["ruleID"]?.string, UUID(uuidString: id) != nil,
              let version = payload["ruleVersion"]?.integer, version >= 1,
              let projectID = payload["projectID"]?.string, validProjectID(projectID),
              let workspaceID = payload["workspaceID"]?.string, validWorkspaceID(workspaceID),
              let ownerClientID = payload["ownerClientID"]?.string, validDigest(ownerClientID),
              let ownerLabel = payload["ownerLabel"]?.string, validShortText(ownerLabel, maximumBytes: maximumOwnerLabelBytes),
              let actionRaw = payload["action"]?.string, let action = Action(rawValue: actionRaw),
              let watchPath = payload["watchPath"]?.string, isSafeWatchPath(watchPath),
              let interval = payload["intervalSeconds"]?.integer, validInterval(interval),
              let expiryMS = payload["expiresAt"]?.integer, expiryMS > 0,
              let isPaused = payload["isPaused"]?.bool, let isRevoked = payload["isRevoked"]?.bool,
              let createdMS = payload["createdAt"]?.integer, createdMS > 0,
              let updatedMS = payload["updatedAt"]?.integer, updatedMS > 0 else {
            throw BridgeFailure.invalidResponse
        }
        func date(_ key: String) throws -> Date? {
            switch payload[key] {
            case nil, .null?: return nil
            case .integer(let ms)? where ms > 0: return Date(timeIntervalSince1970: TimeInterval(ms) / 1_000)
            default: throw BridgeFailure.invalidResponse
            }
        }
        return FollowUpRule(
            id: id, version: version, projectID: projectID, workspaceID: workspaceID,
            ownerClientID: ownerClientID, ownerLabel: ownerLabel, action: action,
            watchPath: watchPath, intervalSeconds: interval,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(expiryMS) / 1_000),
            isPaused: isPaused, isRevoked: isRevoked,
            createdAt: Date(timeIntervalSince1970: TimeInterval(createdMS) / 1_000),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(updatedMS) / 1_000),
            lastScanAt: try date("lastScanAt"), nextScanAt: try date("nextScanAt"))
    }
}

// MARK: - Deterministic local quote-draft extraction

/// Extracts structured quote lines from authorized meeting-notes Markdown and
/// renders a stable bilingual Markdown draft. Pure text processing: no shell,
/// no network, no external send, and no instruction in the notes is executed.
public enum BridgeQuoteDraftExtractor {
    public struct Extraction: Sendable, Equatable {
        public let customer: String?
        public let currency: String?
        public let lineItems: [BridgeProjectFollowUp.QuoteDraftLineItem]
        public let totalAmount: Double?
        public let notes: [String]
    }

    // Markdown has no multiline table-cell syntax. Keep quoted continuations
    // out of every recognizer, including list prices and explicit totals.
    private static func quoteLines(_ markdown: String) -> (lines: [String], needsReview: Bool) {
        var lines: [String] = []
        var quoted = false
        var needsReview = false
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, quoted || !line.hasPrefix("<!--") else { continue }
            let continuation = quoted
            if line.utf8.contains(0x22) {
                // Accept opening quotes at field boundaries, not inch marks.
                // Adjacent quotes inside a field close and reopen it together.
                var fieldStart = true
                for scalar in stripMarkdown(line).unicodeScalars {
                    if scalar == "\"" {
                        if quoted || fieldStart {
                            quoted.toggle()
                            fieldStart = !quoted
                        }
                    } else if !quoted && !scalar.properties.isWhitespace {
                        fieldStart = scalar == "," || scalar == "|"
                    }
                }
            }
            if continuation || quoted {
                needsReview = true
                // Do not join independent tables across a quoted paragraph.
                if !continuation && !line.hasPrefix("|") { lines.append("") }
                continue
            }
            lines.append(line)
        }
        return (lines, needsReview)
    }

    public static func extract(from markdown: String) -> Extraction {
        let (lines, needsReview) = quoteLines(markdown)
        var customer: String?
        var currency: String?
        var notes: [String] = []
        var items: [BridgeProjectFollowUp.QuoteDraftLineItem] = []
        var explicitTotal: Double?
        var index = 0

        func detectCurrency(_ text: String) -> String? {
            let upper = text.uppercased()
            if upper.contains("CNY") || upper.contains("RMB") || text.contains("¥") || text.contains("￥")
                || text.contains("人民币") || text.contains("元") { return "CNY" }
            if upper.contains("USD") || text.contains("$") || text.contains("美元") { return "USD" }
            if upper.contains("EUR") || text.contains("€") { return "EUR" }
            if upper.contains("GBP") || text.contains("£") { return "GBP" }
            if upper.contains("HKD") || text.contains("港币") { return "HKD" }
            if upper.contains("JPY") || text.contains("日元") { return "JPY" }
            if upper.contains("AUD") || text.contains("澳元") { return "AUD" }
            return nil
        }

        while index < lines.count {
            let line = lines[index]
            if currency == nil { currency = detectCurrency(line) }
            let plain = stripMarkdown(line)
            let lowered = plain.lowercased()
            if customer == nil, let value = labeledValue(plain, labels: ["客户", "客户名称", "甲方", "customer", "client", "bill to"]) {
                customer = String(value.prefix(120))
                index += 1
                continue
            }
            if isTableLine(line) {
                var tableLines: [String] = []
                while index < lines.count, isTableLine(lines[index]) {
                    if currency == nil { currency = detectCurrency(lines[index]) }
                    tableLines.append(lines[index])
                    index += 1
                }
                let parsed = parseTable(tableLines, fallbackCurrency: currency)
                if currency == nil { currency = parsed.currency }
                for item in parsed.items where items.count < BridgeProjectFollowUp.maximumLineItems {
                    items.append(item)
                }
                if let total = parsed.total { explicitTotal = total }
                continue
            }
            if isTotalLine(lowered) {
                if let number = lastNumber(in: plain), let detected = detectCurrency(plain) ?? currency {
                    explicitTotal = number
                    currency = detected
                } else if let number = lastNumber(in: plain) {
                    explicitTotal = number
                }
                index += 1
                continue
            }
            if let listItem = parseListItem(plain, currency: currency) {
                if items.count < BridgeProjectFollowUp.maximumLineItems { items.append(listItem) }
                index += 1
                continue
            }
            if !line.hasPrefix("#"), notes.count < 20, plain.count >= 2 {
                notes.append(String(plain.prefix(240)))
            }
            index += 1
        }
        if explicitTotal == nil && !needsReview {
            let sum = items.compactMap(\.amount).reduce(0, +)
            if !items.isEmpty, sum > 0 { explicitTotal = sum }
        }
        if currency == nil, explicitTotal != nil || !items.isEmpty {
            let visible = needsReview ? lines.joined(separator: "\n") : markdown
            currency = visible.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) != nil ? "CNY" : "USD"
        }
        if customer == nil {
            customer = notes.first.flatMap { note in
                note.split(separator: " ").first.map(String.init)
            }.flatMap { $0.count >= 2 && $0.count <= 40 ? $0 : nil }
        }
        if needsReview {
            if notes.count == 20 { notes.removeLast() }
            notes.insert("跨行或未闭合的引号内容未计价，请核对原件。 / Multiline or unclosed quoted text was excluded from pricing. Check the source.", at: 0)
        }
        return Extraction(customer: customer, currency: currency, lineItems: items,
                          totalAmount: explicitTotal, notes: notes)
    }

    public static func render(
        taskID: String,
        title: String,
        sourcePath: String,
        sourceSHA256: String,
        extraction: Extraction,
        requiresConfirmation: Bool
    ) -> String {
        let status = requiresConfirmation
            ? "待确认草稿（未发送，未执行命令） / Draft pending confirmation (not sent, no commands run)"
            : "已确认草稿（未发送，未执行命令） / Confirmed draft (not sent, no commands run)"
        var lines = [
            "# 报价草稿 / Quote Draft · \(title)",
            "",
            "<!-- Floe Project Follow-up v1 | action=quoteDraft | task=\(taskID) -->",
            "",
            "- 来源文件 / Source: `\(sourcePath)`",
            "- 来源摘要 / Source SHA-256: `\(sourceSHA256)`",
            "- 客户 / Customer: \(extraction.customer ?? "待补充 / TBD")",
            "- 状态 / Status: \(status)",
            "",
        ]
        if !extraction.lineItems.isEmpty {
            lines += [
                "| 项目 / Item | 数量 / Qty | 单位 / Unit | 单价 / Unit Price | 金额 / Amount |",
                "| --- | ---: | --- | ---: | ---: |",
            ]
            for item in extraction.lineItems {
                let name = item.item.replacingOccurrences(of: "|", with: "\\|")
                let qty = item.quantity.map(BridgeProjectFollowUp.decimal) ?? "—"
                let unit = item.unit ?? "—"
                let price = item.unitPrice.map(BridgeProjectFollowUp.decimal) ?? "—"
                let amount = item.amount.map(BridgeProjectFollowUp.decimal) ?? "—"
                lines.append("| \(name) | \(qty) | \(unit) | \(price) | \(amount) |")
            }
            lines.append("")
            if let total = extraction.totalAmount {
                let currency = extraction.currency.map { $0 + " " } ?? ""
                lines += ["**合计 / Total: \(currency)\(BridgeProjectFollowUp.decimal(total))**", ""]
            }
        } else {
            lines += ["_未从纪要中识别到明确报价条目，请人工补充。 / No priced line items found; complete manually._", ""]
        }
        if !extraction.notes.isEmpty {
            lines += ["## 纪要要点 / Meeting Notes", ""]
            for note in extraction.notes {
                lines.append("- \(note.replacingOccurrences(of: "|", with: "\\|"))")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func isTableLine(_ line: String) -> Bool {
        line.contains("|") && line.split(separator: "|", omittingEmptySubsequences: false).count >= 3
    }

    private static func stripMarkdown(_ line: String) -> String {
        var text = line
        for prefix in ["- [ ] ", "- [x] ", "- ", "* ", "+ "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
            break
        }
        if let match = text.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
            text = String(text[match.upperBound...])
        }
        return text.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func labeledValue(_ text: String, labels: [String]) -> String? {
        let lowered = text.lowercased()
        for label in labels {
            for separator in ["：", ":"] {
                let needle = label + separator
                if lowered.hasPrefix(needle) {
                    let value = text.dropFirst(needle.count).trimmingCharacters(in: .whitespaces)
                    return value.isEmpty ? nil : value
                }
            }
        }
        return nil
    }

    private static func isTotalLine(_ lowered: String) -> Bool {
        ["合计", "总计", "总金额", "总价", "total", "grand total", "subtotal"].contains { lowered.hasPrefix($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false)
            .map { stripMarkdown(String($0)) }
    }

    private static func isSeparatorRow(_ row: [String]) -> Bool {
        !row.isEmpty && row.allSatisfy { cell in
            let trimmed = cell.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: " ", with: "")
            return !trimmed.isEmpty && trimmed.allSatisfy { $0 == "-" }
        }
    }

    private enum Column { case item, quantity, unit, unitPrice, amount, ignored }

    private static func column(for header: String) -> Column {
        let h = header.lowercased()
        if ["金额", "小计", "总价", "amount", "subtotal", "line total", "total"].contains(where: { h.contains($0) }) { return .amount }
        if ["单价", "unit price", "price", "rate"].contains(where: { h.contains($0) }) { return .unitPrice }
        if ["数量", "qty", "quantity", "hours", "工时"].contains(where: { h.contains($0) }) { return .quantity }
        if ["单位", "unit", "uom"].contains(where: { h == $0 || h.contains("单位") }) { return .unit }
        if ["项目", "名称", "描述", "内容", "item", "description", "product", "service", "name"].contains(where: { h.contains($0) }) { return .item }
        return .ignored
    }

    private static func parseTable(_ lines: [String], fallbackCurrency: String?) -> (items: [BridgeProjectFollowUp.QuoteDraftLineItem], total: Double?, currency: String?) {
        let rows = lines.map(cells)
        guard let headerIndex = rows.firstIndex(where: { row in !isSeparatorRow(row) && row.contains(where: { column(for: $0) == .item }) }) else {
            return ([], nil, fallbackCurrency)
        }
        let headers = rows[headerIndex].map(column(for:))
        guard headers.contains(.item) else { return ([], nil, fallbackCurrency) }
        var items: [BridgeProjectFollowUp.QuoteDraftLineItem] = []
        var total: Double?
        var currency = fallbackCurrency
        for row in rows.dropFirst(headerIndex + 1) where !isSeparatorRow(row) {
            var name = ""
            var qty: Double?, unit: String?, price: Double?, amount: Double?
            for (offset, kind) in headers.enumerated() where offset < row.count {
                let cell = row[offset]
                switch kind {
                case .item: name = cell
                case .quantity: qty = lastNumber(in: cell) ?? BridgeProjectFollowUp.parseDecimal(cell)
                case .unit: if !cell.isEmpty { unit = String(cell.prefix(24)) }
                case .unitPrice: price = lastNumber(in: cell) ?? BridgeProjectFollowUp.parseDecimal(cell)
                case .amount: amount = lastNumber(in: cell) ?? BridgeProjectFollowUp.parseDecimal(cell)
                case .ignored: break
                }
            }
            let joined = row.joined(separator: " ")
            if currency == nil {
                if joined.uppercased().contains("CNY") || joined.contains("¥") || joined.contains("￥") { currency = "CNY" }
                else if joined.uppercased().contains("USD") || joined.contains("$") { currency = "USD" }
            }
            let lowered = name.lowercased()
            if isTotalLine(lowered) || lowered.isEmpty && (amount != nil || price != nil) {
                if let value = amount ?? price { total = value }
                continue
            }
            guard !name.isEmpty, name != "—", name != "-" else { continue }
            if amount == nil, let qty, let price { amount = (qty * price * 10_000).rounded() / 10_000 }
            if qty == nil, price == nil, amount == nil { continue }
            items.append(BridgeProjectFollowUp.QuoteDraftLineItem(
                item: String(name.prefix(200)), quantity: qty, unit: unit,
                unitPrice: price, amount: amount, currency: currency))
            if items.count >= BridgeProjectFollowUp.maximumLineItems { break }
        }
        return (items, total, currency)
    }

    private static let listItemRegex = try? NSRegularExpression(
        pattern: #"^(.+?)\s+(\d+(?:\.\d+)?)\s*([^\d\sxX×@]{0,12})\s*(?:[xX×@*]\s*)(?:[¥￥$€£]\s*)?(\d[\d,]*(?:\.\d+)?)\s*(?:元|人民币|CNY|RMB|USD|EUR|GBP|HKD|JPY|AUD|美元|港币|日元|澳元)?\s*$"#)

    private static func parseListItem(_ text: String, currency: String?) -> BridgeProjectFollowUp.QuoteDraftLineItem? {
        // e.g. "设计服务 2 天 x 1500 元" or "Development 10h @ 80 USD"
        guard let regex = listItemRegex,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges == 5 else { return nil }
        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            return String(text[range])
        }
        guard let rawName = group(1), let rawQty = group(2), let rawPrice = group(4),
              let qty = BridgeProjectFollowUp.parseDecimal(rawQty),
              let price = BridgeProjectFollowUp.parseDecimal(rawPrice) else { return nil }
        let name = stripMarkdown(rawName)
        guard !name.isEmpty else { return nil }
        let unit = group(3).flatMap { $0.isEmpty ? nil : String($0.prefix(12)) }
        let amount = (qty * price * 10_000).rounded() / 10_000
        return BridgeProjectFollowUp.QuoteDraftLineItem(item: String(name.prefix(200)), quantity: qty,
            unit: unit, unitPrice: price, amount: amount, currency: currency)
    }

    private static func lastNumber(in text: String) -> Double? {
        let pattern = #"[-+]?\d[\d,]*(?:\.\d+)?"#
        guard let match = text.range(of: pattern, options: .regularExpression) else { return nil }
        return BridgeProjectFollowUp.parseDecimal(String(text[match]))
    }
}
