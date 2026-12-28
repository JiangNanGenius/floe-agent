// FloeAndroidShellTools — Android platform mirror of the ORIGINAL
// FloeAgent/Sources/FloeExecution/Tools/LocalShellTool.swift.
// Every statement is byte-equal to the original except the deltas below
// (full list also delivered to Main in the private SOURCE_READY.json):
//   T1 (Android description): the tool description reflects PRoot engine
//      reality and the single-workload serialization, and REMOVES the
//      unsupported iOS claims (Virtualization guest CPU/RAM shape resume,
//      lifecycle core-selection tools, environment.linuxStatus roundtrip).
//      The honest-failure sentence stays: a missing or unqualified engine
//      fails with preparation/selection guidance and NEVER falls back to a
//      host interpreter. `jobs.submit` remains the documented long-command
//      path (the ORIGINAL BackgroundJobStore/BackgroundJobService stay the
//      durable authority; their port is a separate follow-up integration).
//   T2 (legacy packages refusal): a non-empty `packages` input is refused
//      in `validate` with `python3 -m pip` guidance. The ORIGINAL's
//      ManagedPythonInstallService parameter and install branch are
//      REMOVED: the managed host Python installer does not exist on
//      Android and is never instantiated. Decoding of the legacy fields is
//      preserved so old provider calls reach the honest refusal instead of
//      a schema error.
//   T3 (no installer injection): `init` keeps only `shell:`. The original
//      "--- managed packages ---" install header is unreachable here and
//      removed with the install branch.
//   T4 (honest output labels): the engine returns MERGED PTY bytes and the
//      backend never splits them, so the render section headers rename
//      "--- stdout ---" to "--- output (merged PTY) ---" and "--- stderr ---"
//      to "--- stderr (backend metadata) ---" (the latter only ever carries
//      backend-generated metadata such as a stdin-write note). Exit codes,
//      truncation flags and all other render semantics are byte-equal.
//   T5: opt-in environmentTransaction uses the same exec.shell/job path and
//      resolved local guest. Its flag requests recovery behavior, never a
//      target, role, permission or native host interpreter.
//   T6 (honest shell contract): the description states the REAL
//      non-interactive entrypoint (`/bin/sh -lc`, dash on Debian), that Bash
//      brace expansion/arrays/[[ ]] are unavailable, and that each setup
//      step's exit status must be checked because a trailing echo or a later
//      unrelated success is not proof. It also directs recoverable setup
//      mistakes to a non-destructive correction instead of deleting files
//      the user did not ask to delete. Wording only: no argument, execution,
//      rendering, timeout or policy semantics change.
// The validation limits, policy pre-check, background detection
// (`jobs.` call ids), rendering contract (exit=126/124/130/75/125) and the
// service authority are byte-equal.

import Foundation
import FloeCore
import FloeTools

public struct LocalShellTool: AgentTool {
    public struct Arguments: Decodable, Sendable {
        /// Command string (≤16 KiB). Pipelines, redirections and globs are
        /// supported by the backend shell engine.
        public var command: String?
        /// Alias for `command` when the payload is a multi-line script body.
        public var script: String?
        public var cwd: String?
        public var env: [String: String]?
        public var stdin: String?
        public var timeout: Double?
        public var maxOutputBytes: Int?
        public var environmentTransaction: Bool?
        /// Legacy managed dependency input; prefer python3 -m pip in the command.
        public var packages: [String]?
        public var packagePurpose: String?
        public var packageCapabilities: [String]?

        public init(
            command: String? = nil,
            script: String? = nil,
            cwd: String? = nil,
            env: [String: String]? = nil,
            stdin: String? = nil,
            timeout: Double? = nil,
            maxOutputBytes: Int? = nil,
            environmentTransaction: Bool? = nil,
            packages: [String]? = nil,
            packagePurpose: String? = nil,
            packageCapabilities: [String]? = nil
        ) {
            self.command = command
            self.script = script
            self.cwd = cwd
            self.env = env
            self.stdin = stdin
            self.timeout = timeout
            self.maxOutputBytes = maxOutputBytes
            self.environmentTransaction = environmentTransaction
            self.packages = packages
            self.packagePurpose = packagePurpose
            self.packageCapabilities = packageCapabilities
        }

