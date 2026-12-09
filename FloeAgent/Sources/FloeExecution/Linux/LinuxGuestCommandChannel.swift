// FloeExecution — Linux guest console command channel (protocol v3).
//
// The guest image runs one long-lived Floe runner on the virtio console. All
// host→guest payloads travel as base64 chunks so a payload can exceed the
// console tty's canonical line limit (a 64 KiB script is ~22 chunks), and the
// runner reassembles them before executing:
//
//   \x1eFLOE-EXEC <token> <payloadBytes> <chunkCount>\x1e\n
//   \x1eFLOE-CHUNK <token> <index> <base64>\x1e\n      (chunkCount lines)
//   \x1eFLOE-RUN <token>\x1e\n
//   payload = u32 fieldCount, then per field u32 byteCount + raw bytes,
//             field order = [cwd, stdin, argv0, argv1, ...]
//
// Command responses:
//   \x1eFLOE-BEGIN <token>\x1e
//   \x1eFLOE-OUT <token>\x1e <stdout bytes until the next marker>
//   \x1eFLOE-ERR <token>\x1e <stderr bytes until the next marker>
//   \x1eFLOE-END <token> <exit code>\x1e
//   \x1eFLOE-FAILED <token> <reason>\x1e   (process abandoned alive; never END)
//
// Section ownership: the runner keeps ONE console-wide owner and only
// re-announces OUT/ERR when that owner or the section kind changes
// (floe_exec.c ensure_section/section_release). The router mirrors that
// rule exactly: END/FAILED releases the section only when the ending
// token owns it, so a control exchange (SPAWN/KILL/ALIVE) or a sibling
// command ending can never strand an in-flight command's unmarked bytes.
//
// Capability negotiation (protocol 3): the host sends
//   \x1eFLOE-HELLO <token> [archive=<actions>]\x1e
// and the runner answers
//   \x1eFLOE-CAPS <token> runner=<version> protocol=3 maxCommands=N maxSessions=M[ net=<state>][ hostArchive=<actions>]\x1e
//   \x1eFLOE-END <token> 0\x1e
// The channel refuses guests whose runner predates protocol 3 with
// LinuxGuestError.runnerUpgradeRequired — concurrent tokens are only safe
// when the guest really routes them.
//
// Optional guest → host control requests (the `floe-host` bridge):
//
//   request: guest → host  \x1eFLOE-HOSTREQ <token> <base64 payload>\x1e
//   reply:   host → guest  \x1eFLOE-HOSTREPLY <token> <base64 reply>\x1e\n
//
// The guest runner emits a HOSTREQ for a live command token and waits for the
// reply instead of starting a child process. The host half is installed by the
// owner (the app layer) as a `LinuxGuestHostRequestHandler`; the obligation is
// deliberately small and safe:
//
//   * the capability is advertised in HELLO only while a handler is
//     installed, so a guest never sees `archive=…` before the host can serve
//     it (and an old runner that ignores the field is unaffected);
//   * only a command token this channel is currently running is accepted —
//     unknown, session or stale (post-reboot) tokens are dropped without a
//     reply and without side effects;
//   * the handler runs detached from the console router and never holds a
//     VM/pool slot, so a guest waiting for the reply cannot starve the
//     reader (or itself) and no deadlock is possible;
//   * request and reply stay bounded single lines (see
//     `LinuxGuestHostRequestCodec`); file bytes never travel through the
//     console;
//   * END/FAILED, a targeted interrupt, a router reset (guest reboot) and
//     channel close all cancel in-flight work; a reply whose router
//     generation no longer matches is dropped, never written into a later
//     boot;
//   * an uninstalled handler, a malformed frame or an oversized reply fails
//     explicitly with a small `status=error` reply instead of hanging the
//     guest until its own deadline.
//
// Interactive PTY sessions (shell.*) are concurrent too (protocol 3):
//   \x1eFLOE-OPEN <id> <payloadBytes> <chunkCount>\x1e\n + CHUNKs + RUN
//   payload = [mode="pty", cwd, columns, rows, argv0, argv1, ...]
//   host:  \x1eFLOE-IN <id> <base64>\x1e, \x1eFLOE-SIGNAL <id> INT|TERM|KILL|WINCH [rows]\x1e,
//          \x1eFLOE-CLOSE <id>\x1e
//   guest: \x1eFLOE-OUT <id>\x1e <raw pty bytes> \x1eFLOE-END <id> <exit>\x1e
//   (host input is always framed base64: the serial console has no reliable
//    raw channel and 0x1e/0x03 would collide with framing / the tty.)
//
// Multiple commands (bounded by LinuxGuestLimits.maxConcurrentCommands) and
// multiple PTY sessions (bounded by maxConcurrentSessions) run in parallel.
// The single console reader demultiplexes every guest frame by token into
// per-token bounded streams, so one chatty command cannot starve another,
// and control exchanges (SPAWN/KILL/ALIVE/HELLO) are prioritized ahead of
// bulk output delivery.
//
// Cancellation is token-local: the host sends FLOE-SIGNAL <token> INT, the
// guest escalates TERM -> KILL -> reap, and END arrives only after the
// process group is actually reaped. FLOE-FAILED means the child survived
// SIGKILL past the hard deadline; the channel marks itself poisoned so the
// owner resets the guest instead of believing anything stopped.
//
// Bytes before a token's BEGIN (boot logs, console echo) are discarded for
// that token. Output is capped while streaming, commands have a wall-clock
// timeout. The legacy raw 0x03 interrupt-all byte is only used by
// interrupt() as a last resort.
//
// Wire escape constraint: the console is in-band, so the router recognizes a
// frame boundary by the bytes themselves. A 0x1e followed by anything other
// than `FLOE-<known name> <valid token>` is preserved verbatim as section
// payload — raw 0x1e bytes, leading newlines, `\x1eFLOE-UNKNOWN …` and
// `\x1eFLOE-` without a token all survive byte-for-byte. The one sequence
// that cannot be represented is command output containing a byte-exact
// `\x1eFLOE-<known name> <token>\x1e` frame: it is (correctly) interpreted
// as that frame. Producers that must emit such bytes have to encode them.

import Foundation
import FloeCore
import FloeTools

/// A service cannot be safely released when the live guest runner cannot
/// prove that its complete process tree ended. Keep this distinct from a
/// missing image: the App can offer a preserving upgrade for an older image,
/// while a current image needs runtime repair instead of another download.
public enum LinuxGuestLocalServiceCapabilityError: Error, LocalizedError, Sendable, Equatable {
    case wholeTreeUnavailable

    public var errorDescription: String? {
        NSLocalizedString("linux_service.update_required", bundle: .main,
            value: "Update the Linux component, then try again.", comment: "Guest service supervision requires an updated Linux component")
    }
}

// MARK: - Per-process sensitive environment
//
// General Skill secrets need a delivery channel that is distinct from
// `ShellRunRequest.environment`: the ordinary dictionary is exported as a
// shell preamble (argv text and, for large scripts, a staged workspace
// file), which must never carry a credential. This type is the native-only
// request payload for exactly one guest child:
//   * it is never built from model tool arguments;
//   * it is never rendered into a shell command, staged file, stdin, job
//     record, checkpoint or log;
//   * the guest runner merges it into that child's envp only, so PID 1 and
//     concurrent tasks keep their own environment.
// Values are bounded and validated before any frame is written. All error
// text names the variable, never the value.

public struct SensitiveProcessEnvironment: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// Mirrors the guest runner's bounds (floe_exec.c MAX_ENV_*): the host
    /// never frames a block the pinned runner would reject, and the runner
    /// independently rejects anything above them.
    public static let maximumEntries = 64
    public static let maximumNameUTF8Bytes = 128
    public static let maximumValueUTF8Bytes = 32 * 1024
    public static let maximumTotalUTF8Bytes = 64 * 1024

    public let entries: [Entry]

    public init(entries: [Entry]) throws {
        guard entries.count <= Self.maximumEntries else {
            throw SensitiveProcessEnvironmentError.tooManyEntries(
                count: entries.count, maximum: Self.maximumEntries
            )
        }
        var seen = Set<String>()
        var total = 0
        for entry in entries {
            let nameBytes = entry.name.utf8.count
            let valueBytes = entry.value.utf8.count
            guard !entry.name.isEmpty else {
                throw SensitiveProcessEnvironmentError.emptyName
            }
            guard nameBytes <= Self.maximumNameUTF8Bytes else {
                throw SensitiveProcessEnvironmentError.nameTooLong(
                    name: entry.name, bytes: nameBytes, maximum: Self.maximumNameUTF8Bytes
                )
            }
            guard entry.name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
                throw SensitiveProcessEnvironmentError.invalidName(entry.name)
            }
            guard !entry.value.utf8.contains(0) else {
                throw SensitiveProcessEnvironmentError.valueContainsNUL(name: entry.name)
            }
            guard valueBytes <= Self.maximumValueUTF8Bytes else {
                throw SensitiveProcessEnvironmentError.valueTooLong(
                    name: entry.name, bytes: valueBytes, maximum: Self.maximumValueUTF8Bytes
                )
            }
            guard seen.insert(entry.name).inserted else {
                throw SensitiveProcessEnvironmentError.duplicateName(entry.name)
            }
            total += nameBytes + 1 + valueBytes
            guard total <= Self.maximumTotalUTF8Bytes else {
                throw SensitiveProcessEnvironmentError.totalTooLarge(
                    bytes: total, maximum: Self.maximumTotalUTF8Bytes
                )
            }
        }
        self.entries = entries
    }

    public init(_ variables: [String: String]) throws {
        try self.init(entries: variables
            .map { Entry(name: $0.key, value: $0.value) }
            .sorted { $0.name < $1.name })
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// Variable names only (safe for diagnostics and field-level receipts).
    public var names: [String] { entries.map(\.name) }

    /// A copy for a backend that needs the full environment dictionary. Do
    /// not persist or log the result; prefer `redactor` for output handling.
    public var valuesByName: [String: String] {
        Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.value) })
    }

    /// Exact envBlock size without building a second copy of the values.
    var wireByteCount: Int {
        entries.reduce(4) { total, entry in
            total + 4 + entry.name.utf8.count + 4 + entry.value.utf8.count
        }
    }

    /// Framing-order representation consumed by `LinuxGuestFraming` (kept
    /// primitive there so the wire encoder has no dependency on this type).
    var wireEntries: [(name: String, value: String)] {
        entries.map { (name: $0.name, value: $0.value) }
    }

    /// Rejects a sensitive name that the same request also sets as an
    /// ordinary variable: the preamble and the child envp would disagree.
    public func validateDisjoint(from ordinary: [String: String]) throws {
        let names = Set(entries.map(\.name))
        let overlap = ordinary.keys.filter { names.contains($0) }.sorted()
        guard overlap.isEmpty else {
            throw SensitiveProcessEnvironmentError.conflictsWithOrdinaryEnvironment(overlap)
        }
    }
}

extension SensitiveProcessEnvironment: CustomStringConvertible, CustomDebugStringConvertible {
    /// Deliberately redacted: values never appear in an interpolation,
    /// logger call, diagnostic dump or crash description.
    public var description: String {
        "SensitiveProcessEnvironment(entries: \(entries.count))"
    }
    public var debugDescription: String { description }
}

public enum SensitiveProcessEnvironmentError: Error, LocalizedError, Sendable, Equatable {
    case emptyName
    case invalidName(String)
    case nameTooLong(name: String, bytes: Int, maximum: Int)
    case valueContainsNUL(name: String)
    case valueTooLong(name: String, bytes: Int, maximum: Int)
    case duplicateName(String)
    case tooManyEntries(count: Int, maximum: Int)
    case totalTooLarge(bytes: Int, maximum: Int)
    case conflictsWithOrdinaryEnvironment([String])

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "A sensitive environment variable name is empty; use POSIX names such as OPENAI_API_KEY"
        case .invalidName(let name):
            return "Sensitive environment variable '\(name)' is not a POSIX name (letters, digits and underscore, not starting with a digit)"
        case .nameTooLong(let name, let bytes, let maximum):
            return "Sensitive environment variable '\(name)' is \(bytes) bytes; the name limit is \(maximum) bytes"
        case .valueContainsNUL(let name):
            return "Sensitive environment variable '\(name)' contains a NUL byte, which a process environment cannot carry"
        case .valueTooLong(let name, let bytes, let maximum):
            return "Sensitive environment variable '\(name)' is \(bytes) bytes; the per-value limit is \(maximum) bytes"
        case .duplicateName(let name):
            return "Sensitive environment variable '\(name)' is set more than once"
        case .tooManyEntries(let count, let maximum):
            return "\(count) sensitive environment variables were requested; the limit is \(maximum)"
        case .totalTooLarge(let bytes, let maximum):
            return "Sensitive environment values total \(bytes) bytes; the limit is \(maximum) bytes"
        case .conflictsWithOrdinaryEnvironment(let names):
            return "These variables are set twice (ordinary and sensitive): \(names.joined(separator: ", "))"
        }
    }
}

/// One scoped delivery attempt. The shell backend creates a ticket, runs the
/// production `LinuxCommandRunning.run`/`openSession` call inside
/// `SensitiveProcessEnvironmentCarrier.$pending.withValue`, and checks
/// `wasConsumed` afterwards. A backend that does not implement this channel
/// cannot consume the ticket, so the caller fails instead of silently
/// running the command without its secrets.
public final class SensitiveProcessEnvironmentTicket: @unchecked Sendable {
    public let environment: SensitiveProcessEnvironment
    private let lock = NSLock()
    private var consumed = false

    public init(_ environment: SensitiveProcessEnvironment) {
        self.environment = environment
    }

    /// Only the Linux guest command channel calls this. The first call wins;
    /// a second consumer in the same task gets nil instead of a duplicate
    /// delivery.
    func consume() -> SensitiveProcessEnvironment? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        consumed = true
        return environment
    }

    public var wasConsumed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return consumed
    }
}

/// Task-scoped carrier for the one production hop that still takes the
/// ordinary `LinuxCommandRunning` signature (shell backend → Linux runtime service
/// → registry → this channel). Task-local values are per command task, so
/// two concurrent children never share a ticket.
public enum SensitiveProcessEnvironmentCarrier {
    @TaskLocal public static var pending: SensitiveProcessEnvironmentTicket?
}

/// Marker adopted by the production Linux service that routes through
/// `LinuxGuestCommandChannel`. A `LinuxCommandRunning` backend that does not
/// adopt it is refused by `LinuxGuestShellBackend` before any command runs,
/// so a per-process secret can never be dropped silently.
public protocol LinuxGuestSensitiveEnvironmentDelivering: Sendable {}

enum LinuxGuestFraming {
    static let markerByte: UInt8 = 0x1e
    /// Guest→host frame names the router accepts. Anything else after a
    /// 0x1e marker is section payload, not a frame.
    static let guestFrameNames: Set<String> = ["BEGIN", "OUT", "ERR", "END", "FAILED", "PID", "CAPS", "HOSTREQ"]
    /// Longest accepted token (guest MAX_TOKEN). Tokens are printable ASCII
    /// without spaces, so a frame header is unambiguous.
    static let maxTokenBytes = 96

