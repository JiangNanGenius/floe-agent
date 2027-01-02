// FloeWindowsCore — v1 UTF-8 newline-delimited JSON wire protocol.
//
// One object per line, both directions. Every envelope carries "v": 1.
// Inbound (stdin):  start | result | cancel | steer.
// Outbound (stdout): delta | tool | done | error | cancelled.
//
// This file is the single authority for the C# host contract; keep it in
// sync with floe-windows/C# integration and scripts/mock_endpoint_test.py.

import Foundation

public enum WireProtocol {
    public static let version = 1
}

// MARK: - Inbound

public enum WireProvider: String, Codable, Sendable {
    /// OpenAI Chat Completions (`/chat/completions`, SSE).
    case chat
    /// OpenAI Responses (`/responses`, SSE).
    case responses
    /// Anthropic Messages (`/v1/messages`, SSE).
    case anthropic
}

public enum WireMode: String, Codable, Sendable {
    case chat
    case plan
    case agent
}

public struct WireStartMessage: Codable, Sendable {
    public var role: String
    public var content: String
    /// Optional inline images as data URLs (`data:<mime>;base64,<data>`).
    public var images: [String]?

    public init(role: String, content: String, images: [String]? = nil) {
        self.role = role
        self.content = content
        self.images = images
    }
}

public struct WireToolSpec: Codable, Sendable {
    /// Canonical dotted tool name (e.g. `exec.shell`). The provider layer
    /// maps it wire-safe per endpoint grammar automatically.
    public var name: String
    public var description: String
    /// JSON Schema object for the tool's arguments.
    public var parameters: AnyJSON

    public init(name: String, description: String, parameters: AnyJSON) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

public enum WireAnswerRecovery: String, Codable, Sendable {
    case retry
    case resume
}

/// `op: "start"` — launch one run. Exactly one run may be active per
/// process; a second `start` while one is running is rejected with an
/// `error` event.
public struct WireStartOperation: Codable, Sendable {
    public var id: String
    public var baseUrl: String
    public var key: String
    public var model: String
    public var provider: WireProvider
    public var mode: WireMode
    public var messages: [WireStartMessage]
    public var tools: [WireToolSpec]
    /// Absolute path of the isolated engine database file.
    public var db: String
    public var conversationId: UUID
    /// Optional local text-only recovery. Does not add a durable user message.
    public var answerRecovery: WireAnswerRecovery?
    /// Optional explicit tier advertised by this core for this model. Nil preserves v1.
    public var reasoningEffort: String?
    public var contextTokens: Int?
    public var maxOutputTokens: Int?
    public var omitReasoningParameters: Bool?
    public var modelEffort: String?

    public init(id: String, baseUrl: String, key: String, model: String,
                provider: WireProvider, mode: WireMode,
                messages: [WireStartMessage], tools: [WireToolSpec],
                db: String, conversationId: UUID) {
        self.id = id
        self.baseUrl = baseUrl
        self.key = key
        self.model = model
        self.provider = provider
        self.mode = mode
        self.messages = messages
        self.tools = tools
        self.db = db
        self.conversationId = conversationId
    }
}

/// `op: "result"` — the host UI's answer to one `tool` event.
public struct WireResultOperation: Codable, Sendable {
    public var id: String
    public var callId: String
    public var text: String
    public var error: Bool

    public init(id: String, callId: String, text: String, error: Bool) {
        self.id = id
        self.callId = callId
        self.text = text
        self.error = error
    }
}

/// `op: "cancel"` — cancel the active run.
public struct WireCancelOperation: Codable, Sendable {
    public var id: String
    public init(id: String) { self.id = id }
}

/// `op: "steer"` — inject additional user text into the active run. While a
/// provider request is streaming, the request is cancelled and re-issued
/// with the steered text appended; between rounds it queues for the next
/// request.
public struct WireSteerOperation: Codable, Sendable {
    public var id: String
    public var text: String
    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public enum WireInbound: Sendable {
    case start(WireStartOperation)
    case result(WireResultOperation)
    case cancel(WireCancelOperation)
    case steer(WireSteerOperation)

    private enum CodingKeys: String, CodingKey {
        case op, v
    }

    private enum Op: String, Codable {
        case start, result, cancel, steer
    }

    /// Decode one protocol envelope, validating the version marker.
    public init(jsonData data: Data) throws {
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dictionary = object as? [String: Any] else {
            throw WireError.malformed("expected a JSON object")
        }
        guard let version = dictionary["v"] as? Int, version == WireProtocol.version else {
            throw WireError.unsupportedVersion
        }
        guard let opString = dictionary["op"] as? String,
              let op = Op(rawValue: opString) else {
            throw WireError.malformed("missing or unknown op")
        }
        let decoder = JSONDecoder()
        switch op {
        case .start:
            self = .start(try decoder.decode(WireStartOperation.self, from: data))
        case .result:
            self = .result(try decoder.decode(WireResultOperation.self, from: data))
        case .cancel:
            self = .cancel(try decoder.decode(WireCancelOperation.self, from: data))
        case .steer:
            self = .steer(try decoder.decode(WireSteerOperation.self, from: data))
        }
    }
}

public enum WireError: Error, Sendable, CustomStringConvertible {
    case malformed(String)
    case unsupportedVersion
    case runNotFound(String)
    case runAlreadyActive
    case invalidConfiguration(String)

    public var description: String {
        switch self {
        case .malformed(let detail): return "malformed wire operation: \(detail)"
        case .unsupportedVersion: return "unsupported wire protocol version"
        case .runNotFound(let id): return "no active run with id \(id)"
        case .runAlreadyActive: return "a run is already active in this process"
        case .invalidConfiguration(let detail): return "invalid configuration: \(detail)"
        }
    }
}

// MARK: - Outbound

/// Events emitted on stdout, one JSON object per line.
public enum WireOutboundEvent: Sendable {
    /// Visible assistant text only. Provider reasoning stays inside the engine.
    case delta(id: String, text: String)
    /// A model-requested tool invocation awaiting a `result` operation.
    case tool(id: String, callId: String, name: String, arguments: AnyJSON)
    /// The run finished normally (provider `completed`).
    case done(id: String, lengthLimited: Bool = false)
    /// The run failed (provider error, transport failure, bad request).
    case error(id: String, text: String)
    /// The run was cancelled (`cancel` op or task cancellation).
    case cancelled(id: String)

    private enum CodingKeys: String, CodingKey {
        case v, id, event, text, callId, name, arguments
    }

    public func encode() throws -> Data {
        var container = [String: Any]()
        container["v"] = WireProtocol.version
        switch self {
        case .delta(let id, let text):
            container["id"] = id
            container["event"] = "delta"
            container["text"] = text
        case .tool(let id, let callId, let name, let arguments):
            container["id"] = id
            container["event"] = "tool"
            container["callId"] = callId
            container["name"] = name
            container["arguments"] = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(arguments))
        case .done(let id, let lengthLimited):
            container["id"] = id
            container["event"] = "done"
            if lengthLimited { container["stopReason"] = "maxTokens" }
        case .error(let id, let text):
            container["id"] = id
            container["event"] = "error"
            container["text"] = text
        case .cancelled(let id):
            container["id"] = id
            container["event"] = "cancelled"
        }
        return try JSONSerialization.data(withJSONObject: container)
    }

    /// Deterministic JSON text for tests: sorted keys, UTF-8, no whitespace.
    public func encodedString() throws -> String {
        let data = try encode()
        guard let text = String(data: data, encoding: .utf8) else {
            throw WireError.malformed("event is not UTF-8 encodable")
        }
        return text
    }
}