        public var resolvedCommand: String? {
            if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return command }
            if let script, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return script }
            return nil
        }
    }

    public static let name = "exec.shell"
    // T1: Android engine reality (PRoot userland in the dedicated runtime
    // UID, one serialized workload, merged PTY output). No VM-shape or
    // lifecycle-core-selection claims exist on this platform.
    public static let toolDescription =
        "Execute commands or a POSIX shell script in the task's resolved Linux engine (a PRoot Debian userland running in the dedicated runtime UID), never the Android host. The shipped minimal userland provides the base shell, coreutils and apt; python3, node and git are available only after they are actually installed there. Pipelines, redirections and loops are supported. Non-interactive runs execute as /bin/sh -lc in the Debian guest (dash), not Bash: brace expansion, arrays, [[ ]] and process substitution are unavailable, so pass each path explicitly (for example mkdir -p sources images/raw) and check every setup step's exit status; a trailing echo or a later unrelated success does not prove an earlier command succeeded. Use bash -lc only after command -v bash proves Bash is installed. Do not delete files or directories the user did not ask to delete; correct a recoverable setup mistake with a non-destructive command instead. Inspect command -v and versions before relying on tools; use python3 -m pip, npm/pnpm or the engine's apt for dependencies when available. Git may be used if actually installed; git.* tools provide structured repository operations. cwd is workspace-relative and workspace file visibility requires the runtime setup and file mapping to be qualified. Before installing, check the version, running package jobs and locks in this environment. Never delete locks. Refresh missing indexes. Use jobs.submit targeting exec.shell with wait=true for installs and long commands. Read the existing job status and output before considering any retry. Use quiet noninteractive package output and preserve the exit code. Use shell.open/shell.exchange for persistent input. Effective timeout is reported (foreground default 10 and max 120 seconds; background jobs default/max 600); output is bounded and PTY output is merged (stdout/stderr are not split). Inspect exit status and saved outputs before continuing a timed-out/interrupted operation, rather than repeating side effects. A busy engine reports status=notStarted (nothing ran) instead of a fake timeout. A missing or unqualified Linux engine fails with preparation/selection guidance and never falls back to a host interpreter. Package installs happen through the Linux userland itself (python3 -m pip / npm / apt inside the command); the legacy packages input is refused. For system package changes, environmentTransaction=true snapshots the resolved local Linux environment and restores it on command failure/cancellation after real process settlement. It requires other sessions/services to be idle and enough recovery storage; it does not roll back workspace files, network effects or SSH machines. Long transactions can use the same option through jobs.submit. Never retry an uncertain transaction automatically."
    public static let parametersJSON = #"""
    {"type":"object","properties":{
      "command":{"type":"string","description":"POSIX shell command line (max 16 KiB; runs as /bin/sh -lc, so no Bash brace expansion). Pipelines and redirections supported."},
      "script":{"type":"string","description":"Alias for command when passing a multi-line script body"},
      "cwd":{"type":"string","description":"Workspace-relative working directory (default: session cwd or workspace root)"},
      "env":{"type":"object","additionalProperties":{"type":"string"},"description":"Extra environment variables for this run only"},
      "stdin":{"type":"string","description":"Optional stdin content (max 256 KiB)"},
      "timeout":{"type":"number","description":"Process execution timeout in seconds, starting when the process is accepted. Environment preparation and result settlement have separate limits (foreground default 10, max 120; jobs.submit background default/max 600). An explicit smaller timeout is honored."},
      "maxOutputBytes":{"type":"integer","description":"Local capture cap in bytes (default and max 1048576). Remote limits can be smaller. The preview may be shorter than the captured output."},
      "environmentTransaction":{"type":"boolean","description":"Opt-in local guest filesystem transaction for package changes. Requires idle sessions and recovery space. Failure/cancellation restores guest files after real process settlement; workspace/external/SSH effects are excluded. Not available for managed services."}},
     "additionalProperties":false}
    """#
    public static let riskLabels: Set<RiskLabel> = [
        .executesLocalCode, .readsFiles, .writesFiles, .deletesFiles, .networkAccess
    ]
    public static let isSideEffecting = true
    public static let toolEffect: ToolEffect = .mutating

    static let maximumCommandBytes = 16 * 1024
    static let maximumStdinBytes = 256 * 1024
    static let maximumEnvEntries = 32

    private let shell: LocalShellService

    public init(shell: LocalShellService) {
        self.shell = shell
    }

    public func validate(_ args: Arguments) throws {
        guard let command = args.resolvedCommand else {
            throw FloeError.validationFailed("command (or script) must not be empty")
        }
        try ShellInputValidation.validate(command: command, cwd: args.cwd ?? ".", environment: args.env ?? [:], stdin: args.stdin)
        if Data(command.utf8).count > Self.maximumCommandBytes {
            throw FloeError.validationFailed("command exceeds the \(Self.maximumCommandBytes)-byte limit")
        }
        if let cwd = args.cwd {
            guard !cwd.hasPrefix("/"), !cwd.hasPrefix("~"), !cwd.split(separator: "/").contains("..") else {
                throw FloeError.validationFailed("cwd must be a workspace-relative path without '..'")
            }
        }
        if let stdin = args.stdin, stdin.utf8.count > Self.maximumStdinBytes {
            throw FloeError.validationFailed("stdin exceeds the \(Self.maximumStdinBytes)-byte limit")
        }
        if let env = args.env, env.count > Self.maximumEnvEntries {
            throw FloeError.validationFailed("env accepts at most \(Self.maximumEnvEntries) variables")
        }
        if let timeout = args.timeout, (!timeout.isFinite || timeout <= 0) {
            throw FloeError.validationFailed("timeout must be > 0")
        }
        if let maxOutputBytes = args.maxOutputBytes, maxOutputBytes <= 0 {
            throw FloeError.validationFailed("maxOutputBytes must be > 0")
        }
        let packages = args.packages ?? []
        // T2: legacy managed dependency input is refused on Android. The
        // ORIGINAL validated specs via ManagedPythonPackageSpecParser and
        // routed through ManagedPythonInstallService; that managed host
        // Python installer was REMOVED and must never be instantiated here
        // — installs ride the Linux userland itself.
        guard packages.isEmpty else {
            throw FloeError.validationFailed("packages is not supported on Android: install dependencies inside the command with python3 -m pip (or npm/pnpm/apt where actually installed); the legacy managed installer is removed")
        }
        let verdict = shell.policy.evaluate(command)
        if verdict.stopped {
            throw FloeError.validationFailed(verdict.reason ?? "Command blocked by policy")
        }
    }

    public func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        guard let command = args.resolvedCommand else {
            throw FloeError.validationFailed("command must not be empty")
        }
        let isBackground = context.toolCallID?.hasPrefix("jobs.") == true
        let cwd = args.cwd ?? "."
        let result = await shell.run(
            command: command,
            cwd: cwd,
            environment: args.env ?? [:],
            stdin: args.stdin,
            timeout: args.timeout,
            maxOutputBytes: args.maxOutputBytes,
            isBackground: isBackground,
            environmentTransaction: args.environmentTransaction ?? false,
            context: context
        )
        switch result {
        case .blocked(let verdict):
            let text = "status=blocked pattern=\(verdict.matchedPatternID ?? "policy")\n\(verdict.reason ?? "Command blocked")\nexit=126"
            return Self.output(text, exitStatus: 126)
        case .outcome(let outcome):
            return render(outcome: outcome, command: command, cwd: cwd, effectiveTimeout: shell.normalizedTimeout(args.timeout, isBackground: isBackground), isBackground: isBackground)
        }
    }

    private func render(
        outcome: ShellRunOutcome,
        command: String,
        cwd: String,
        effectiveTimeout: TimeInterval,
        isBackground: Bool
    ) -> ToolExecutionOutput {
        switch outcome {
        case .exited(let code, let stdout, let stderr, let truncated, let stderrTruncated, let durationMs):
            let rawOut = ShellOutputSanitizer.sanitizeCapture(stdout)
            let cleanOut = SecretRedactor.redact(rawOut.text)
            let rawErr = ShellOutputSanitizer.sanitizeCapture(stderr)
            let cleanErr = SecretRedactor.redact(rawErr.text)
            var text = "exit=\(code) durationMs=\(durationMs) cwd=\(cwd) effectiveTimeoutSeconds=\(effectiveTimeout)"
            if truncated { text += " stdoutTruncated" }
            if stderrTruncated { text += " stderrTruncated" }
            text += "\n--- output (merged PTY) ---\n\(cleanOut)"
            if !cleanErr.isEmpty { text += "\n--- stderr (backend metadata) ---\n\(cleanErr)" }
            return Self.output(text, exitStatus: code, captureTruncated: truncated || stderrTruncated || rawOut.truncated || rawErr.truncated)
        case .timedOut(let partialStdout, let partialStderr, let durationMs):
            var text = "exit=124 durationMs=\(durationMs) cwd=\(cwd) status=timedOut effectiveTimeoutSeconds=\(effectiveTimeout)"
            text += isBackground
                ? "\nThe background command reached its effective deadline. Inspect existing outputs before explicitly continuing; do not blindly repeat side effects."
                : "\nThe foreground command reached its effective deadline. Inspect existing outputs before explicitly continuing long work through jobs.submit; do not blindly repeat side effects."
            let cleanOut = SecretRedactor.redact(ShellOutputSanitizer.sanitizeCapture(partialStdout).text)
            if !cleanOut.isEmpty { text += "\n--- output (merged PTY) ---\n\(cleanOut)" }
            let cleanErr = SecretRedactor.redact(ShellOutputSanitizer.sanitizeCapture(partialStderr).text)
            if !cleanErr.isEmpty { text += "\n--- stderr (backend metadata) ---\n\(cleanErr)" }
            // A timed-out command only returns its partial output; the
            // outcome does not carry a separate capture-limit flag.
            return Self.output(text, exitStatus: 124, captureTruncated: true)
        case .cancelled:
            return Self.output("exit=130 status=cancelled cwd=\(cwd)", exitStatus: 130, captureTruncated: true)
        case .notStarted(let reason):
            // The engine slot was still owned by another workload. Nothing of
            // this command ran, so there is no exit code and no output to
            // report: say so instead of returning a timeout with empty stdout.
            return Self.output("exit=75 status=notStarted cwd=\(cwd)\n\(reason)", exitStatus: 75)
        case .unconfirmed(let operation):
            return ToolExecutionOutput(
                digesting: "status=outcomeUnknown reference=\(operation)\nRemote receipt missing. Reconnect and check the existing operation before any further action. Do not submit it again.",
                exitStatus: 125, outcomeUnknown: true)
        case .failed(let message):
            return Self.output("exit=125 status=engineUnavailable\n\(message)", exitStatus: 125, captureTruncated: true)
        }
    }

    private static func output(_ text: String, exitStatus: Int32,
                               captureTruncated: Bool = false) -> ToolExecutionOutput {
        var output = ToolExecutionOutput(digesting: text, exitStatus: exitStatus)
        // Keep the digest and pageable capture intact. A prefix-only preview loses
        // package-manager failures after a long dependency list.
        if output.summaryTruncated {
            output.summary = ShellBoundedCapture.preview(text)
        }
        output.capturedOutputTruncated = output.capturedOutputTruncated || captureTruncated
        return output
    }
}