    static func isValidGuestToken(_ token: String) -> Bool {
        guard !token.isEmpty, token.utf8.count <= maxTokenBytes else { return false }
        return token.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7f }
    }
    /// Base64 characters per console line; the guest tty canonical buffer is
    /// 4096 bytes, so this stays well below it.
    static let maxChunkCharacters = 3000
    /// One-shot payloads whose whole EXEC line fits here are sent inline (the
    /// form the guest runner's parser handles without reassembly); anything
    /// larger uses CHUNK frames so no single console line exceeds the tty
    /// buffer.
    static let inlineLineLimit = 3800
    /// Guest protocol this host speaks. The runner reports its own protocol
    /// through FLOE-CAPS; anything below this fails channel setup.
    static let requiredProtocol = 3

    static func marker(_ name: String, token: String) -> Data {
        Data("\u{1e}FLOE-\(name) \(token)\u{1e}".utf8)
    }

    static func endMarkerPrefix(_ token: String) -> Data {
        Data("\u{1e}FLOE-END \(token) ".utf8)
    }

    static func failedMarkerPrefix(_ token: String) -> Data {
        Data("\u{1e}FLOE-FAILED \(token) ".utf8)
    }

    static func capsMarkerPrefix(_ token: String) -> Data {
        Data("\u{1e}FLOE-CAPS \(token) ".utf8)
    }

    static func controlLine(_ name: String, token: String, arguments: [String] = []) -> Data {
        let suffix = arguments.isEmpty ? "" : " " + arguments.joined(separator: " ")
        return Data("\u{1e}FLOE-\(name) \(token)\(suffix)\u{1e}\n".utf8)
    }

    static func payload(of argv: [String], workingDirectory: String?, standardInput: String?) -> Data {
        var payload = Data()
        let fields: [String] = [workingDirectory ?? "", standardInput ?? ""] + argv
        appendUInt32(UInt32(fields.count), to: &payload)
        for field in fields {
            let bytes = Data(field.utf8)
            appendUInt32(UInt32(bytes.count), to: &payload)
            payload.append(bytes)
        }
        return payload
    }

    /// Wire block for the sensitive environment field. The layout is
    /// `u32 entryCount` then `u32 nameBytes + name`, `u32 valueBytes + value`.
    /// Validation happens in `SensitiveProcessEnvironment`; this encoder is
    /// used only after a successful validation and never expands a value into
    /// a string that could be logged.
    static func environmentBlock(entries: [(name: String, value: String)]) -> Data {
        var block = Data()
        appendUInt32(UInt32(entries.count), to: &block)
        for entry in entries {
            let name = Data(entry.name.utf8)
            let value = Data(entry.value.utf8)
            appendUInt32(UInt32(name.count), to: &block)
            block.append(name)
            appendUInt32(UInt32(value.count), to: &block)
            block.append(value)
        }
        return block
    }

    /// EXECENV payload `[cwd, stdin, envBlock, argv...]`. A nil or empty
    /// environment is the ordinary EXEC payload; there is deliberately no
    /// mixed form in which env bytes land in a plain field.
    static func payload(
        of argv: [String],
        workingDirectory: String?,
        standardInput: String?,
        environmentEntries: [(name: String, value: String)]?
    ) -> Data {
        guard let environmentEntries, !environmentEntries.isEmpty else {
            return payload(of: argv, workingDirectory: workingDirectory, standardInput: standardInput)
        }
        var payload = Data()
        let environmentBytes = environmentBlock(entries: environmentEntries)
        let fields: [String] = [workingDirectory ?? "", standardInput ?? ""] + argv
        appendUInt32(UInt32(fields.count + 1), to: &payload)
        for (index, field) in fields.enumerated() {
            if index == 2 {
                appendUInt32(UInt32(environmentBytes.count), to: &payload)
                payload.append(environmentBytes)
            }
            let bytes = Data(field.utf8)
            appendUInt32(UInt32(bytes.count), to: &payload)
            payload.append(bytes)
        }
        return payload
    }

    /// Payload for a background service: `[cwd, logPath, argv...]`. The
    /// runner appends stdout/stderr to `logPath` (a guest path inside the
    /// environment share) and never waits for the process.
    static func servicePayload(of argv: [String], workingDirectory: String?, logPath: String) -> Data {
        var payload = Data()
        let fields: [String] = [workingDirectory ?? "", logPath] + argv
        appendUInt32(UInt32(fields.count), to: &payload)
        for field in fields {
            let bytes = Data(field.utf8)
            appendUInt32(UInt32(bytes.count), to: &payload)
            payload.append(bytes)
        }
        return payload
    }

    /// Control-channel payload as the standard u32 fieldCount table
    /// (the protocol-4 PROJOPEN spec: exactly `[baseRootfs, workspaceDir, nativeShareSlot]`).
    /// The field order and encoding are the runner's own; this helper keeps
    /// this module the single owner of the table codec.
    static func projectControlPayload(fields: [String]) -> Data {
        var payload = Data()
        appendUInt32(UInt32(fields.count), to: &payload)
        for field in fields {
            let bytes = Data(field.utf8)
            appendUInt32(UInt32(bytes.count), to: &payload)
            payload.append(bytes)
        }
        return payload
    }

    /// Inline EXEC envelope: `\x1eFLOE-EXEC <token> <base64 payload>\n`.
    /// Dedicated helper so the guest runner's native protocol check can drive
    /// the exact host bytes.
    static func execEnvelope(
        token: String,
        argv: [String],
        workingDirectory: String?,
        standardInput: String?
    ) -> Data {
        inlineEnvelope(name: "EXEC", token: token, payload: payload(of: argv, workingDirectory: workingDirectory, standardInput: standardInput))
    }

    static func inlineEnvelope(name: String, token: String, payload: Data) -> Data {
        Data("\u{1e}FLOE-\(name) \(token) \(payload.base64EncodedString())\n".utf8)
    }

    /// Frames for one payload transfer. EXEC accepts the inline fast path
    /// (the guest runner decodes both forms); OPEN and SPAWN are chunked only
    /// because the runner's session/service assemblers expect the header form.
    static func payloadFrames(name: String, token: String, payload: Data, allowInline: Bool = true) -> [Data] {
        if allowInline {
            let inline = inlineEnvelope(name: name, token: token, payload: payload)
            if inline.count <= inlineLineLimit { return [inline] }
        }
        return payloadHeader(name, token: token, payload: payload)
    }

    /// Frames for one payload transfer: header, base64 chunks, RUN.
    /// `extraArguments` precede the payload size/chunk count on the header
    /// line (the protocol-4 PROJOPEN header carries
    /// `<projectID> <generation>` there); the default keeps every existing
    /// call site byte-identical.
    static func payloadHeader(_ name: String, token: String, payload: Data, extraArguments: [String] = []) -> [Data] {
        var lines: [String] = []
        let base64 = payload.base64EncodedString()
        var start = base64.startIndex
        while start < base64.endIndex {
            let end = base64.index(start, offsetBy: maxChunkCharacters, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[start..<end]))
            start = end
        }
        if lines.isEmpty { lines.append("") }
        var headerArguments = extraArguments
        headerArguments.append("\(payload.count)")
        headerArguments.append("\(lines.count)")
        var frames: [Data] = [controlLine(name, token: token, arguments: headerArguments)]
        for (index, chunk) in lines.enumerated() {
            frames.append(controlLine("CHUNK", token: token, arguments: ["\(index)", chunk]))
        }
        frames.append(controlLine("RUN", token: token))
        return frames
    }

    static func sessionPayload(argv: [String], workingDirectory: String?, columns: Int, rows: Int) -> Data {
        var payload = Data()
        let fields: [String] = ["pty", workingDirectory ?? "", "\(max(1, columns))", "\(max(1, rows))"] + argv
        appendUInt32(UInt32(fields.count), to: &payload)
        for field in fields {
            let bytes = Data(field.utf8)
            appendUInt32(UInt32(bytes.count), to: &payload)
            payload.append(bytes)
        }
        return payload
    }

    /// OPENENV payload `[mode, cwd, columns, rows, envBlock, argv...]`. A nil
    /// or empty environment is the ordinary OPEN payload.
    static func sessionPayload(
        argv: [String],
        workingDirectory: String?,
        columns: Int,
        rows: Int,
        environmentEntries: [(name: String, value: String)]?
    ) -> Data {
        guard let environmentEntries, !environmentEntries.isEmpty else {
            return sessionPayload(argv: argv, workingDirectory: workingDirectory, columns: columns, rows: rows)
        }
        var payload = Data()
        let environmentBytes = environmentBlock(entries: environmentEntries)
        let fields: [String] = ["pty", workingDirectory ?? "", "\(max(1, columns))", "\(max(1, rows))"] + argv
        appendUInt32(UInt32(fields.count + 1), to: &payload)
        for (index, field) in fields.enumerated() {
            if index == 4 {
                appendUInt32(UInt32(environmentBytes.count), to: &payload)
                payload.append(environmentBytes)
            }
            let bytes = Data(field.utf8)
            appendUInt32(UInt32(bytes.count), to: &payload)
            payload.append(bytes)
        }
        return payload
    }

    /// The runner advertises `env=1` only when it implements EXECENV/OPENENV.
    /// An older runner's CAPS omits it, so a sensitive request fails closed
    /// instead of falling back to an inline export.
    static func supportsEnvironmentDelivery(capabilities: String?) -> Bool {
        guard let capabilities else { return false }
        return capabilities.split(separator: " ").contains("env=1")
    }

    /// Leader-PID and process-group liveness cannot prove that descendants
    /// have ended. Only this negotiated runner contract retains the owned
    /// SPAWN slot until its cgroup is empty, including after leader reap.
    static func supportsWholeServiceTree(capabilities: String?) -> Bool {
        guard let capabilities else { return false }
        let fields = capabilities.split(separator: " ").filter { $0.hasPrefix("serviceTree=") }
        return fields.count == 1 && fields[0] == "serviceTree=cgroup-v1"
    }

    static func sessionInputLine(sessionID: String, bytes: Data) -> Data {
        controlLine("IN", token: sessionID, arguments: [bytes.base64EncodedString()])
    }

    static func sessionSignalLine(sessionID: String, signal: String, rows: Int?, columns: Int?) -> Data {
        var arguments = [signal]
        if let rows { arguments.append("\(max(1, rows))") }
        if let columns { arguments.append("\(max(1, columns))") }
        return controlLine("SIGNAL", token: sessionID, arguments: arguments)
    }

    static func sessionCloseLine(sessionID: String) -> Data {
        controlLine("CLOSE", token: sessionID)
    }

    /// Raw PTY output starts at the OUT marker and ends at END, matching the
    /// one-shot channel so the guest runner reuses one writer.
    static func sessionOutputMarker(_ sessionID: String) -> Data {
        marker("OUT", token: sessionID)
    }

    static func sessionEndPrefix(_ sessionID: String) -> Data {
        Data("\u{1e}FLOE-END \(sessionID) ".utf8)
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    enum Section {
        case stdout
        case stderr
    }

    enum Progress: Equatable {
        case needMore
        case finished(Int32)
        case failed(String)
    }

    /// Streaming parser for one command token. Bounded: section buffers never
    /// exceed `maxOutputBytes`, and unparsed tails keep only the bytes a
    /// split marker could still need.
    struct Parser {
        let token: String
        let maxOutputBytes: Int
        private(set) var stdout = Data()
        private(set) var stderr = Data()
        private(set) var truncated = false
        private var pending = Data()
        private var sawBegin = false
        /// The END prefix was consumed; the pending bytes are the exit code
        /// digits and must not be flushed as command output.
        private var awaitingExitCode = false
        /// The FAILED prefix was consumed; the pending bytes are the reason.
        private var awaitingFailureReason = false
        private var section: Section = .stdout

        init(token: String, maxOutputBytes: Int) {
            self.token = token
            self.maxOutputBytes = maxOutputBytes
        }

        var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
        var stderrText: String { String(decoding: stderr, as: UTF8.self) }

        mutating func feed(_ data: Data) -> Progress {
            pending.append(data)
            let begin = LinuxGuestFraming.marker("BEGIN", token: token)
            let out = LinuxGuestFraming.marker("OUT", token: token)
            let err = LinuxGuestFraming.marker("ERR", token: token)
            let end = LinuxGuestFraming.endMarkerPrefix(token)
            let failed = LinuxGuestFraming.failedMarkerPrefix(token)
            let longestMarker = max(begin.count, out.count, err.count, end.count, failed.count)

            while true {
                if !sawBegin {
                    // BEGIN or FAILED can open the token's stream (FAILED
                    // arrives for a quarantine that raced the BEGIN). Both
                    // candidates are located before anything is consumed so
                    // a marker split across chunks is never half-eaten.
                    let beginRange = pending.range(of: begin)
                    let failedRange = pending.range(of: failed)
                    switch (beginRange, failedRange) {
                    case (nil, nil):
                        keepTail(longestMarker - 1)
                        return .needMore
                    case let (b?, f?) where b.lowerBound < f.lowerBound:
                        pending.removeSubrange(pending.startIndex..<b.upperBound)
                        sawBegin = true
                        section = .stdout
                        continue
                    case let (b?, nil):
                        pending.removeSubrange(pending.startIndex..<b.upperBound)
                        sawBegin = true
                        section = .stdout
                        continue
                    case let (_, f?):
                        pending.removeSubrange(pending.startIndex..<f.upperBound)
                        sawBegin = true
                        awaitingFailureReason = true
                        continue
                    }
                }

                if awaitingExitCode {
                    guard let terminator = pending.firstIndex(of: LinuxGuestFraming.markerByte) else {
                        if pending.count > 32 {
                            return .failed("guest exit marker is malformed")
                        }
                        return .needMore
                    }
                    let digits = String(decoding: pending[pending.startIndex..<terminator], as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    pending.removeSubrange(pending.startIndex...terminator)
                    return .finished(Int32(digits) ?? -1)
                }

                if awaitingFailureReason {
                    guard let terminator = pending.firstIndex(of: LinuxGuestFraming.markerByte) else {
                        if pending.count > 64 {
                            return .failed("guest failure marker is malformed")
                        }
                        return .needMore
                    }
                    let reason = String(decoding: pending[pending.startIndex..<terminator], as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    pending.removeSubrange(pending.startIndex...terminator)
                    return .failed("guest abandoned the process alive (\(reason)); the guest state is unknown")
                }

                var earliest: (range: Range<Data.Index>, kind: UInt8)?
                for (kind, marker) in [(UInt8(0), out), (UInt8(1), err), (UInt8(2), end), (UInt8(3), failed)] {
                    if let range = pending.range(of: marker) {
                        if let current = earliest {
                            if range.lowerBound < current.range.lowerBound {
                                earliest = (range, kind)
                            }
                        } else {
                            earliest = (range, kind)
                        }
                    }
                }

                guard let hit = earliest else {
                    // No marker yet: everything except a suffix that could
                    // still be the start of a split marker belongs to the
                    // current section. (Dropping it here would silently
                    // truncate output that spans more than one console chunk.)
                    flushPendingPrefix(markers: [begin, out, err, end, failed])
                    return .needMore
                }

                append(pending[pending.startIndex..<hit.range.lowerBound])
                pending.removeSubrange(pending.startIndex..<hit.range.upperBound)
                switch hit.kind {
                case 0:
                    section = .stdout
                case 1:
                    section = .stderr
                case 2:
                    awaitingExitCode = true
                    continue
                default:
                    awaitingFailureReason = true
                    continue
                }
            }
        }

        private mutating func append(_ bytes: Data.SubSequence) {
            guard !bytes.isEmpty else { return }
            var target = section == .stdout ? stdout : stderr
            let room = maxOutputBytes - target.count
            if room <= 0 {
                truncated = true
                return
            }
            if bytes.count > room {
                target.append(contentsOf: bytes.prefix(room))
                truncated = true
            } else {
                target.append(contentsOf: bytes)
            }
            if section == .stdout { stdout = target } else { stderr = target }
        }

        /// Appends the parseable prefix of `pending` to the current section
        /// and retains only the longest suffix that is still a proper prefix
        /// of one of `markers` (a marker split across console chunks). Used
        /// once BEGIN has been seen; the prelude before BEGIN is still
        /// discarded by `keepTail`.
        private mutating func flushPendingPrefix(markers: [Data]) {
            let maxTail = max(0, (markers.map(\.count).max() ?? 1) - 1)
            var retain = min(maxTail, pending.count)
            while retain > 0 {
                let tail = pending.suffix(retain)
                if markers.contains(where: { $0.starts(with: tail) }) { break }
                retain -= 1
            }
            let flushEnd = pending.index(pending.endIndex, offsetBy: -retain)
            append(pending[pending.startIndex..<flushEnd])
            pending.removeSubrange(pending.startIndex..<flushEnd)
        }

        private mutating func keepTail(_ count: Int) {
            guard count > 0, pending.count > count else { return }
            pending.removeFirst(pending.count - count)
        }
    }

    /// Streaming parser for one interactive session: everything between the
    /// opening marker (the runner's session BEGIN, or the first OUT) and END
    /// is raw terminal output.
    struct SessionParser {
        let sessionID: String
        private var pending = Data()
        private var sawBegin = false

        init(sessionID: String) {
            self.sessionID = sessionID
        }

        enum Progress: Equatable {
            case needMore
            case output(Data)
            case outputAndFinished(Data, Int32)
            case finished(Int32)
            case failed(String)
        }

        mutating func feed(_ data: Data) -> Progress {
            pending.append(data)
            // The runner announces a session with BEGIN and re-announces
            // output bursts with OUT; either opens the stream (a session
            // whose child produced no output still gets a BEGIN + END). Every
            // OUT after the opener is a section re-announcement caused by
            // interleaved command output and is STRIPPED, not delivered as
            // terminal bytes.
            let out = LinuxGuestFraming.sessionOutputMarker(sessionID)
            let begin = LinuxGuestFraming.marker("BEGIN", token: sessionID)
            let end = LinuxGuestFraming.sessionEndPrefix(sessionID)
            let failed = LinuxGuestFraming.failedMarkerPrefix(sessionID)
            var output = Data()
            while true {
                if !sawBegin {
                    // Earliest of OUT/BEGIN/FAILED wins; candidates are
                    // located before anything is consumed so a split marker
                    // is never half-eaten.
                    var opener: Range<Data.Index>?
                    var openerIsFailure = false
                    for (candidate, isFailure) in [(out, false), (begin, false), (failed, true)] {
                        guard let range = pending.range(of: candidate) else { continue }
                        if let current = opener {
                            if range.lowerBound < current.lowerBound {
                                opener = range
                                openerIsFailure = isFailure
                            }
                        } else {
                            opener = range
                            openerIsFailure = isFailure
                        }
                    }
                    guard let opener else {
                        trimToTail(max(out.count, begin.count, failed.count) - 1)
                        return output.isEmpty ? .needMore : .output(output)
                    }
                    if openerIsFailure {
                        // Quarantined before any PTY output: consume only up
                        // to the FAILED prefix and parse the reason below.
                        output.append(pending[pending.startIndex..<opener.lowerBound])
                        pending.removeSubrange(pending.startIndex..<opener.lowerBound)
                        sawBegin = true
                    } else {
                        pending.removeSubrange(pending.startIndex..<opener.upperBound)
                        sawBegin = true
                    }
                    continue
                }

                // Earliest of OUT (strip), END (clean exit) and FAILED
                // (quarantine) wins. Values are parsed from their prefix, so
                // a split value keeps the parser state instead of being lost.
                var hit: (range: Range<Data.Index>, kind: UInt8)?
                for (kind, candidate) in [(UInt8(0), out), (UInt8(1), end), (UInt8(2), failed)] {
                    guard let range = pending.range(of: candidate) else { continue }
                    if let current = hit {
                        if range.lowerBound < current.range.lowerBound { hit = (range, kind) }
                    } else {
                        hit = (range, kind)
                    }
                }
                guard let hit else {
                    // No marker: emit the payload now — holding a whole
                    // marker-sized tail back used to delay the final bytes
                    // of every quiet burst until the next burst (measured
                    // 2026-10-09: the last <27 bytes stayed invisible until
                    // more output arrived). Only an actual trailing run of
                    // bytes that could still grow into a split OUT/END/
                    // FAILED marker is kept; the router normally forwards
                    // each frame as one whole element, but the parser never
                    // half-eats a marker regardless.
                    let hold = Self.markerPrefixSuffixLength(pending, markers: [out, end, failed])
                    if hold < pending.count {
                        output.append(pending.prefix(pending.count - hold))
                        pending.removeFirst(pending.count - hold)
                    }
                    return output.isEmpty ? .needMore : .output(output)
                }
                output.append(pending[pending.startIndex..<hit.range.lowerBound])
                if hit.kind == 0 {
                    pending.removeSubrange(pending.startIndex..<hit.range.upperBound)
                    continue
                }
                guard let terminator = pending[hit.range.upperBound...].firstIndex(of: LinuxGuestFraming.markerByte) else {
                    // Value bytes still in flight; emit everything before the
                    // prefix and keep the prefix for the next feed.
                    pending.removeSubrange(pending.startIndex..<hit.range.lowerBound)
                    return output.isEmpty ? .needMore : .output(output)
                }
                let value = String(decoding: pending[hit.range.upperBound..<terminator], as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                pending.removeSubrange(pending.startIndex...terminator)
                if hit.kind == 2 {
                    return .failed("guest abandoned the session process alive (\(value))")
                }
                let exit = Int32(value) ?? -1
                return output.isEmpty ? .finished(exit) : .outputAndFinished(output, exit)
            }
        }

        private mutating func trimToTail(_ count: Int) {
            guard count > 0, pending.count > count else { return }
            pending.removeFirst(pending.count - count)
        }

        /// Longest suffix of `data` that is a proper prefix of any marker —
        /// the bytes a split marker could still grow from. Everything before
        /// that suffix is guaranteed payload and can be emitted immediately.
        static func markerPrefixSuffixLength(_ data: Data, markers: [Data]) -> Int {
            let maxMarker = markers.reduce(0) { max($0, $1.count) }
            let maxHold = min(data.count, max(0, maxMarker - 1))
            guard maxHold > 0 else { return 0 }
            for len in stride(from: maxHold, through: 1, by: -1) {
                let suffix = data.suffix(len)
                if markers.contains(where: { marker in
                    marker.count > len && marker.prefix(len).elementsEqual(suffix)
                }) {
                    return len
                }
            }
            return 0
        }
    }

    /// Parser for control responses (HELLO → CAPS + END, SPAWN → PID + END,
    /// KILL/ALIVE → END). Unlike the command parser it tolerates a missing
    /// BEGIN and keeps only bounded text (guest diagnostics), because
    /// control commands have no output sections.
    struct ControlParser {
        let token: String
        let maxTextBytes = 64 * 1024
        private(set) var pid: Int32?
        private(set) var capabilities: String?
        private(set) var text = Data()
        private var pending = Data()
        private var section: Section = .stdout

        init(token: String) {
            self.token = token
        }

        var textString: String { String(decoding: text, as: UTF8.self) }

        enum Progress: Equatable {
            case needMore
            case finished(exit: Int32)
        }

        mutating func feed(_ data: Data) -> Progress {
            pending.append(data)
            // PID is `\x1eFLOE-PID <token> <pid>\x1e`: the value follows the
            // token, so only the token plus a space is the marker prefix (a
            // closed marker would never match a real PID frame). CAPS is the
            // same shape. For both, the value is consumed only when its
            // closing 0x1e is already buffered — a frame split mid-value
            // keeps the prefix instead of losing the value.
            let pidPrefix = Data("\u{1e}FLOE-PID \(token) ".utf8)
            let capsPrefix = LinuxGuestFraming.capsMarkerPrefix(token)
            let begin = marker("BEGIN", token: token)
            let out = marker("OUT", token: token)
            let err = marker("ERR", token: token)
            let end = endMarkerPrefix(token)
            let markers = [pidPrefix, capsPrefix, begin, out, err, end]
            while true {
                var earliest: (range: Range<Data.Index>, kind: UInt8)?
                for (kind, candidate) in [(UInt8(0), pidPrefix), (UInt8(1), begin), (UInt8(2), out), (UInt8(3), err), (UInt8(4), end), (UInt8(5), capsPrefix)] {
                    if let range = pending.range(of: candidate) {
                        if let current = earliest {
                            if range.lowerBound < current.range.lowerBound { earliest = (range, kind) }
                        } else {
                            earliest = (range, kind)
                        }
                    }
                }
                guard let hit = earliest else {
                    flushPendingPrefix(markers: markers)
                    return .needMore
                }
                switch hit.kind {
                case 0, 5:
                    // Value frame: wait for the closing marker first.
                    guard let terminator = pending[hit.range.upperBound...].firstIndex(of: LinuxGuestFraming.markerByte) else {
                        if pending.count > 512 { return .finished(exit: -1) }
                        return .needMore
                    }
                    appendText(pending[pending.startIndex..<hit.range.lowerBound])
                    let value = String(decoding: pending[hit.range.upperBound..<terminator], as: UTF8.self)
                        .trimmingCharacters(in: hit.kind == 0 ? .whitespaces : .whitespacesAndNewlines)
                    pending.removeSubrange(pending.startIndex...terminator)
                    if hit.kind == 0 {
                        pid = Int32(value)
                    } else {
                        capabilities = value
                    }
                    continue
                case 1, 2, 3:
                    appendText(pending[pending.startIndex..<hit.range.lowerBound])
                    pending.removeSubrange(pending.startIndex..<hit.range.upperBound)
                    if hit.kind == 2 { section = .stdout }
                    if hit.kind == 3 { section = .stderr }
                    continue
                default:
                    // END: consume only when the exit digits are complete.
                    guard let terminator = pending[hit.range.upperBound...].firstIndex(of: LinuxGuestFraming.markerByte) else {
                        if pending.count > hit.range.upperBound + 32 { return .finished(exit: -1) }
                        return .needMore
                    }
                    appendText(pending[pending.startIndex..<hit.range.lowerBound])
                    let digits = String(decoding: pending[hit.range.upperBound..<terminator], as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    pending.removeSubrange(pending.startIndex...terminator)
                    return .finished(exit: Int32(digits) ?? -1)
                }
            }
        }

        /// Parsed `protocol=N` from the CAPS payload, nil when absent.
        var protocolVersion: Int? {
            guard let capabilities else { return nil }
            for field in capabilities.split(separator: " ") {
                if field.hasPrefix("protocol="), let value = Int(field.dropFirst("protocol=".count)) {
                    return value
                }
            }
            return nil
        }

        /// Validation seam for a CAPS payload obtained out of band (the
        /// registry's upgrade path reports the guest's answer verbatim).
        mutating func setCapabilitiesForValidation(_ value: String) {
            capabilities = value
        }

        private mutating func appendText(_ bytes: Data.SubSequence) {
            guard !bytes.isEmpty, text.count < maxTextBytes else { return }
            text.append(contentsOf: bytes.prefix(maxTextBytes - text.count))
        }

        /// Keep only a possible split marker; everything before it belongs
        /// to this token's bounded control response. The router delivers OUT
        /// separately from its text, so discarding that text loses ack fields.
        private mutating func flushPendingPrefix(markers: [Data]) {
            let maxTail = max(0, (markers.map(\.count).max() ?? 1) - 1)
            var retain = min(maxTail, pending.count)
            while retain > 0 {
                let tail = pending.suffix(retain)
                if markers.contains(where: { $0.starts(with: tail) }) { break }
                retain -= 1
            }
            let flushEnd = pending.index(pending.endIndex, offsetBy: -retain)
            appendText(pending[pending.startIndex..<flushEnd])
            pending.removeSubrange(pending.startIndex..<flushEnd)
        }
    }
}

/// One bounded per-token output stream. The console router pushes demuxed
/// chunks here; the token's consumer awaits them. `finish`/`fail` release
/// exactly one waiter, so cancellation can never abandon a continuation.
/// There is no hard failure on buffer pressure: a guest can always print
/// faster than the console drains, so the stream keeps the newest bytes
/// within its bound and drops the oldest — a token parser that stops
/// consuming can never block the router, and with it every other token.
///
/// Two reads exist: `next()` is the plain wait every long-lived token
/// consumer uses, and `nextCancellable()` is the cancellation-aware read the
/// bounded HELLO probe uses. A cancelled reader must never leave a suspended
/// continuation behind (its task group could then never exit against a
/// silent guest), so the cancellation wake is recorded on the stream and
/// honored even when it arrives BEFORE registration. It never finishes the
/// stream, so a reader that loses the race to a deadline (or to a sibling
/// chunk) cannot close the token for later chunks.
actor LinuxGuestTokenStream {
    /// One queued element. Control frames (BEGIN/OUT/ERR/END/FAILED/PID/CAPS)
    /// are never dropped; payload bytes are the only thing a flood may lose.
    private struct Entry {
        let data: Data
        let isControl: Bool
    }

    private var entries: [Entry] = []
    private var buffered = 0
    private let maxBufferedBytes: Int
    private var waiter: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var failure: (any Error & Sendable)?
    /// Payload bytes dropped under pressure (bounded stream). Counted, never
    /// silent: the first drop on a token is logged.
    private var droppedPayloadBytes = 0
    /// Control frames that had to be dropped. This can only happen when a
    /// single token is flooded far past the budget with control frames alone;
    /// it is counted separately so a hung token is diagnosable.
    private var droppedControlFrames = 0
    private var didLogDrop = false
    /// A cancellation-aware reader was cancelled. Recorded because the
    /// cancellation can land BEFORE the reader registers its continuation:
    /// without the record, that reader would install a waiter nothing ever
    /// resumes (lost wake) and hang its task group. Only `cancelWait` sets
    /// it; `wake()`, `finish()` and `fail()` never do.
    private var waitCancelled = false

    init(maxBufferedBytes: Int = 4 * 1024 * 1024) {
        self.maxBufferedBytes = maxBufferedBytes
    }

    func push(_ data: Data) {
        push(data, isControl: false)
    }

    /// Queues one control frame. Control frames are exempt from the drop
    /// policy so a command's END/FAILED can never be lost behind a flood of
    /// payload bytes from another (or the same) token: a lost END used to
    /// leave a caller waiting for its own timeout, and the follow-up
    /// interrupt/recovery path can poison the shared environment channel that
    /// other clients are still using.
    func pushControl(_ data: Data) {
        push(data, isControl: true)
    }

    private func push(_ data: Data, isControl: Bool) {
        guard !finished else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
            return
        }
        entries.append(Entry(data: data, isControl: isControl))
        buffered += data.count
        trimToBudget()
    }

    /// Bounds the buffer by dropping the OLDEST PAYLOAD entries first. Control
    /// frames stay until the payload budget is met; only if control frames
    /// alone exceed the budget are the oldest of those dropped too (and
    /// counted). This keeps the stream bounded without ever silently losing a
    /// token's completion.
    private func trimToBudget() {
        guard buffered > maxBufferedBytes, !entries.isEmpty else { return }
        var index = 0
        while buffered > maxBufferedBytes, index < entries.count {
            let entry = entries[index]
            if entry.isControl {
                index += 1
            } else {
                buffered -= entry.data.count
                droppedPayloadBytes += entry.data.count
                entries.remove(at: index)
            }
        }
        // Control-only residue: bound it too, but count it distinctly.
        while buffered > maxBufferedBytes, !entries.isEmpty {
            let entry = entries.removeFirst()
            buffered -= entry.data.count
            if entry.isControl { droppedControlFrames += 1 }
        }
        if !didLogDrop, droppedPayloadBytes > 0 || droppedControlFrames > 0 {
            didLogDrop = true
            FloeLogger(category: .tools).warning(
                "guest token stream dropped oldest output under pressure: payloadBytes=\(droppedPayloadBytes) controlFrames=\(droppedControlFrames)"
            )
        }
    }

    /// Diagnostics for the owner and the focused regressions.
    func dropCounters() -> (payloadBytes: Int, controlFrames: Int) {
        (droppedPayloadBytes, droppedControlFrames)
    }

    func next() async -> Data? {
        if let chunk = dequeue() { return chunk }
        if finished { return nil }
        return await withCheckedContinuation { continuation in
            install(continuation, cancellationAware: false)
        }
    }

    /// Cancellation-aware read used by the bounded probe wait. Data and
    /// closing semantics are identical to `next()`; the addition is that a
    /// cancelled reader always finishes (returns nil) instead of suspending
    /// on a non-cancellable continuation. The wake stays token-local and
    /// recorded, so a cancellation that lands before registration is not
    /// lost, and it never finishes or fails the stream: a chunk that arrives
    /// later (or the ordinary deadline wake) is unaffected.
    func nextCancellable() async -> Data? {
        if let chunk = dequeue() { return chunk }
        if finished { return nil }
        if waitCancelled { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                install(continuation, cancellationAware: true)
            }
        } onCancel: {
            Task { await self.cancelWait() }
        }
    }

    /// Cancels one cancellation-aware read: record the cancellation so a
    /// reader that has not registered yet still observes it, and wake a
    /// suspended waiter. Never finishes the stream and never consumes
    /// buffered bytes. Repeating the call is harmless.
    func cancelWait() {
        waitCancelled = true
        waiter?.resume(returning: nil)
        waiter = nil
    }

    /// Single registration point shared by `next()` and `nextCancellable()`.
    /// Buffered bytes win over a close (unchanged behavior), then a recorded
    /// cancellation completes a cancellation-aware reader immediately — this
    /// check runs inside the same isolated step that would install the
    /// waiter, so the wake cannot be lost between the two.
    private func install(_ continuation: CheckedContinuation<Data?, Never>, cancellationAware: Bool) {
        if finished || !entries.isEmpty {
            if let chunk = dequeue() {
                continuation.resume(returning: chunk)
            } else {
                continuation.resume(returning: nil)
            }
            return
        }
        if cancellationAware, waitCancelled {
            continuation.resume(returning: nil)
            return
        }
        waiter = continuation
    }

    private func dequeue() -> Data? {
        guard !entries.isEmpty else { return nil }
        let entry = entries.removeFirst()
        buffered -= entry.data.count
        return entry.data
    }

    func finish() {
        finished = true
        waiter?.resume(returning: nil)
        waiter = nil
    }

    /// Wakes a waiting reader with nil WITHOUT finishing the stream: a probe
    /// deadline uses this so the caller can still distinguish "the runner
    /// stayed silent" (stream open) from "the console closed". Unlike
    /// `cancelWait` it records nothing: a later reader still waits normally.
    func wake() {
        waiter?.resume(returning: nil)
        waiter = nil
    }

    func isFinished() -> Bool { finished }

    func fail(_ error: any Error & Sendable) {
        failure = error
        finish()
    }

    func takeFailure() -> (any Error & Sendable)? {
        let error = failure
        failure = nil
        return error
    }
}

/// One interactive guest terminal. Output is an ordered stream of raw PTY
/// bytes; input frames are base64 so binary keys never collide with markers.
public actor LinuxGuestInteractiveSession {
    public nonisolated let id: String
    /// Writes one frame through the owning channel's serialized console
    /// writer, so session input can never interleave mid-frame with command
    /// or control traffic.
    private let sendFrame: @Sendable (Data) async throws -> Void
    private var exitCode: Int32?
    private var failedReason: String?
    private var finished = false
    private var closeRequested = false

    /// Output routed to this session and not read yet. Single buffered path:
    /// `nextOutput` drains it (the terminal owner polls), so there is
    /// deliberately no second stream duplicate — an unconsumed AsyncStream
    /// used to retain a full copy of every session byte indefinitely.
    ///
    /// Bounded like the visible terminal ring (1 MB). Active output never
    /// approaches the bound (one exchange drains ≤ 64 KB immediately); if an
    /// UNPOLLED session exceeds it, the session fails closed with a
    /// structured, recoverable `failure` (surfaced by the owner OUTSIDE the
    /// terminal renderer), the unread bytes are cleared — a truncated tail
    /// cannot preserve decoder state, so none is kept — and the guest
    /// session is asked to CLOSE exactly once through the normal reap
    /// lifecycle. Other sessions and the VM are unaffected; the owner
    /// reconnects to continue.
    static let maxPendingOutputBytes = 1 * 1024 * 1024

    /// Stable machine-readable code carried by `failure` for the unread
    /// output overflow, so owners can map it to a localized presentation
    /// without string-fragment matching. Technical detail (byte counts etc.)
    /// is logged at the failure site, not embedded in the code.
    public static let outputOverflowFailureCode = "output-overflow"

    init(id: String, sendFrame: @escaping @Sendable (Data) async throws -> Void) {
        self.id = id
        self.sendFrame = sendFrame
    }

    public var isFinished: Bool { finished }
    public var terminalExitCode: Int32? { exitCode }
    /// Non-nil when the guest abandoned the session process alive (quarantined).
    public var failure: String? { failedReason }

    private var pendingChunks: [Data] = []
    private var pendingBytes = 0
    private var outputWaiter: CheckedContinuation<Data?, Never>?
    /// Identity of the live waiter. Timeout-expiry and cancellation hops are
    /// scheduled as unstructured tasks, so they can land after a later read
    /// has already installed a new waiter; both paths must affect ONLY the
    /// generation they belong to and never a subsequent read.
    private var outputWaitGeneration: UUID?
    private var outputWaiterTimeout: Task<Void, Never>?

    /// Next buffered output chunk, waiting up to `timeoutMs`. Returns nil on
    /// timeout or when the session ended.
    ///
    /// The bounded wait is an actor-serialized timeout (not a racing task
    /// group): `deliver` resumes the waiter with the chunk directly, and if
    /// the timeout fires first the chunk stays in `pendingChunks` for the
    /// next call. A task-group race here discarded chunks that were resumed
    /// concurrently with the timeout, freezing terminal output after
    /// arbitrary partial lines (measured 2026-10-09 on the real VM: the
    /// guest had echoed and executed the whole command while the owner kept
    /// only the bytes delivered outside the race window).
    public func nextOutput(timeoutMs: Int) async -> Data? {
        // A caller that is already cancelled must not consume buffered bytes:
        // the caller treats cancellation as "no data" and the chunk would be
        // lost to it. Queued data stays for the next live read.
        if Task.isCancelled { return nil }
        if !pendingChunks.isEmpty {
            let chunk = pendingChunks.removeFirst()
            pendingBytes -= chunk.count
            return chunk
        }
        if finished { return nil }
        let generation = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                if !pendingChunks.isEmpty {
                    let chunk = pendingChunks.removeFirst()
                    pendingBytes -= chunk.count
                    continuation.resume(returning: chunk)
                    return
                }
                if finished {
                    continuation.resume(returning: nil)
                    return
                }
                // Single-waiter ownership: displacing a stale waiter (only
                // possible after a missed cancellation) completes it and
                // cancels its timeout before the new one installs.
                if let stale = outputWaiter {
                    outputWaiter = nil
                    stale.resume(returning: nil)
                }
                outputWaiterTimeout?.cancel()
                outputWaiter = continuation
                outputWaitGeneration = generation
                let ms = max(0, timeoutMs)
                outputWaiterTimeout = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(ms))
                    guard !Task.isCancelled else { return }
                    await self?.expireOutputWaiter(generation)
                }
            }
        } onCancel: {
            Task { await self.cancelOutputWait(generation) }
        }
    }

    /// Timeout expiry: only the generation that installed the current waiter
    /// may complete it. A timeout task from an earlier read that wakes late
    /// must leave a later read's waiter untouched.
    private func expireOutputWaiter(_ generation: UUID) {
        guard outputWaitGeneration == generation, let waiter = outputWaiter else { return }
        outputWaiter = nil
        outputWaitGeneration = nil
        outputWaiterTimeout = nil
        waiter.resume(returning: nil)
    }

    /// Cancellation of one read: generation-guarded for the same reason as
    /// the timeout — a cancelled read must never complete a later read.
    private func cancelOutputWait(_ generation: UUID) {
        guard outputWaitGeneration == generation else { return }
        outputWaiterTimeout?.cancel()
        outputWaiterTimeout = nil
        outputWaitGeneration = nil
        guard let waiter = outputWaiter else { return }
        outputWaiter = nil
        waiter.resume(returning: nil)
    }

    public func write(_ text: String) async throws {
        guard !finished else { throw LinuxGuestError.consoleUnavailable("session \(id) has ended") }
        try await sendFrame(LinuxGuestFraming.sessionInputLine(sessionID: id, bytes: Data(text.utf8)))
    }

    public func signal(_ signal: LinuxGuestSessionSignal, rows: Int? = nil, columns: Int? = nil) async {
        guard !finished else { return }
        try? await sendFrame(LinuxGuestFraming.sessionSignalLine(
            sessionID: id,
            signal: signal.rawValue,
            rows: rows,
            columns: columns
        ))
    }

    /// Signals the guest to close the session (TERM escalation) and returns
    /// immediately; the session stays registered until the guest's END
    /// (reaped) or FAILED arrives on the token stream, so the close is
    /// confirmed rather than assumed.
    public func close() async {
        guard !finished else { return }
        closeRequested = true
        try? await sendFrame(LinuxGuestFraming.sessionCloseLine(sessionID: id))
    }

    fileprivate func deliver(_ data: Data) async {
        guard !finished else { return }
        outputWaiterTimeout?.cancel()
        outputWaiterTimeout = nil
        outputWaitGeneration = nil
        if let waiter = outputWaiter {
            outputWaiter = nil
            waiter.resume(returning: data)
        } else {
            pendingChunks.append(data)
            pendingBytes += data.count
        }
        guard pendingBytes > Self.maxPendingOutputBytes else { return }
        // An unpolled terminal let output exceed the bound. Fail closed with
        // a structured, recoverable error: the owner displays `failure`
        // outside the terminal renderer, the unread bytes are cleared (a
        // truncated tail cannot preserve UTF-8/ANSI decoder state, so none
        // is retained or rendered), and the guest session is asked to CLOSE
        // exactly once through the existing reap path (guest END retires the
        // channel-side registration). Other sessions and the VM are
        // unaffected; exactly-once holds because `fail` marks the session
        // finished and later delivers return early.
        pendingChunks.removeAll()
        pendingBytes = 0
        fail(Self.outputOverflowFailureCode)
        FloeLogger(category: .tools).error(
            "Linux guest terminal session \(id) overflowed the unread \(Self.maxPendingOutputBytes)-byte buffer; failed closed (reconnect to continue)"
        )
        try? await sendFrame(LinuxGuestFraming.sessionCloseLine(sessionID: id))
    }

    fileprivate func finish(exit: Int32) {
        guard !finished else { return }
        finished = true
        exitCode = exit
        outputWaiterTimeout?.cancel()
        outputWaiterTimeout = nil
        outputWaitGeneration = nil
        if let waiter = outputWaiter {
            outputWaiter = nil
            waiter.resume(returning: nil)
        }
    }

    fileprivate func fail(_ reason: String) {
        guard !finished else { return }
        finished = true
        failedReason = reason
        outputWaiterTimeout?.cancel()
        outputWaiterTimeout = nil
        outputWaitGeneration = nil
        if let waiter = outputWaiter {
            outputWaiter = nil
            waiter.resume(returning: nil)
        }
    }
}

