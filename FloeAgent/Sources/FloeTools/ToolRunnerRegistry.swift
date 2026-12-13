// FloeTools — Runtime tool runner registry (type-erased execution).
// See docs/ARCHITECTURE_AGENT_WORKSPACE.md §3/§6: descriptors register at
// compile time via `ToolCatalog`; concrete runners register at app startup
// via this registry. `CatalogToolExecutor` bridges the two so runtime
// modules never import tool implementation modules.

import Foundation
import FloeCore

/// Display correlation only. This value never controls routing, approval or ownership.
/// The call survives actor hops, including cold starts during environment resolution.
public struct ToolProgressOrigin: Hashable, Sendable {
    public let runID: UUID
    public let callID: String
    public let toolName: String

    @TaskLocal fileprivate static var active: Self?
    public static var current: Self? { active }
}

/// Type-erased executable tool: pairs the compile-time `Descriptor` with a
/// closure that decodes validated JSON arguments and runs the concrete
/// `AgentTool` implementation.
public struct AnyAgentTool: Sendable {
    public var isAvailable: @Sendable () -> Bool = { true }
    public var descriptor: ToolCatalog.Descriptor
    public var run: @Sendable (Data, ToolContext) async throws -> ToolExecutionOutput
    /// Decode + validate without executing. Used by background job submission
    /// so malformed arguments fail fast at the call site, not asynchronously.
    public var validateArguments: @Sendable (Data) throws -> Void
    /// Optional submit-time workspace check (decodes the same payload with the
    /// resolved workspace root). Tools with workspace-path arguments implement
    /// this so jobs.submit rejects a job whose entry file or directory does
    /// not exist *before* the durable record is created, instead of failing
    /// asynchronously inside the detached runner.
    public var preflightSubmission: (@Sendable (Data, URL?) async throws -> Void)?
    /// The environment routing this runner acquires through at execution
    /// time. Production runners keep the app-configured process-wide routing
    /// (`ToolEnvironmentRouting.shared`), which fail-closes on any explicit
    /// environmentID the real registry cannot resolve. A test-owned runner
    /// may carry its own routing instance so a fixture cannot mutate or
    /// depend on the process-wide routing without weakening either path.
    public let routing: ToolEnvironmentRouting

    public init(
        descriptor: ToolCatalog.Descriptor,
        run: @escaping @Sendable (Data, ToolContext) async throws -> ToolExecutionOutput,
        validateArguments: @escaping @Sendable (Data) throws -> Void = { _ in },
        preflightSubmission: (@Sendable (Data, URL?) async throws -> Void)? = nil,
        routing: ToolEnvironmentRouting = .shared
    ) {
        self.descriptor = descriptor
        self.run = run
        self.validateArguments = validateArguments
        self.preflightSubmission = preflightSubmission
        self.routing = routing
    }

    /// Renders a decoding failure as an actionable message naming the exact
    /// argument — including the argument's own schema description when the
    /// tool declares one — instead of the platform's opaque "data is missing".
    public static func describeDecodingError(_ error: DecodingError, toolName: String, parametersJSON: String = "") -> String {
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map(\.stringValue).joined(separator: ".")
        }
        /// Looks the property up in the tool's JSON schema and returns its
        /// declared description, so "missing required argument 'port'" also
        /// says what a port is and how to choose it.
        func schemaHint(_ key: String) -> String {
            guard let data = parametersJSON.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let property = object["properties"] as? [String: Any],
                  let field = property[key] as? [String: Any],
                  let description = field["description"] as? String, !description.isEmpty
            else { return "" }
            return " (\(description))"
        }
        switch error {
        case .keyNotFound(let key, _):
            return "missing required argument '\(key.stringValue)'\(schemaHint(key.stringValue)) for tool '\(toolName)'"
        case .typeMismatch(_, let context):
            return "argument '\(path(context))' for tool '\(toolName)' has the wrong type (\(context.debugDescription))"
        case .valueNotFound(_, let context):
            return "argument '\(path(context))' for tool '\(toolName)' is null but a value is required"
        case .dataCorrupted(let context):
            return "malformed arguments for tool '\(toolName)': \(context.debugDescription)"
        @unknown default:
            return "invalid arguments for tool '\(toolName)'"
        }
    }

    /// Type-erases a concrete `AgentTool`: decodes `argumentsJSON` into the
    /// tool's `Arguments`, validates them, then executes.
    public init<T: AgentTool>(_ tool: T) {
        self.descriptor = ToolCatalog.Descriptor(tool: T.self)
        self.validateArguments = { argumentsJSON in
            let arguments: T.Arguments
            do {
                arguments = try JSONDecoder().decode(T.Arguments.self, from: argumentsJSON)
            } catch let error as DecodingError {
                throw FloeError.validationFailed(AnyAgentTool.describeDecodingError(error, toolName: T.name, parametersJSON: T.parametersJSON))
            } catch {
                throw FloeError.validationFailed("Invalid arguments for tool '\(T.name)': \(error.localizedDescription)")
            }
            try tool.validate(arguments)
        }
        self.run = { argumentsJSON, context in
            let arguments: T.Arguments
            do {
                arguments = try JSONDecoder().decode(T.Arguments.self, from: argumentsJSON)
            } catch let error as DecodingError {
                throw FloeError.validationFailed(AnyAgentTool.describeDecodingError(error, toolName: T.name, parametersJSON: T.parametersJSON))
            } catch {
                throw FloeError.validationFailed("Invalid arguments for tool '\(T.name)': \(error.localizedDescription)")
            }
            try tool.validate(arguments)
            return try await tool.execute(arguments, context: context)
        }
        self.routing = .shared
    }

    /// Executes the tool with JSON-encoded arguments.
    public func execute(argumentsJSON: Data, context: ToolContext) async throws -> ToolExecutionOutput {
        guard isAvailable() else { throw FloeError.validationFailed("Tool is disabled or not configured: \(descriptor.name)") }
        let origin = context.toolCallID.flatMap { id -> ToolProgressOrigin? in
            // Child calls can reuse a parent provider's local call IDs. Their
            // boot remains visible at run/scene level without claiming a parent card.
            guard !id.isEmpty, context.childExecution == nil else { return nil }
            // A native tool can use an inner shell transport for the very
            // same call. Keep its visible outer name, never a sibling job's.
            if let outer = ToolProgressOrigin.current, outer.runID == context.runID, outer.callID == id {
                return outer
            }
            return ToolProgressOrigin(runID: context.runID, callID: id, toolName: descriptor.name)
        }
        return try await ToolProgressOrigin.$active.withValue(origin) {
            try await executeRouted(argumentsJSON: argumentsJSON, context: context)
        }
    }

    private func executeRouted(argumentsJSON: Data, context: ToolContext) async throws -> ToolExecutionOutput {
        var routedContext = context
        routedContext.executionToolName = descriptor.name
        var retried = false
        while true {
            let lease = try await routing.acquire(routedContext)
            do {
                let output = try await run(argumentsJSON, lease.context)
                await lease.finish()
                return output
            } catch let retry as ToolPreDispatchRetry {
                await lease.finish()
                guard !retried, try await routing.waitForPreDispatchRetry(routedContext, reason: retry) else { throw retry }
                try routedContext.cancellation.throwIfCancelled()
                try Task.checkCancellation()
                retried = true
            } catch {
                await lease.finish()
                throw error
            }
        }
    }
}