public enum LinuxGuestSessionSignal: String, Sendable {
    case interrupt = "INT"
    case terminate = "TERM"
    case kill = "KILL"
    case window = "WINCH"
}

// MARK: - optional guest → host control requests

/// One bounded guest control request (currently the runner's optional
/// `floe-host archive …` bridge). `payload` is the decoded protocol line the
/// guest encoded; `token` is the live command token the reply must address.
public struct LinuxGuestHostRequest: Sendable, Equatable {
    /// The guest command token this request belongs to. Replies are only
    /// accepted by a guest still waiting on this token.
    public let token: String
    /// Decoded bounded payload (`HostArchiveProtocol` line for the archive
    /// bridge). Never larger than `LinuxGuestHostRequestCodec.maxPayloadBytes`.
    public let payload: String

    public init(token: String, payload: String) {
        self.token = token
        self.payload = payload
    }
}

/// Host half of the optional guest bridge: the HELLO advertisement plus the
/// responder. Installing one is what makes the capability real — nothing is
/// advertised before a handler exists, and no request is served after it is
/// removed.
public struct LinuxGuestHostRequestHandler: Sendable {
    /// HELLO argument advertising the capability, e.g.
    /// `archive=create,extract,list,decompress`. Empty means nothing is
    /// advertised.
    public let helloArgument: String
    /// Serves one request and returns a bounded single-line reply. Runs
    /// detached from the console router; cancellation is cooperative and is
    /// also asked for on END/FAILED, targeted interrupt, reboot and close.
    public let handle: @Sendable (LinuxGuestHostRequest, CancellationToken) async -> String

    public init(
        helloArgument: String,
        handle: @escaping @Sendable (LinuxGuestHostRequest, CancellationToken) async -> String
    ) {
        self.helloArgument = helloArgument
        self.handle = handle
    }
}

/// Bounded wire codec for the guest → host control frames. The bounds mirror
/// the runner's own constants (`FLOE_HOST_PAYLOAD_MAX` / `FLOE_HOST_REPLY_MAX`
/// in `LinuxGuest/runner/floe_host_archive.h`); the frame stays a single
/// console line far below the guest tty's 4096-byte canonical buffer.
public enum LinuxGuestHostRequestCodec {
    /// Largest accepted decoded request payload (`FLOE_HOST_PAYLOAD_MAX`).
    public static let maxPayloadBytes = 2048
    /// Largest accepted decoded reply. The runner rejects a reply at or above
    /// its own 2048-byte buffer; 1024 keeps the base64 frame bounded with
    /// margin and well above the bridge's real replies.
    public static let maxReplyBytes = 1024

    /// Decodes the base64 request payload. Strict on purpose: non-canonical
    /// base64, padding/truncation damage and non-UTF-8 bytes all answer nil
    /// (never a partial payload, never a replacement-character string), so a
    /// corrupt frame becomes an explicit bounded failure instead of work on a
    /// silently altered request.
    public static func decodePayload(_ encoded: String) -> String? {
        guard encoded.utf8.count <= ((maxPayloadBytes + 2) / 3) * 4 + 4,
              encoded.utf8.count % 4 == 0 else {
            return nil
        }
        guard let data = Data(base64Encoded: encoded, options: []),
              !data.isEmpty, data.count <= maxPayloadBytes,
              let payload = String(data: data, encoding: .utf8) else {
            return nil
        }
        return payload
    }

    /// A reply that always fits the reply bound. An oversized handler reply
    /// is replaced by a small explicit failure: truncation would corrupt the
    /// protocol line, and silence would hang the guest until its deadline.
    public static func boundedReply(_ reply: String) -> String {
        guard reply.utf8.count > maxReplyBytes else { return reply }
        return "status=error code=reply-too-large detail=the host reply exceeded \(maxReplyBytes) bytes"
    }

    /// One host → guest reply frame.
    public static func replyFrame(token: String, reply: String) -> Data {
        Data("\u{1e}FLOE-HOSTREPLY \(token) \(Data(reply.utf8).base64EncodedString())\u{1e}\n".utf8)
    }
}

/// Small explicit failure the host sends when it cannot even start the
/// handler (malformed/oversized frame). The guest maps a non-ok status to
/// exit 125 and prints the detail instead of waiting out its own deadline.
public enum LinuxGuestHostRequestFailure {
    public static let reply = "status=error code=malformed-request detail=the host could not decode the control request"
}