/// Runtime registry of executable tool runners, keyed by catalog name.
/// Thread-safe. Native tools register at app startup; bounded external tool
/// sources such as MCP may replace their own namespaced entries at runtime.
public final class ToolRunnerRegistry: @unchecked Sendable {
    /// Shared process-wide registry used by `CatalogToolExecutor`.
    public static let shared = ToolRunnerRegistry()

    private var runners: [String: AnyAgentTool] = [:]
    private let lock = NSLock()
    private var compatibilityNames = Set<String>()
    private var listedRunners: [AnyAgentTool]?

    public init() {}

    /// Registers (or replaces) the runner for `tool.descriptor.name`.
    public func register(_ tool: AnyAgentTool, compatibilityOnly: Bool = false) {
        guard !RetiredExecutionTools.contains(tool.descriptor.name) else { return }
        lock.lock()
        runners[tool.descriptor.name] = tool
        if compatibilityOnly { compatibilityNames.insert(tool.descriptor.name) } else { compatibilityNames.remove(tool.descriptor.name) }
        listedRunners = nil
        lock.unlock()
    }

    /// Type-erases and registers a concrete `AgentTool` in one call.
    public func register<T: AgentTool>(_ tool: T, compatibilityOnly: Bool = false) {
        register(AnyAgentTool(tool), compatibilityOnly: compatibilityOnly)
    }

    /// Looks up a runner by catalog name. Absent names surface as the
    /// structured "No runner registered" failure in `CatalogToolExecutor`.
    public func runner(named name: String) -> AnyAgentTool? {
        let tool = lock.withLock { runners[ToolAliasTable.canonical(name)] }
        return tool?.isAvailable() == true ? tool : nil
    }

    /// Returns the executable descriptor for a runtime-provided tool.
    public func descriptor(named name: String) -> ToolCatalog.Descriptor? {
        runner(named: name)?.descriptor
    }

    /// All currently executable runtime descriptors, sorted for deterministic
    /// provider requests and diagnostics.
    public var allDescriptors: [ToolCatalog.Descriptor] {
        let listed = lock.withLock {
            if let listedRunners { return listedRunners }
            let sorted = runners.values.filter { !compatibilityNames.contains($0.descriptor.name) }
                .sorted { $0.descriptor.name < $1.descriptor.name }
            listedRunners = sorted
            return sorted
        }
        // Availability can change without registration. Ask the live runner
        // on every request, outside the lock as during direct lookup.
        return listed.compactMap { $0.isAvailable() ? $0.descriptor : nil }
    }

    /// Removes runtime entries owned by one dynamic source. Native callers do
    /// not use this; MCP refresh/disconnect uses a stable namespaced prefix so
    /// one server cannot remove another server's tools.
    public func unregister(where shouldRemove: (String) -> Bool) {
        lock.lock()
        runners = runners.filter { !shouldRemove($0.key) }
        listedRunners = nil
        lock.unlock()
    }
}