/// Concurrent command/session channel over one guest console (protocol 3).
/// One router task demultiplexes the console byte stream into per-token
/// bounded streams; commands, sessions and control exchanges consume their
/// own token's stream, so they proceed independently. The actor serializes
/// registration only; guest work is never serialized across tokens.
public actor LinuxGuestCommandChannel {
    private let transport: any LinuxGuestConsoleTransport
    private let limits: LinuxGuestLimits
    private var stream: AsyncStream<Data>?
    private var consoleReader: Task<Void, Never>?
    private var negotiated = false
    /// Last CAPS payload accepted for this boot. Used only to gate the
    /// sensitive environment frame (`env=1`); it carries no secret.
    private var negotiatedCapabilities: String?
    /// Live per-token streams. The router writes, token owners read.
    private var tokenStreams: [String: LinuxGuestTokenStream] = [:]
    /// Console byte residue between router reads (frames split across chunks).
    private var routerPending = Data()
    private var runningCommands: Set<String> = []
    private var sessions: [String: LinuxGuestInteractiveSession] = [:]
    /// Interrupts (timeout/cancellation) signaled to the guest but not yet
    /// confirmed by END/FAILED. The command's caller keeps consuming its
    /// token until the guest proves the process group is reaped (END) or
    /// admits it is not (FAILED → poison). Key = command token.
    private var pendingInterrupts: [String: any Error & Sendable] = [:]
    private var poisoned = false
    private(set) var closed = false
    /// Optional observer for protocol-4 supervisor EVENT notices
    /// (`\x1eFLOE-EVENT <project> <generation> <kind> <detail>\x1e`).
    /// Installed only by the trusted supervisor client; a data-channel
    /// (protocol 3) runner never emits EVENT, so this stays nil and inert on
    /// every ordinary command channel. The second closure argument is the
    /// router generation at receipt so the client can fence notices from an
    /// older boot.
    private var supervisorEventObserver: (@Sendable (String, UInt64) -> Void)?
    /// Installed responder for the optional guest → host control bridge. nil
    /// keeps the capability unadvertised and every HOSTREQ unserved.
    private var hostRequestHandler: LinuxGuestHostRequestHandler?
    /// One in-flight host request. The `id` is the request's identity: a
    /// timeout, a late handler return or a client reset may race with a later
    /// request on the same live command token, and only the state whose id
    /// still matches may clean up or write a reply.
    private struct HostRequestState {
        let id: UInt64
        let generation: UInt64
        let cancellation: CancellationToken
        var work: Task<Void, Never>?
        var watchdog: Task<Void, Never>?
    }

    /// In-flight host work keyed by live command token.
    private var hostRequests: [String: HostRequestState] = [:]
    private var hostRequestCounter: UInt64 = 0
    /// Bumped by `resetRouterState()` (guest reboot boundary). A reply whose
    /// captured generation is stale is dropped instead of written into the
    /// new boot's console.
    private var routerGeneration: UInt64 = 0

    /// Identity context for staged command tracing, installed by the
    /// registry once the session identity exists. Identity fields only —
    /// never command bodies or sensitive arguments.
    private var traceContext: TraceContext?

    /// Staged command lifecycle trace. Written for stalled-channel
    /// investigation: queued → sent → guest-accepted → output →
    /// cancel/stop-confirmed → guest exit. Carries environment,
    /// launchGeneration, lease and request id; never the command itself.
    public enum Stage: String, Sendable {
        case admitted
        case sent
        case guestAccepted
        case cancelRequested
        case stopConfirmed
        case completed
        case guestExited
        case poisoned
    }

    public struct TraceContext: Sendable, Equatable {
        public var environmentID: String
        public var launchGeneration: UInt64
        public var lease: String?

        public init(environmentID: String, launchGeneration: UInt64, lease: String? = nil) {
            self.environmentID = environmentID
            self.launchGeneration = launchGeneration
            self.lease = lease
        }
    }

    /// Installed by the session owner after registration (generation + lease
    /// only exist then). Passing nil disables tracing.
    public func setTraceContext(_ context: TraceContext?) {
        traceContext = context
    }

    private func trace(_ stage: Stage, token: String, note: String = "") {
        guard let traceContext else { return }
        let suffix = note.isEmpty ? "" : " note=\(note)"
        FloeLogger(category: .tools).info(
            "guestCommand stage=\(stage.rawValue) environment=\(traceContext.environmentID) generation=\(traceContext.launchGeneration) lease=\(traceContext.lease ?? "-") request=\(token) routerGeneration=\(routerGeneration)\(suffix)"
        )
    }

    /// Honest quarantine wording shared by the recovery paths and asserted by
    /// tests: poison means the session was torn down and the NEXT command
    /// cold-starts a fresh guest — never "the guest must be reset" and never
    /// a claim about whether the interrupted command ran.
    static let unresponsiveTokenMessage =
        "guest did not confirm the interrupted command stopped within the stop-recovery window; the process state is unknown. This guest session was torn down and its channel poisoned: the next command automatically cold-starts a fresh guest with the last successful configuration. Do not assume the interrupted command did or did not run."
    static let silentStartupMessage =
        "guest produced no response to an accepted command within 30s; the process state is unknown. This guest session was torn down and its channel poisoned: the next command automatically cold-starts a fresh guest with the last successful configuration. Do not assume the command did or did not start."

    public init(transport: any LinuxGuestConsoleTransport, limits: LinuxGuestLimits = .standard) {
        self.transport = transport
        self.limits = limits
    }

    /// Upgrade-mode channel: speaks to a legacy (pre-HELLO) runner strictly
    /// one exchange at a time. Used only by the registry's in-guest runner
    /// upgrade path, which runs a bounded serial command sequence before any
    /// concurrent work is allowed. Never negotiate; run() skips HELLO and
    /// rejects any concurrency.
    init(transport: any LinuxGuestConsoleTransport, limits: LinuxGuestLimits, legacySerialMode: Bool) {
        self.transport = transport
        self.limits = limits
        self.legacySerialMode = legacySerialMode
    }

    private var legacySerialMode = false

    /// True while at least one command or interactive session is in flight.
    public var isBusy: Bool { !runningCommands.isEmpty || !sessions.isEmpty }

    /// True when the guest abandoned a process alive or violated the framing
    /// protocol; the owner should reset the guest instead of reusing it.
    public var isPoisoned: Bool { poisoned }

    /// Number of live per-token streams. Diagnostic/test seam only: a
    /// cancelled probe (or any failed exchange) must unregister its attempt
    /// token, so token cleanup is directly observable. Production logic never
    /// reads this.
    var liveTokenCount: Int { tokenStreams.count }

    /// Bounded stop-recovery window after a targeted interrupt: the guest
    /// must answer END (process group reaped) or FAILED (unreaped) inside
    /// this window. Silence is a quarantine — the channel poisons and the
    /// owner resets the guest — never a "stopped" claim. The window covers
    /// the guest's own signal escalation (requested signal -> TERM -> KILL
    /// -> reap) plus console latency, with margin over the configured
    /// `interruptGrace`.
    private var interruptRecoveryWindow: TimeInterval {
        max(1, limits.interruptGrace + 8)
    }

    // MARK: capability negotiation

    /// Installs (or clears, with nil) the optional guest → host control
    /// responder. The HELLO advertisement follows the installed state: with a
    /// handler the next negotiation advertises its `helloArgument`; without
    /// one nothing is advertised and inbound HOSTREQ frames are ignored. The
    /// owner calls this before the first HELLO on the channel.
    public func installHostRequestHandler(_ handler: LinuxGuestHostRequestHandler?) {
        hostRequestHandler = handler
    }

    /// Installs (or clears, with nil) the resident-supervisor EVENT observer.
    /// Returns the router generation the observer is fenced under: notices
    /// delivered with a different generation belong to an older boot and must
    /// be discarded by the client until it re-installs (reconnect). nil keeps
    /// every EVENT frame dropped. Internal: same-module typed client and the
    /// focused regressions only.
    @discardableResult
    func installSupervisorEventObserver(
        _ observer: (@Sendable (String, UInt64) -> Void)?
    ) -> UInt64 {
        supervisorEventObserver = observer
        return routerGeneration
    }

    /// The HELLO argument the next negotiation advertises, nil when no
    /// handler is installed (or its argument is empty).
    var advertisedHostRequestArgument: String? {
        guard let argument = hostRequestHandler?.helloArgument, !argument.isEmpty else { return nil }
        return argument
    }

    /// In-flight HELLO negotiation shared by concurrent callers, so N
    /// simultaneous run() calls produce one probe, not N.
    private var negotiationTask: Task<String?, Error>?

    /// Sends FLOE-HELLO and requires protocol >= 3. Idempotent; concurrent
    /// callers await the same probe.
    func ensureNegotiated() async throws {
        if negotiated || legacySerialMode { return }
        if let negotiationTask {
            _ = try await negotiationTask.value
            return
        }
        let task = Task { [weak self] () throws -> String? in
            guard let self else { return nil }
            return try await self.probeCapabilities(timeout: 10, requireCurrentProtocol: true)
        }
        negotiationTask = task
        defer { negotiationTask = nil }
        _ = try await task.value
    }

    /// One HELLO attempt's outcome. `unanswered` keeps whatever the attempt's
    /// parser saw (a CAPS line without a closing END), exactly like the
    /// previous single-send probe.
    private enum HelloAttemptOutcome {
        case answered(exit: Int32, capabilities: String?, protocolVersion: Int?)
        case unanswered(capabilities: String?)
    }

    /// How long one HELLO attempt waits before the probe re-sends it. A guest
    /// console may not carry an input frame written before its tty is open
    /// (observed on the OpenSBI/6.18 guest pair: the frame reaches the VM but
    /// the booted runner — demonstrably alive, it brings the network up —
    /// never sees it). One early HELLO would therefore time out against a
    /// healthy runner. Retrying inside the caller's bounded deadline makes
    /// the probe independent of that boot window; the first complete answer
    /// still wins and a late duplicate for an earlier attempt has no
    /// registered token, so it is dropped by the router.
    static let helloRetryInterval: TimeInterval = 5

    /// Raw capability probe: sends FLOE-HELLO and returns the CAPS payload
    /// the runner answered (nil when the runner predates HELLO — a legacy
    /// runner never answers, so the probe times out). When
    /// `requireCurrentProtocol` is set, a missing/old protocol throws
    /// runnerUpgradeRequired instead of returning.
    public func probeCapabilities(
        timeout: TimeInterval = 10,
        requireCurrentProtocol: Bool = false
    ) async throws -> String? {
        switch try await exchangeHello(timeout: timeout) {
        case .answered(exit: 0, capabilities: let payload?, protocolVersion: let version)
            where !requireCurrentProtocol || (version ?? 0) >= LinuxGuestFraming.requiredProtocol:
            negotiatedCapabilities = payload
            if requireCurrentProtocol { negotiated = true }
            return payload
        case .answered(_, let payload, _) where requireCurrentProtocol,
             .unanswered(let payload) where requireCurrentProtocol:
            throw LinuxGuestError.runnerUpgradeRequired(
                required: "protocol \(LinuxGuestFraming.requiredProtocol)", found: payload
            )
        case .answered:
            return nil
        case .unanswered(let payload):
            return payload
        }
    }

    /// The supervisor carries project ownership. A CAPS frame alone cannot
    /// establish that this boot's control channel is ready to own projects.
    private var supervisorCapabilities: LinuxGuestProjectSupervisorCapabilities?
    private var supervisorNegotiationTask: Task<LinuxGuestProjectSupervisorCapabilities, Error>?

    func ensureSupervisorNegotiated(timeout: TimeInterval) async throws -> LinuxGuestProjectSupervisorCapabilities {
        try Task.checkCancellation()
        guard !closed, !consoleOutputEnded else { throw LinuxGuestSupervisorHandshakeFailure.consoleInterrupted }
        if let supervisorCapabilities { return supervisorCapabilities }
        if let supervisorNegotiationTask {
            let capabilities = try await supervisorNegotiationTask.value
            try Task.checkCancellation()
            return capabilities
        }
        // Allow a startup caller to cancel its own negotiation promptly.
        let probe = Task { try await probeSupervisorCapabilities(timeout: timeout) }
        supervisorNegotiationTask = probe
        defer { supervisorNegotiationTask = nil }
        return try await withTaskCancellationHandler {
            try await probe.value
        } onCancel: {
            probe.cancel()
        }
    }

    private func probeSupervisorCapabilities(timeout: TimeInterval) async throws -> LinuxGuestProjectSupervisorCapabilities {
        let outcome: HelloAttemptOutcome
        do {
            outcome = try await exchangeHello(timeout: timeout)
        } catch LinuxGuestError.consoleUnavailable {
            throw LinuxGuestSupervisorHandshakeFailure.consoleInterrupted
        }
        guard !closed, !consoleOutputEnded else { throw LinuxGuestSupervisorHandshakeFailure.consoleInterrupted }
        switch outcome {
        case .unanswered(let payload):
            throw payload == nil ? LinuxGuestSupervisorHandshakeFailure.noResponse : .incompleteResponse
        case .answered(let exit, let payload, let version):
            guard exit >= 0 else { throw LinuxGuestSupervisorHandshakeFailure.malformedResponse }
            guard exit == 0 else { throw LinuxGuestSupervisorHandshakeFailure.rejected(exit) }
            if let version, version != LinuxGuestProjectSupervisor.requiredProtocol {
                throw LinuxGuestSupervisorHandshakeFailure.protocolMismatch(version)
            }
            guard let payload, let caps = LinuxGuestProjectSupervisor.parseCapabilities(payload) else {
                throw LinuxGuestSupervisorHandshakeFailure.malformedResponse
            }
            negotiatedCapabilities = payload
            negotiated = true
            supervisorCapabilities = caps
            return caps
        }
    }

    private func exchangeHello(timeout: TimeInterval) async throws -> HelloAttemptOutcome {
        let generation = routerGeneration
        guard !closed, !consoleOutputEnded else {
            throw LinuxGuestError.consoleUnavailable("the guest channel is closed")
        }
        try await ensureRouter()
        // The optional bridge advertisement is part of the same handshake:
        // the guest records the actions the host will serve and only then
        // accepts `floe-host archive …` commands. No handler installed means
        // no argument, and the guest fails the command closed.
        let helloArguments = advertisedHostRequestArgument.map { [$0] } ?? []
        // Monotonic deadline: a wall-clock jump must never extend or cut the
        // bounded probe. Every attempt draws its own token so a late answer
        // can never be spliced into a later attempt's parse.
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        var lastSeenCapabilities: String?
        while true {
            // A cancelled caller must not open another attempt: fail with the
            // cancellation before the HELLO write (no token is registered for
            // this iteration yet, so nothing leaks).
            try Task.checkCancellation()
            guard generation == routerGeneration, !closed, !consoleOutputEnded else {
                throw LinuxGuestError.consoleUnavailable("the guest console changed during capability negotiation")
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero { break }
            let window = min(remaining, .seconds(Self.helloRetryInterval))
            let token = "hello-" + UUID().uuidString
            let tokenStream = LinuxGuestTokenStream()
            // A collision here (practically impossible for a fresh UUID) must
            // fail the attempt before anything is written; the active token
            // that owns the collision is never touched or unregistered.
            try registerToken(token, stream: tokenStream)
            let outcome: HelloAttemptOutcome
            do {
                outcome = try await helloAttempt(
                    token: token, stream: tokenStream, arguments: helloArguments, window: window
                )
            } catch {
                unregisterToken(token)
                throw error
            }
            unregisterToken(token)
            try Task.checkCancellation()
            guard generation == routerGeneration, !closed else {
                throw LinuxGuestError.consoleUnavailable("the guest console changed during capability negotiation")
            }
            switch outcome {
            case .unanswered(let capabilities):
                lastSeenCapabilities = capabilities ?? lastSeenCapabilities
            case .answered:
                return outcome
            }
        }
        return .unanswered(capabilities: lastSeenCapabilities)
    }

    /// One bounded HELLO attempt. A silent guest must not hang the probe: the
    /// read races the attempt window and the sleep side wakes the token
    /// stream's waiter, so the await is bounded even when the guest never
    /// answers.
    private func helloAttempt(
        token: String,
        stream: LinuxGuestTokenStream,
        arguments: [String],
        window: Duration
    ) async throws -> HelloAttemptOutcome {
        let deadline = ContinuousClock.now.advanced(by: window)
        let frame = LinuxGuestFraming.controlLine("HELLO", token: token, arguments: arguments)
        let sent = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await self.send([frame]); return true }
            group.addTask { try await ContinuousClock().sleep(until: deadline); return false }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        try Task.checkCancellation()
        guard sent else { return .unanswered(capabilities: nil) }
        var parser = LinuxGuestFraming.ControlParser(token: token)
        while true {
            // A cancelled caller must leave the attempt now, not parse another
            // chunk: the probe is over and every later step would only prolong
            // the cleanup.
            if Task.isCancelled { throw CancellationError() }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero { break }
            guard let chunk = await boundedNext(stream, timeout: remaining) else {
                // The bounded wait can end for three reasons: the caller was
                // cancelled (fail the probe now — the token-local wake already
                // finished the read), the console closed, or the window
                // expired (silent runner, still open).
                if Task.isCancelled { throw CancellationError() }
                if await stream.isFinished() {
                    throw LinuxGuestError.consoleUnavailable(
                        "guest console closed before the runner answered capability negotiation"
                    )
                }
                break
            }
            switch parser.feed(chunk) {
            case .needMore:
                continue
            case .finished(let exit):
                return .answered(
                    exit: exit, capabilities: parser.capabilities,
                    protocolVersion: parser.protocolVersion
                )
            }
        }
        return .unanswered(capabilities: parser.capabilities)
    }

    /// Waits for one console chunk but never longer than `timeout`; the
    /// losing sleep wakes the token stream (a token-local finish that the
    /// caller's unregister makes invisible to the router) so the child task
    /// can never keep the task group alive past the deadline.
    ///
    /// The read side is the stream's cancellation-aware read: when the
    /// CALLER is cancelled, the sleep child returns at once and the group's
    /// own cancellation (plus the recorded token-local wake) completes the
    /// reader too — including when the cancellation landed before the reader
    /// registered — so neither a silent guest nor a lost wake can strand the
    /// group. Cancelling the losing sleep after a read won never finishes or
    /// fails the stream, so the next chunk is still readable.
    private func boundedNext(_ stream: LinuxGuestTokenStream, timeout: Duration) async -> Data? {
        guard timeout > .zero else { return nil }
        return await withTaskGroup(of: Data?.self) { group in
            group.addTask { await stream.nextCancellable() }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    // Cancelled because the read won (or because the caller
                    // was cancelled): leave the token stream open — the
                    // cancellation-aware reader wakes itself.
                    return nil
                }
                // Only the real deadline wakes the waiter; the stream stays
                // open so the caller can tell "silent runner" from "console
                // closed" (the token is unregistered right after).
                await stream.wake()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Marks capability negotiation as already satisfied by an out-of-band
    /// upgrade (the registry ran and verified the runner upgrade on a legacy
    /// serial channel). A subsequent run() skips HELLO but still requires
    /// the recorded protocol to be current.
    func acceptExternalNegotiation(capabilities: String) throws {
        var parser = LinuxGuestFraming.ControlParser(token: "external")
        parser.setCapabilitiesForValidation(capabilities)
        guard (parser.protocolVersion ?? 0) >= LinuxGuestFraming.requiredProtocol else {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: "protocol \(LinuxGuestFraming.requiredProtocol)",
                found: capabilities
            )
        }
        negotiatedCapabilities = capabilities
        negotiated = true
    }

    /// True when the negotiated runner advertised per-process environment
    /// delivery (`env=1`). A legacy serial channel never answers CAPS, so it
    /// stays false and sensitive requests fail closed.
    public var supportsPerProcessEnvironment: Bool {
        !legacySerialMode && LinuxGuestFraming.supportsEnvironmentDelivery(capabilities: negotiatedCapabilities)
    }

    /// Captured by the registry with the SPAWN's session/channel identity.
    /// A reset or legacy transition must never lend a later runner's proof
    /// to a process created by an earlier one.
    var serviceControlGeneration: UInt64 { routerGeneration }

    private func requireServiceTreeProof(generation: UInt64) async throws {
        try Task.checkCancellation()
        guard !closed, !poisoned, routerGeneration == generation else {
            throw LinuxGuestError.consoleUnavailable("the service's original guest channel is no longer available")
        }
        try await ensureNegotiated()
        guard !closed, !poisoned, routerGeneration == generation else {
            throw LinuxGuestError.consoleUnavailable("the service's original guest channel changed during negotiation")
        }
        guard !legacySerialMode,
              LinuxGuestFraming.supportsWholeServiceTree(capabilities: negotiatedCapabilities) else {
            throw LinuxGuestError.runnerUpgradeRequired(required: "serviceTree=cgroup-v1", found: negotiatedCapabilities)
        }
    }

    // MARK: token routing

    /// Reserves one routing token for `stream`.
    ///
    /// A token that is ALREADY ACTIVE fails closed: registering a second
    /// stream under a live token must never replace (or later unregister) the
    /// original, because that would silently reroute the original client's
    /// frames — output, END/FAILED completion and control — to the duplicate
    /// (the PTY-hijack class bug). The check and the mutation are one isolated
    /// step before any `await`, so the refusal cannot race the original's own
    /// release. Callers MUST NOT unregister a token they failed to register:
    /// the throw happens before the reservation exists.
    ///
    /// Internal rather than private: the focused regressions drive this
    /// production routing boundary directly with the real channel.
    func registerToken(_ token: String, stream: LinuxGuestTokenStream) throws {
        guard tokenStreams[token] == nil else {
            throw LinuxGuestError.invalidConfiguration("token \(token) is already active")
        }
        tokenStreams[token] = stream
    }

    func unregisterToken(_ token: String) {
        tokenStreams.removeValue(forKey: token)
    }

    // MARK: serialized console writes

    /// One console writer at a time. The guest's line parser requires every
    /// frame (and every chunked payload group) to reach the console
    /// contiguously; without this gate two concurrent commands could
    /// interleave their frames, and a transport that accepts a prefix would
    /// leave a frame's tail behind another writer's bytes.
    private var sendBusy = false
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireSend() async {
        if !sendBusy {
            sendBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            sendWaiters.append(continuation)
        }
    }

    private func releaseSend() {
        if sendWaiters.isEmpty {
            sendBusy = false
        } else {
            let next = sendWaiters.removeFirst()
            next.resume()
        }
    }

    /// Releases queued writers (channel close): they either observe the
    /// closed transport or fail their exchange, but never wait forever.
    private func failSendWaiters() {
        sendBusy = false
        let waiters = sendWaiters
        sendWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Writes frames as one contiguous group on the console.
    func send(_ frames: [Data]) async throws {
        guard !frames.isEmpty else { return }
        await acquireSend()
        defer { releaseSend() }
        for frame in frames {
            try Task.checkCancellation()
            try await transport.write(Array(frame))
        }
    }

    /// Starting guard: `transport.output()` suspends, so without it two
    /// concurrent callers would each start a router and both iterate the
    /// same AsyncStream, splitting frames between two consumers.
    private var routerStarting = false
    private var consoleOutputEnded = false

    /// Starts the single long-lived console router. Exactly one reader ever
    /// iterates the transport stream; concurrent callers wait for it.
    private func ensureRouter() async throws {
        if consoleReader != nil { return }
        while routerStarting {
            if closed {
                throw LinuxGuestError.consoleUnavailable("the guest channel is closed")
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        if consoleReader != nil { return }
        routerStarting = true
        defer { routerStarting = false }
        let output = await transport.output()
        self.stream = output
        consoleReader = Task { [weak self] in
            guard let self else { return }
            for await chunk in output {
                await self.route(chunk)
            }
            await self.routerDidFinish()
        }
    }

    /// Router-side console chunk handler: splits the byte stream into frames
    /// and delivers each frame to its token's stream. BEGIN/OUT/ERR/END/
    /// FAILED/PID/CAPS payloads are routed by the token inside the frame;
    /// everything else (section payload — including 0x1e bytes and leading
    /// newlines that are legitimate command output) belongs to the current
    /// section owner verbatim. Awaiting each push keeps frame order strict.
    private func route(_ chunk: Data) async {
        routerPending.append(chunk)
        // Frames are `\x1eFLOE-<name> <token>...\x1e`; bytes that are not a
        // validated frame header are section payload for the current owner.
        while true {
            guard let mark = routerPending.firstIndex(of: LinuxGuestFraming.markerByte) else {
                // No marker: everything goes to the section owner.
                let bytes = routerPending
                routerPending.removeAll(keepingCapacity: true)
                await routeSectionBytes(bytes)
                return
            }
            if mark > routerPending.startIndex {
                let prefix = Data(routerPending[routerPending.startIndex..<mark])
                routerPending.removeSubrange(routerPending.startIndex..<mark)
                await routeSectionBytes(prefix)
            }
            switch await extractMarkerFrame() {
            case .incomplete:
                return
            case .notAFrame:
                // The 0x1e at the head is section payload (binary output);
                // route exactly that byte and rescan from the next one.
                let byte = Data([routerPending.removeFirst()])
                await routeSectionBytes(byte)
            case .frame(let name, let token, let arguments):
                await routeMarkerFrame(name, token, arguments)
            }
        }
    }

    /// Token whose output section currently owns unmarked bytes. Kept
    /// router-side so a chunk without any marker still reaches the command
    /// that is printing. This mirrors the runner's single global owner: only
    /// that owner's own END/FAILED releases it (routeMarkerFrame).
    private var sectionOwner: String?

    /// Bounded, secret-free router counters for the focused regressions and
    /// diagnostics. Counts and byte totals only — never payload, tokens or
    /// command text — so they are safe to assert on and to log.
    struct RouterDiagnostics: Equatable {
        /// Payload bytes that arrived while no token owned the section.
        var unownedSectionBytes = 0
        var unownedSectionEvents = 0
        /// Payload bytes for a section owner whose stream is already gone.
        var staleOwnerSectionBytes = 0
        var staleOwnerSectionEvents = 0
        /// END/FAILED from a token that did not own a section someone else
        /// owned. Non-zero is normal (control exchanges, sibling commands);
        /// those frames must never strand live output any more.
        var foreignEndEvents = 0
    }

    private var routerDiagnosticsState = RouterDiagnostics()

    /// Diagnostic/test seam only: routing never reads these counters (the
    /// same contract as `liveTokenCount`).
    var routerDiagnostics: RouterDiagnostics { routerDiagnosticsState }

    private func routeSectionBytes(_ bytes: Data) async {
        guard !bytes.isEmpty else { return }
        guard let owner = sectionOwner else {
            routerDiagnosticsState.unownedSectionBytes += bytes.count
            routerDiagnosticsState.unownedSectionEvents += 1
            return
        }
        guard let stream = tokenStreams[owner] else {
            routerDiagnosticsState.staleOwnerSectionBytes += bytes.count
            routerDiagnosticsState.staleOwnerSectionEvents += 1
            return
        }
        await stream.push(bytes)
    }

    private enum MarkerExtraction {
        /// Not enough bytes to decide; keep routerPending for the next chunk.
        case incomplete
        /// The leading 0x1e does not start a valid frame; it is payload.
        case notAFrame
        case frame(name: String, token: String, arguments: String)
    }

    /// Parses one frame header at the start of routerPending
    /// (`\x1eFLOE-<name> <token>[ args]\x1e`). Only a validated, complete
    /// header is consumed; anything else leaves routerPending untouched so
    /// payload bytes (including 0x1e and leading newlines) are never eaten.
    /// The runner's emit_* functions write no newline after frames, and a
    /// newline that does follow a frame is the command's own output — the
    /// router never strips it.
    private func extractMarkerFrame() async -> MarkerExtraction {
        guard routerPending.first == LinuxGuestFraming.markerByte else { return .notAFrame }
        let afterMark = routerPending.index(after: routerPending.startIndex)
        guard afterMark < routerPending.endIndex else { return .incomplete }
        guard let closing = routerPending[afterMark...].firstIndex(of: LinuxGuestFraming.markerByte) else {
            // No closing yet. Decide only when the buffered text already
            // rules out a FLOE header; otherwise wait for more bytes.
            let text = String(decoding: routerPending[afterMark...], as: UTF8.self)
            let prefix = "FLOE-"
            if prefix.hasPrefix(text) || text.hasPrefix(prefix) {
                if routerPending.count > 4096 {
                    // A "header" this long is noise; treat the 0x1e as
                    // payload instead of buffering forever.
                    return .notAFrame
                }
                return .incomplete
            }
            return .notAFrame
        }
        let body = routerPending[afterMark..<closing]
        guard body.starts(with: Data("FLOE-".utf8)) else { return .notAFrame }
        let text = String(decoding: body.dropFirst(5), as: UTF8.self)
        let parts = text.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[1].isEmpty else { return .notAFrame }
        let name = String(parts[0])
        let token = String(parts[1])
        // Only a real guest frame name with a plausible token is consumed as
        // a frame. Arbitrary `\x1eFLOE-<word> …` bytes in command output are
        // preserved as section payload (the wire-escape note in the header
        // documents the one unavoidable exception: a byte-exact known frame).
        guard (LinuxGuestFraming.guestFrameNames.contains(name)
               || (name == "EVENT" && supervisorEventObserver != nil)),
              LinuxGuestFraming.isValidGuestToken(token) else { return .notAFrame }
        // Consume exactly the frame (opening 0x1e through closing 0x1e).
        routerPending.removeSubrange(routerPending.startIndex...closing)
        return .frame(name: name, token: token, arguments: parts.count > 2 ? String(parts[2]) : "")
    }

    private func routeMarkerFrame(_ name: String, _ token: String, _ arguments: String) async {
        switch name {
        case "OUT", "ERR", "BEGIN":
            sectionOwner = token
            await forwardMarker(name, token: token)
        case "END", "FAILED", "PID", "CAPS":
            if name == "END" || name == "FAILED" {
                // Release the section only when this token owns it — the
                // exact condition the runner applies before it clears its
                // own owner (floe_exec.c section_release). A control exchange
                // ending on its own token, or a sibling command ending, must
                // leave the in-flight owner's bytes routable: the runner does
                // not re-announce them, and dropping them here is how a real
                // foreground command came back exit=0 with empty stdout while
                // an exec.localService supervisor poll (every 2 s) ran.
                if sectionOwner == token {
                    sectionOwner = nil
                } else if sectionOwner != nil {
                    routerDiagnosticsState.foreignEndEvents += 1
                }
                // The guest command is over (reaped or quarantined): its
                // pending host work is no longer wanted.
                cancelHostRequest(token: token)
            }
            await forwardMarker(name, token: token, arguments: arguments)
        case "HOSTREQ":
            // Served off the router: the guest may cancel, keep printing on
            // other tokens, or reboot while the host work is in flight, so
            // the console reader must never wait for the handler.
            receiveHostRequest(token: token, encodedPayload: arguments)
        case "EVENT":
            // Protocol-4 supervisor notice: asynchronous, no BEGIN/END pair
            // and no output section. Delivered only to the installed
            // observer, stamped with the router generation at receipt; it
            // never changes the section owner, so command output bytes that
            // follow it keep routing to their owner.
            supervisorEventObserver?(token + " " + arguments, routerGeneration)
        default:
            break
        }
    }

    // MARK: optional guest → host control requests

    /// Router-side entry for one HOSTREQ frame. Refusals never touch the
    /// filesystem and never block the router; the handler's reply is written
    /// when it completes, if the token is still live, the request identity
    /// still matches and the router generation still matches.
    private func receiveHostRequest(token: String, encodedPayload: String) {
        guard let handler = hostRequestHandler else { return }
        guard runningCommands.contains(token) else { return }
        // One request per live command token. A later HOSTREQ while a request
        // is in flight is refused; after a timeout the token is free again
        // for the retry the guest may send, and the identity below keeps the
        // abandoned handler from touching the new state.
        guard hostRequests[token] == nil else { return }
        guard let payload = LinuxGuestHostRequestCodec.decodePayload(encodedPayload) else {
            // The guest holds a live command token and is waiting: answer
            // with a bounded failure instead of letting it time out.
            sendHostReply(token: token, reply: LinuxGuestHostRequestFailure.reply, generation: routerGeneration)
            return
        }
        hostRequestCounter &+= 1
        let id = hostRequestCounter
        let cancellation = CancellationToken()
        let generation = routerGeneration
        let timeout = limits.hostRequestTimeout
        let work = Task { [weak self] in
            let reply = await handler.handle(
                LinuxGuestHostRequest(token: token, payload: payload), cancellation
            )
            guard let self else { return }
            await self.completeHostRequest(token: token, requestID: id, reply: reply)
        }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.abandonHostRequest(token: token, requestID: id)
        }
        hostRequests[token] = HostRequestState(
            id: id,
            generation: generation,
            cancellation: cancellation,
            work: work,
            watchdog: watchdog
        )
    }

    /// Host-side deadline: the handler did not finish inside the configured
    /// window. Cancel it and fail the guest's command explicitly, so the
    /// guest does not have to wait out its own longer deadline. Only the
    /// request whose identity still matches may do this.
    private func abandonHostRequest(token: String, requestID: UInt64) async {
        guard let state = hostRequests[token], state.id == requestID else { return }
        hostRequests.removeValue(forKey: token)
        state.watchdog?.cancel()
        state.cancellation.cancel()
        state.work?.cancel()
        sendHostReply(
            token: token,
            reply: "status=error code=host-timeout detail=the host did not finish the request in time",
            generation: state.generation
        )
    }

    /// The handler returned. A completion for a request that was already
    /// abandoned (timeout), cancelled (END/interrupt/reboot) or superseded
    /// must not write a second reply or remove the newer request's state.
    private func completeHostRequest(token: String, requestID: UInt64, reply: String) async {
        guard let state = hostRequests[token], state.id == requestID else { return }
        hostRequests.removeValue(forKey: token)
        state.watchdog?.cancel()
        sendHostReply(token: token, reply: reply, generation: state.generation)
    }

    /// Writes one bounded HOSTREPLY for a live command token. Dropped when
    /// the channel is closed, the command token is gone, or the router
    /// generation changed (the guest rebooted, so the reply belongs to an
    /// earlier boot's token). The checks are repeated inside the send task
    /// and again after the writer slot is acquired, because the actor can
    /// suspend between scheduling the write and actually writing.
    private func sendHostReply(token: String, reply: String, generation: UInt64) {
        guard generation == routerGeneration, !closed, runningCommands.contains(token) else { return }
        let frame = LinuxGuestHostRequestCodec.replyFrame(
            token: token, reply: LinuxGuestHostRequestCodec.boundedReply(reply)
        )
        Task { [weak self] in
            await self?.deliverHostReply(frame, token: token, generation: generation)
        }
    }

    private func deliverHostReply(_ frame: Data, token: String, generation: UInt64) async {
        guard generation == routerGeneration, !closed, runningCommands.contains(token) else { return }
        await acquireSend()
        defer { releaseSend() }
        // Re-check after the suspension: a router reset, close or END may
        // have landed while this task waited for the console writer.
        guard generation == routerGeneration, !closed, runningCommands.contains(token) else { return }
        try? await transport.write(Array(frame))
    }

    /// Cancels pending host work for one token (guest command END/FAILED or a
    /// targeted interrupt). Idempotent; tokens without host work are ignored.
    private func cancelHostRequest(token: String) {
        guard let state = hostRequests.removeValue(forKey: token) else { return }
        state.watchdog?.cancel()
        state.cancellation.cancel()
        state.work?.cancel()
    }

    private func cancelAllHostRequests() {
        let states = hostRequests
        hostRequests.removeAll()
        for (_, state) in states {
            state.watchdog?.cancel()
            state.cancellation.cancel()
            state.work?.cancel()
        }
    }

    private func forwardMarker(_ name: String, token: String, arguments: String = "") async {
        guard let stream = tokenStreams[token] else { return }
        var frame = LinuxGuestFraming.marker(name, token: token)
        if !arguments.isEmpty {
            frame.removeLast() // drop closing 0x1e
            frame.append(Data(" \(arguments)\u{1e}".utf8))
        }
        // Control frames (including END/FAILED) are exempt from the stream's
        // payload drop policy: they carry completion, never bulk output.
        await stream.pushControl(frame)
    }

    private func routerDidFinish() async {
        consoleOutputEnded = true
        let streams = tokenStreams
        tokenStreams.removeAll()
        for (_, stream) in streams {
            await stream.finish()
        }
    }

    // MARK: commands

    /// Legacy bounded EXEC entry. Semantics are UNCHANGED: `timeout` receives
    /// the historical documented clamp (nil → `defaultCommandTimeout`, max
    /// `maxCommandTimeout`), so the internal control/preparation callers keep
    /// their exact budgets. New callers state a `ShellExecutionDeadline`.
    public func run(
        argv: [String],
        workingDirectory: String? = nil,
        standardInput: String? = nil,
        timeout: TimeInterval? = nil,
        maxOutputBytes: Int? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxCommandResult {
        try await run(
            argv: argv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            deadline: .seconds(limits.clampedTimeout(timeout)),
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    /// EXEC under an explicit execution deadline. `.unlimited` arms NO host
    /// watchdog: the command runs until it exits or the cancellation path
    /// below drains it. The pinned guest runner's EXEC payload carries no
    /// duration field, so nothing changes on the wire and the guest's own
    /// cancel-grace/abandon deadlines are preserved. The startup watchdog,
    /// interrupt-recovery window, framing and every safety budget below stay
    /// exactly as before — only the execution-deadline timer is conditional.
    public func run(
        argv: [String],
        workingDirectory: String? = nil,
        standardInput: String? = nil,
        deadline: ShellExecutionDeadline,
        maxOutputBytes: Int? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxCommandResult {
        // The shell backend scopes a ticket around the ordinary
        // LinuxCommandRunning call (service → registry → here). A backend
        // that never reaches this channel leaves it unconsumed, and the
        // shell backend fails instead of running without the secrets.
        let sensitive = SensitiveProcessEnvironmentCarrier.pending?.consume()
        return try await runInternal(
            argv: argv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            sensitiveEnvironment: sensitive,
            deadline: deadline,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    /// Native-only EXEC entry for one target child's environment. Callers
    /// must have resolved an authorized scoped secret handle; this is not a
    /// model tool surface and the values are never part of a command string.
    public func run(
        argv: [String],
        workingDirectory: String? = nil,
        standardInput: String? = nil,
        sensitiveEnvironment: SensitiveProcessEnvironment,
        deadline: ShellExecutionDeadline,
        maxOutputBytes: Int? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxCommandResult {
        try await runInternal(
            argv: argv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            sensitiveEnvironment: sensitiveEnvironment,
            deadline: deadline,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    private func runInternal(
        argv: [String],
        workingDirectory: String?,
        standardInput: String?,
        sensitiveEnvironment: SensitiveProcessEnvironment?,
        deadline: ShellExecutionDeadline,
        maxOutputBytes: Int?,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        let sensitive = (sensitiveEnvironment?.isEmpty == false) ? sensitiveEnvironment : nil
        let breadcrumbID = UUID()
        var breadcrumbCompleted = false
        ExecutionBreadcrumbs.shared.record(.shell, .began, id: breadcrumbID)
        defer {
            if !breadcrumbCompleted { ExecutionBreadcrumbs.shared.record(.shell, .failed, id: breadcrumbID) }
        }
        guard !argv.isEmpty else {
            throw LinuxGuestError.invalidConfiguration("argv must not be empty")
        }
        guard argv.allSatisfy({ !$0.contains("\u{0}") }) else {
            throw LinuxGuestError.invalidConfiguration("argv must not contain NUL bytes")
        }
        guard !poisoned else {
            throw LinuxGuestError.consoleUnavailable("the guest channel was poisoned by an earlier command whose outcome is unknown; this guest session was torn down and the next command automatically cold-starts a fresh guest with the last successful configuration")
        }
        guard !closed else {
            throw LinuxGuestError.consoleUnavailable("the guest channel is closed")
        }
        if legacySerialMode {
            // One in-flight exchange at a time; the legacy runner cannot
            // route concurrent tokens.
            guard runningCommands.isEmpty, sessions.isEmpty else {
                throw LinuxGuestError.invalidConfiguration("the guest runner is busy (legacy serial channel)")
            }
        } else {
            guard runningCommands.count < limits.maxConcurrentCommands else {
                throw LinuxGuestError.invalidConfiguration("too many guest commands in flight (max \(limits.maxConcurrentCommands))")
            }
        }
        try await ensureNegotiated()
        ExecutionBreadcrumbs.shared.record(.shell, .negotiated, id: breadcrumbID)
        if sensitive != nil {
            guard LinuxGuestFraming.supportsEnvironmentDelivery(capabilities: negotiatedCapabilities) else {
                throw LinuxGuestError.perProcessEnvironmentUnsupported(
                    found: legacySerialMode ? nil : negotiatedCapabilities
                )
            }
        }

        let token = breadcrumbID.uuidString
        let tokenStream = LinuxGuestTokenStream()
        // Duplicate reservation fails closed (throws) BEFORE the defer below
        // is installed, so a failed registration can never unregister the
        // active token it collided with.
        try registerToken(token, stream: tokenStream)
        runningCommands.insert(token)
        trace(.admitted, token: token, note: "queued on the guest channel")
        defer {
            unregisterToken(token)
            runningCommands.remove(token)
            pendingInterrupts.removeValue(forKey: token)
        }

        let effectiveDeadline = limits.executionDeadline(deadline)
        let effectiveLimit = limits.clampedOutputBytes(maxOutputBytes)
        // Command and stdin travel in one reassembled envelope but answer to
        // different budgets: the command portion is protocol-safety bounded
        // (large script bodies are staged by the shell backend before this
        // point), while the full envelope is capped by the guest runner's
        // fixed MAX_PAYLOAD reassembly ceiling. An oversized stdin must never
        // be reported as an oversized command.
        let launchArgv = LinuxGuestProcessEnvironment.preparedArgv(
            argv, excludingTemporaryNames: Set(sensitive?.names ?? []))
        let commandBytes = LinuxGuestFraming.payload(
            of: launchArgv,
            workingDirectory: workingDirectory,
            standardInput: nil
        ).count
        guard commandBytes <= limits.maxCommandBytes else {
            throw LinuxGuestError.invalidConfiguration(
                "command and working directory exceed the \(limits.maxCommandBytes)-byte guest command envelope; the shell backend stages oversized script bodies"
            )
        }
        if let sensitive {
            // The environment has its own bound: it is not command text and
            // must not be blamed on (or hidden by) the script-size policy.
            let environmentBytes = sensitive.wireByteCount
            guard environmentBytes <= limits.maxSensitiveEnvironmentBytes else {
                throw LinuxGuestError.invalidConfiguration(
                    "sensitive environment payload is \(environmentBytes) bytes; the limit is \(limits.maxSensitiveEnvironmentBytes) bytes"
                )
            }
        }
        let payload = LinuxGuestFraming.payload(
            of: launchArgv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            environmentEntries: sensitive?.wireEntries
        )
        guard payload.count <= limits.maxEnvelopeBytes else {
            throw LinuxGuestError.invalidConfiguration(
                "stdin plus framing exceeds the \(limits.maxEnvelopeBytes)-byte guest envelope (command portion \(commandBytes) bytes); the guest runner never reassembles more than this per command"
            )
        }

        // Interrupt bookkeeping: deadline/cancellation tasks record the
        // pending error and signal the guest; the token stays registered and
        // the caller keeps consuming until END (reaped) or FAILED (poison).
        // A bounded stop-recovery window after the signal covers a guest
        // that answers neither. Under the default-unlimited policy the
        // deadline watchdog exists ONLY for a real finite deadline; with
        // `.unlimited` no host timer is armed and the cancellation task
        // below is the only stop path (real cancellation still drains the
        // guest process group before cleanup and terminal state).
        let timeoutTask: Task<Void, Never>?
        switch effectiveDeadline {
        case .seconds(let seconds):
            timeoutTask = Task {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                await self.requestInterrupt(
                    token: token,
                    error: LinuxGuestError.timedOut(seconds: seconds)
                )
            }
        case .unlimited:
            timeoutTask = nil
        }
        defer { timeoutTask?.cancel() }

        let cancellationTask: Task<Void, Never>?
        if let cancellation {
            cancellationTask = Task {
                while !Task.isCancelled {
                    if cancellation.isCancelled {
                        await self.requestInterrupt(token: token, error: FloeError.cancelled)
                        return
                    }
                    do { try await Task.sleep(for: .milliseconds(100)) }
                    catch { return }
                }
            }
        } else {
            cancellationTask = nil
        }
        defer { cancellationTask?.cancel() }

        let recoveryTask = Task {
            // Watch the interrupt state; once one is pending, give the guest
            // a bounded window to reap+answer before declaring the command
            // unrecoverable (quarantine state: poison the channel so the
            // owner resets the guest, and fail this caller honestly). The
            // window covers the guest's own TERM grace + hard deadline with
            // margin for console latency.
            var signaled = false
            while !Task.isCancelled {
                // The Task inherits this actor's isolation, so the lookup is
                // a synchronous actor-local read.
                if self.pendingInterruptError(token: token) != nil {
                    signaled = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard signaled else { return }
            try? await Task.sleep(for: .seconds(self.interruptRecoveryWindow))
            guard !Task.isCancelled else { return }
            await self.failUnresponsiveToken(token)
        }
        defer { recoveryTask.cancel() }

        // Startup watchdog: the token must produce its first frame (BEGIN,
        // FAILED or a fork-failure END) promptly; silence here means the
        // guest never started the command at all, which the interrupt path
        // cannot confirm either.
        let startupWatchdog = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            await self.failSilentStartup(token)
        }

        defer { startupWatchdog.cancel() }

        ExecutionBreadcrumbs.shared.record(.shell, .sending, id: breadcrumbID)
        try await send(LinuxGuestFraming.payloadFrames(
            name: sensitive == nil ? "EXEC" : "EXECENV",
            token: token,
            payload: payload
        ))
        trace(.sent, token: token)

        ExecutionBreadcrumbs.shared.record(.shell, .awaitingReply, id: breadcrumbID)
        var parser = LinuxGuestFraming.Parser(token: token, maxOutputBytes: effectiveLimit)
        var sawFirstFrame = false
        while true {
            guard let chunk = await tokenStream.next() else {
                startupWatchdog.cancel()
                trace(.guestExited, token: token, note: "token stream finished before completion")
                // Router finished or the recovery path failed the token.
                if let failure = await tokenStream.takeFailure() {
                    throw failure
                }
                if let interruptError = pendingInterrupts[token] {
                    // Console died after we asked for an interrupt: the
                    // process state is unknown — quarantine, not "stopped".
                    poisoned = true
                    trace(.poisoned, token: token, note: "console closed with an interrupt pending")
                    throw LinuxGuestError.consoleUnavailable(
                        "guest console closed while an interrupt was pending (\(interruptError.localizedDescription)); the guest state is unknown. This guest session was torn down and its channel poisoned: the next command automatically cold-starts a fresh guest with the last successful configuration."
                    )
                }
                throw LinuxGuestError.consoleUnavailable("guest console closed before the command reported completion; this guest session was torn down and the next command automatically cold-starts a fresh guest with the last successful configuration")
            }
            startupWatchdog.cancel()
            if !sawFirstFrame {
                sawFirstFrame = true
                trace(.guestAccepted, token: token, note: "guest emitted the first frame")
            }
            switch parser.feed(chunk) {
            case .needMore:
                continue
            case .finished(let exitCode):
                if let interruptError = pendingInterrupts[token] {
                    // The guest really reaped the process group; only now is
                    // the timeout/cancellation allowed to surface.
                    trace(.stopConfirmed, token: token, note: "guest reaped the interrupted command")
                    if let linuxError = interruptError as? LinuxGuestError,
                       case .timedOut(let seconds) = linuxError,
                       !parser.stdout.isEmpty || !parser.stderr.isEmpty || parser.truncated {
                        throw LinuxGuestCommandTimeout(seconds: seconds,
                            partialStdout: parser.stdoutText, partialStderr: parser.stderrText,
                            outputTruncated: parser.truncated)
                    }
                    // Keep existing cancellation and no-output timeout types.
                    throw interruptError
                }
                breadcrumbCompleted = true
                trace(.completed, token: token, note: "exit=\(exitCode)")
                ExecutionBreadcrumbs.shared.record(.shell, .completed, id: breadcrumbID, code: exitCode)
                return LinuxCommandResult(
                    stdout: parser.stdoutText,
                    stderr: parser.stderrText,
                    exitCode: exitCode
                )
            case .failed(let reason):
                poisoned = true
                trace(.poisoned, token: token, note: "framing failure")
                throw LinuxGuestError.consoleUnavailable(reason)
            }
        }
    }

    // MARK: background services (exec.localService)

    private struct ControlOutcome {
        var pid: Int32?
        var exit: Int32
        var text: String
    }

    /// Starts one detached guest service (`FLOE-SPAWN`): the runner forks a
    /// process group, appends its stdout/stderr to `logPath` (a guest path in
    /// the environment share) and reports the pid without waiting for it. The
    /// channel is free for the next exchange as soon as the pid arrives;
    /// control exchanges never wait for commands/sessions.
    public func spawnService(
        argv: [String],
        workingDirectory: String? = nil,
        logPath: String,
        timeout: TimeInterval? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> Int32 {
        guard !argv.isEmpty else {
            throw LinuxGuestError.invalidConfiguration("service argv must not be empty")
        }
        guard argv.allSatisfy({ !$0.contains("\u{0}") }), !logPath.contains("\u{0}") else {
            throw LinuxGuestError.invalidConfiguration("service argv and log path must not contain NUL bytes")
        }
        let payload = LinuxGuestFraming.servicePayload(of: LinuxGuestProcessEnvironment.preparedArgv(argv), workingDirectory: workingDirectory, logPath: logPath)
        guard payload.count <= limits.maxCommandBytes else {
            throw LinuxGuestError.invalidConfiguration(
                "service start command exceeds the \(limits.maxCommandBytes)-byte guest command envelope; start a short launcher that runs a script file already present in the workspace"
            )
        }
        // Refuse before dispatch: an old runner must not create a service
        // whose whole-tree termination this App can never confirm.
        do {
            try await requireServiceTreeProof(generation: routerGeneration)
        } catch LinuxGuestError.runnerUpgradeRequired(_, _) {
            throw LinuxGuestLocalServiceCapabilityError.wholeTreeUnavailable
        }
        let outcome = try await performControl(
            name: "SPAWN",
            payload: payload,
            timeout: limits.clampedTimeout(timeout ?? limits.defaultCommandTimeout),
            cancellation: cancellation
        )
        guard outcome.exit == 0, let pid = outcome.pid, pid > 0 else {
            let detail = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LinuxGuestError.startFailed(
                detail.isEmpty ? "the guest did not report a service pid (exit \(outcome.exit))" : detail
            )
        }
        return pid
    }

    /// Requests termination of one owned PID. True is acceptance only, never
    /// proof that its descendants ended; use killServiceAndJoin for release.
    /// False is the runner's unknown-slot reply, also not a terminal proof on
    /// its own.
    public func killService(
        pid: Int32,
        timeout: TimeInterval? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> Bool {
        guard pid > 0 else {
            throw LinuxGuestError.invalidConfiguration("service pid must be positive")
        }
        let outcome = try await performControl(
            name: "KILL",
            arguments: [String(pid)],
            timeout: limits.clampedTimeout(timeout ?? 10),
            cancellation: cancellation
        )
        switch outcome.exit {
        case 0: return true
        case 3: return false
        default:
            let detail = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LinuxGuestError.startFailed(detail.isEmpty ? "guest rejected KILL \(pid) (exit \(outcome.exit))" : detail)
        }
    }

    /// True while the pid is alive in the guest. The runner only answers for
    /// pids it spawned, so a recycled host pid can never be mistaken for a
    /// Floe service.
    public func serviceAlive(
        pid: Int32,
        timeout: TimeInterval? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> Bool {
        guard pid > 0 else {
            throw LinuxGuestError.invalidConfiguration("service pid must be positive")
        }
        let outcome = try await performControl(
            name: "ALIVE",
            arguments: [String(pid)],
            timeout: limits.clampedTimeout(timeout ?? 10),
            cancellation: cancellation
        )
        switch outcome.exit {
        case 0: return true
        case 3: return false
        default:
            let detail = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw LinuxGuestError.startFailed(detail.isEmpty ? "guest rejected ALIVE \(pid) (exit \(outcome.exit))" : detail)
        }
    }

    /// Same owned SPAWN tree, not merely its leader. Old/unknown runner
    /// capabilities fail closed instead of interpreting their ALIVE 3 as a
    /// whole-tree terminal receipt.
    func serviceTreeAlive(pid: Int32, generation: UInt64, timeout: TimeInterval) async throws -> Bool {
        try await requireServiceTreeProof(generation: generation)
        let alive = try await serviceAlive(pid: pid, timeout: timeout)
        try await requireServiceTreeProof(generation: generation)
        return alive
    }

    /// KILL 0 is only acceptance; even KILL 3 needs the same runner's ALIVE
    /// terminal proof. Cancellation, timeout and failed queries throw without
    /// releasing the caller's process, forward or authentication ownership.
    func killServiceAndJoin(pid: Int32, generation: UInt64, timeout: TimeInterval) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(limits.clampedTimeout(timeout)))
        func remaining() throws -> TimeInterval {
            try Task.checkCancellation()
            let duration = clock.now.duration(to: deadline).components
            let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            guard seconds > 0 else {
                throw LinuxGuestError.consoleUnavailable("the owned guest service tree has not confirmed termination; retry stop")
            }
            return seconds
        }
        try await requireServiceTreeProof(generation: generation)
        _ = try await killService(pid: pid, timeout: try remaining())
        try await requireServiceTreeProof(generation: generation)
        while true {
            if try await !serviceTreeAlive(pid: pid, generation: generation, timeout: remaining()) {
                return true
            }
            let pause = min(0.05, try remaining())
            try await Task.sleep(for: .seconds(pause))
        }
    }

    /// One control exchange (`SPAWN`/`KILL`/`ALIVE`) on its own token. The
    /// control channel is prioritized: it never queues behind command output
    /// because it consumes only its own token's stream.
    private func performControl(
        name: String,
        arguments: [String] = [],
        payload: Data? = nil,
        timeout: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> ControlOutcome {
        let breadcrumbID = UUID()
        let operation: ExecutionBreadcrumbs.Operation? = name == "SPAWN" ? .serviceStart : (name == "KILL" ? .serviceStop : nil)
        var completed = false
        if let operation { ExecutionBreadcrumbs.shared.record(operation, .began, id: breadcrumbID) }
        defer {
            if let operation, !completed { ExecutionBreadcrumbs.shared.record(operation, .failed, id: breadcrumbID) }
        }
        guard !poisoned else {
            throw LinuxGuestError.consoleUnavailable("the guest channel was poisoned by an earlier command whose outcome is unknown; this guest session was torn down and the next command automatically cold-starts a fresh guest with the last successful configuration")
        }
        guard !closed else {
            throw LinuxGuestError.consoleUnavailable("the guest channel is closed")
        }
        try await ensureNegotiated()
        let token = "ctl-" + UUID().uuidString
        let tokenStream = LinuxGuestTokenStream()
        // Same fail-closed contract as run(): the throw lands before the
        // unregister defer, so a refused duplicate never releases the
        // original client's token.
        try registerToken(token, stream: tokenStream)
        defer { unregisterToken(token) }

        let frames = payload.map {
            LinuxGuestFraming.payloadFrames(name: name, token: token, payload: $0, allowInline: false)
        } ?? [LinuxGuestFraming.controlLine(name, token: token, arguments: arguments)]

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self.failToken(token, error: LinuxGuestError.timedOut(seconds: timeout), interrupt: false)
        }
        defer { timeoutTask.cancel() }

        let cancellationTask = Task {
            while !Task.isCancelled {
                if cancellation?.isCancelled == true {
                    await self.failToken(token, error: FloeError.cancelled, interrupt: false)
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { cancellationTask.cancel() }

        if let operation { ExecutionBreadcrumbs.shared.record(operation, .sending, id: breadcrumbID) }
        try await send(frames)
        if let operation { ExecutionBreadcrumbs.shared.record(operation, .awaitingReply, id: breadcrumbID) }

        var parser = LinuxGuestFraming.ControlParser(token: token)
        while true {
            guard let chunk = await tokenStream.next() else {
                if let failure = await tokenStream.takeFailure() {
                    throw failure
                }
                throw LinuxGuestError.consoleUnavailable("guest console closed before the \(name) exchange completed")
            }
            switch parser.feed(chunk) {
            case .needMore:
                continue
            case .finished(let exit):
                completed = true
                if let operation { ExecutionBreadcrumbs.shared.record(operation, .completed, id: breadcrumbID, code: exit) }
                return ControlOutcome(pid: parser.pid, exit: exit, text: parser.textString)
            }
        }
    }

    // MARK: interactive sessions

    /// Opens an interactive PTY session in the guest. Multiple sessions run
    /// concurrently (bounded by limits.maxConcurrentSessions); the returned
    /// handle streams raw terminal bytes for its own token only.
    public func openSession(
        sessionID: String,
        argv: [String],
        workingDirectory: String?,
        columns: Int,
        rows: Int
    ) async throws -> LinuxGuestInteractiveSession {
        let sensitive = SensitiveProcessEnvironmentCarrier.pending?.consume()
        return try await openSessionInternal(
            sessionID: sessionID,
            argv: argv,
            workingDirectory: workingDirectory,
            sensitiveEnvironment: sensitive,
            columns: columns,
            rows: rows
        )
    }

    /// Native-only PTY entry with a per-process environment. The opened
    /// shell and everything it spawns sees the values in its own envp; the
    /// values are never part of the OPEN command string.
    public func openSession(
        sessionID: String,
        argv: [String],
        workingDirectory: String?,
        sensitiveEnvironment: SensitiveProcessEnvironment,
        columns: Int,
        rows: Int
    ) async throws -> LinuxGuestInteractiveSession {
        try await openSessionInternal(
            sessionID: sessionID,
            argv: argv,
            workingDirectory: workingDirectory,
            sensitiveEnvironment: sensitiveEnvironment,
            columns: columns,
            rows: rows
        )
    }

    private func openSessionInternal(
        sessionID: String,
        argv: [String],
        workingDirectory: String?,
        sensitiveEnvironment: SensitiveProcessEnvironment?,
        columns: Int,
        rows: Int
    ) async throws -> LinuxGuestInteractiveSession {
        let sensitive = (sensitiveEnvironment?.isEmpty == false) ? sensitiveEnvironment : nil
        guard !argv.isEmpty else {
            throw LinuxGuestError.invalidConfiguration("session argv must not be empty")
        }
        guard !poisoned else {
            throw LinuxGuestError.consoleUnavailable("the guest channel was poisoned by an earlier command whose outcome is unknown; this guest session was torn down and the next command automatically cold-starts a fresh guest with the last successful configuration")
        }
        guard !closed else {
            throw LinuxGuestError.consoleUnavailable("the guest channel is closed")
        }
        guard sessions[sessionID] == nil else {
            throw LinuxGuestError.invalidConfiguration("session \(sessionID) already exists")
        }
        guard sessions.count < limits.maxConcurrentSessions else {
            throw LinuxGuestError.invalidConfiguration("too many guest sessions in flight (max \(limits.maxConcurrentSessions))")
        }
        try await ensureNegotiated()
        if sensitive != nil {
            guard LinuxGuestFraming.supportsEnvironmentDelivery(capabilities: negotiatedCapabilities) else {
                throw LinuxGuestError.perProcessEnvironmentUnsupported(
                    found: legacySerialMode ? nil : negotiatedCapabilities
                )
            }
        }

        let launchArgv = LinuxGuestProcessEnvironment.preparedArgv(
            argv, excludingTemporaryNames: Set(sensitive?.names ?? []))
        let payload = LinuxGuestFraming.sessionPayload(
            argv: launchArgv,
            workingDirectory: workingDirectory,
            columns: columns,
            rows: rows,
            environmentEntries: sensitive?.wireEntries
        )
        // A session envelope above the command bound would be refused by the
        // guest assembler without ever producing a BEGIN: the host must fail
        // closed here instead of leaving a session that only times out.
        // Interactive input itself is unbounded per line through
        // shell.exchange; only the start command travels in OPEN. The
        // sensitive environment is a separate bounded field, never counted
        // as command text.
        let commandPayload = LinuxGuestFraming.sessionPayload(
            argv: launchArgv,
            workingDirectory: workingDirectory,
            columns: columns,
            rows: rows
        )
        guard commandPayload.count <= limits.maxCommandBytes else {
            throw LinuxGuestError.invalidConfiguration(
                "session start command exceeds the \(limits.maxCommandBytes)-byte guest command envelope; open the session with a short command and continue with shell.exchange input, or run the long script body through exec.shell, which stages it as a script file"
            )
        }
        if let sensitive {
            let environmentBytes = sensitive.wireByteCount
            guard environmentBytes <= limits.maxSensitiveEnvironmentBytes else {
                throw LinuxGuestError.invalidConfiguration(
                    "sensitive environment payload is \(environmentBytes) bytes; the limit is \(limits.maxSensitiveEnvironmentBytes) bytes"
                )
            }
        }
        guard payload.count <= limits.maxEnvelopeBytes else {
            throw LinuxGuestError.invalidConfiguration(
                "session start command plus the sensitive environment exceeds the \(limits.maxEnvelopeBytes)-byte guest envelope"
            )
        }

        let session = LinuxGuestInteractiveSession(id: sessionID) { [weak self] frame in
            guard let self else {
                throw LinuxGuestError.consoleUnavailable("the guest channel was released")
            }
            try await self.send([frame])
        }
        let tokenStream = LinuxGuestTokenStream()
        // A duplicate session id/token is refused before the handle is
        // published and before the send-error cleanup below could run: the
        // throw leaves the original owner's session and token untouched.
        try registerToken(sessionID, stream: tokenStream)
        sessions[sessionID] = session

        do {
            try await send(LinuxGuestFraming.payloadHeader(
                sensitive == nil ? "OPEN" : "OPENENV",
                token: sessionID,
                payload: payload
            ))
        } catch {
            unregisterToken(sessionID)
            sessions.removeValue(forKey: sessionID)
            throw error
        }
        Task { await self.pumpSession(session, stream: tokenStream) }
        return session
    }

    /// Reads the session's token stream until the session ends. Detached so
    /// `openSession` returns the live handle immediately.
    private func pumpSession(_ session: LinuxGuestInteractiveSession, stream: LinuxGuestTokenStream) async {
        var parser = LinuxGuestFraming.SessionParser(sessionID: session.id)
        while true {
            guard let chunk = await stream.next() else {
                // Guest stopped or token failed: finish the session instead
                // of hanging.
                await session.finish(exit: -1)
                endSession(session.id)
                return
            }
            switch parser.feed(chunk) {
            case .needMore:
                continue
            case .output(let data):
                await session.deliver(data)
            case .outputAndFinished(let data, let exit):
                await session.deliver(data)
                await session.finish(exit: exit)
                endSession(session.id)
                return
            case .finished(let exit):
                await session.finish(exit: exit)
                endSession(session.id)
                return
            case .failed(let reason):
                await session.fail(reason)
                poisoned = true
                endSession(session.id)
                return
            }
        }
    }

    private func endSession(_ sessionID: String) {
        unregisterToken(sessionID)
        sessions.removeValue(forKey: sessionID)
    }

    // MARK: runner-upgrade mode switch (single console reader)

    /// Switches this channel into legacy (pre-protocol-3) serial mode for the
    /// in-guest runner upgrade. The console reader is deliberately NOT
    /// stopped: cancelling a for-await reader finishes the transport's
    /// AsyncStream permanently, so a replacement channel would read nothing.
    /// Instead the one router stays alive and only the exchange policy
    /// changes: no HELLO negotiation, one exchange at a time.
    ///
    /// Only legal while idle: the upgrade must not race concurrent work.
    func enterLegacySerialMode() throws {
        guard !closed else {
            throw LinuxGuestError.consoleUnavailable("the guest channel is closed")
        }
        guard runningCommands.isEmpty, sessions.isEmpty else {
            throw LinuxGuestError.invalidConfiguration(
                "the guest channel must be idle before the legacy runner upgrade"
            )
        }
        legacySerialMode = true
        negotiated = false
        negotiatedCapabilities = nil
        supervisorCapabilities = nil
    }

    /// Returns to protocol-3 mode after the guest rebooted into the new
    /// runner. The next run()/probe sends HELLO again on the same reader.
    func leaveLegacySerialMode() {
        legacySerialMode = false
        negotiated = false
    }

    /// Drops router protocol state at a reboot boundary: buffered partial
    /// frames, the current section owner and every token stream from the old
    /// boot are stale and must not leak into the new runner's tokens. The
    /// console reader and transport are untouched.
    func resetRouterState() async {
        routerPending.removeAll(keepingCapacity: false)
        sectionOwner = nil
        routerDiagnosticsState = RouterDiagnostics()
        negotiatedCapabilities = nil
        negotiated = false
        supervisorCapabilities = nil
        // Reboot boundary: host work captured before the reset belongs to the
        // old boot's tokens and its reply must never be written into the new
        // runner's console. The generation bump makes a completion that is
        // already in flight drop instead of sending.
        routerGeneration &+= 1
        cancelAllHostRequests()
        let streams = tokenStreams
        tokenStreams.removeAll()
        for (_, tokenStream) in streams {
            await tokenStream.finish()
        }
        runningCommands.removeAll()
        pendingInterrupts.removeAll()
    }

    /// Last-resort legacy interrupt: sends the raw 0x03 byte, which the guest
    /// treats as interrupt-all. Prefer targeted cancellation via the
    /// CancellationToken passed to run(...).
    public func interrupt() async {
        try? await send([Data([0x03])])
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        routerGeneration &+= 1
        cancelAllHostRequests()
        supervisorEventObserver = nil
        failSendWaiters()
        consoleReader?.cancel()
        consoleReader = nil
        stream = nil
        let openSessions = sessions
        sessions.removeAll()
        for (_, session) in openSessions {
            await session.close()
        }
        let streams = tokenStreams
        tokenStreams.removeAll()
        for (_, tokenStream) in streams {
            await tokenStream.finish()
        }
        await transport.close()
    }

    /// Fails one control token from a timeout/cancellation task. Control
    /// exchanges (KILL/ALIVE/SPAWN) own no long-lived process group, so the
    /// token is failed immediately; command tokens instead go through
    /// requestInterrupt so the guest's reap proof is observed first.
    private func failToken(_ token: String, error: any Error & Sendable, interrupt: Bool) async {
        guard let stream = tokenStreams[token] else { return }
        if interrupt {
            try? await send([LinuxGuestFraming.sessionSignalLine(
                sessionID: token, signal: "INT", rows: nil, columns: nil
            )])
        }
        await stream.fail(error)
    }

    /// Records an interrupt for a command token and signals the guest. The
    /// caller keeps consuming until END (reaped → the recorded error
    /// surfaces) or FAILED (quarantine → poison). Idempotent.
    private func requestInterrupt(token: String, error: any Error & Sendable) async {
        guard runningCommands.contains(token), pendingInterrupts[token] == nil else { return }
        pendingInterrupts[token] = error
        if let id = UUID(uuidString: token) { ExecutionBreadcrumbs.shared.record(.shell, .interruptRequested, id: id) }
        trace(.cancelRequested, token: token, note: "interrupt signaled to the guest")
        // A command waiting on host work cannot finish it after an interrupt:
        // cancel the handler now so it stops touching the share instead of
        // running to completion for a reply nobody will read.
        cancelHostRequest(token: token)
        try? await send([LinuxGuestFraming.sessionSignalLine(
            sessionID: token, signal: "INT", rows: nil, columns: nil
        )])
    }

    private func pendingInterruptError(token: String) -> (any Error & Sendable)? {
        pendingInterrupts[token]
    }

    /// Recovery path: the guest neither reaped (END) nor quarantined
    /// (FAILED) the interrupted command within the bounded window. The
    /// process state is unknown, so the channel is poisoned (the owner tears
    /// the guest session down and the next command cold-starts a fresh guest
    /// from the last successful configuration) and the caller fails with a
    /// quarantine error — never a "stopped" claim.
    private func failUnresponsiveToken(_ token: String) async {
        guard pendingInterrupts[token] != nil, let stream = tokenStreams[token] else { return }
        poisoned = true
        trace(.poisoned, token: token, note: "interrupt not confirmed within the stop-recovery window; outcome unknown")
        cancelHostRequest(token: token)
        await stream.fail(LinuxGuestError.consoleUnavailable(Self.unresponsiveTokenMessage))
    }

    /// Startup watchdog path: the guest never emitted a single frame for a
    /// command that was fully written. The process state is unknown (the
    /// EXEC may or may not have started), so this poisons the channel: the
    /// owner tears the session down and the next command cold-starts a fresh
    /// guest with the last successful configuration.
    private func failSilentStartup(_ token: String) async {
        guard runningCommands.contains(token), let stream = tokenStreams[token] else { return }
        poisoned = true
        trace(.poisoned, token: token, note: "no guest frame within 30s of a fully written command; outcome unknown")
        cancelHostRequest(token: token)
        await stream.fail(LinuxGuestError.consoleUnavailable(Self.silentStartupMessage))
    }
}
