// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLinuxCore

func emit<T: Encodable>(_ value: T, compact: Bool = true) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if !compact { encoder.outputFormatting.insert(.prettyPrinted) }
    encoder.dateEncodingStrategy = .iso8601
    var data = try encoder.encode(value)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private struct CancellationReceipt: Encodable {
    let cancelRequested = true
    let runID: UUID
}

private struct ChatReceipt: Encodable {
    let receipt: FloeLinuxRunReceipt
    let reply: String?
}

private final class Interrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var sources: [DispatchSourceSignal] = []
    var stopped: Bool { lock.withLock { requested } }
    init() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.request() }
            sources.append(source)
            source.resume()
        }
    }
    private func request() { lock.withLock { requested = true } }
    deinit {
        sources.forEach { $0.cancel() }
        for number in [SIGINT, SIGTERM] { signal(number, SIG_DFL) }
    }
}

private func exitCode(_ receipt: FloeLinuxRunReceipt) -> Int32 {
    if receipt.uncertainOutputRelativePath != nil { return 13 }
    switch receipt.conclusion {
    case .completed: return 0
    case .cancelled: return receipt.errorDetail == "deadline expired" ? 124 : 130
    default: return 8
    }
}

private func execute(_ args: Arguments, root: String) async throws -> Int32 {
    let layout = try FloeLinuxStateLayout.validate(stateRoot: root, workspace: args.require("workspace"),
                                                   owner: args.require("owner"))
    let host = FloeLinuxTaskHost(layout: layout)
    if args["schedule"] != nil {
        let plan = try args.schedule()
        if plan.occurrenceID == nil {
            try emit(plan, compact: args["compact"] != nil)
            return 0
        }
        do { return try await turn(args, layout: layout, host: host, terminal: false, schedule: plan).code }
        catch let claimed as FloeLinuxAlreadyClaimed {
            let prior = try await host.results(runID: claimed.runID)
            try emit(["skipped": "already claimed", "runID": claimed.runID.uuidString,
                      "conclusion": prior.envelope.conclusion.rawValue], compact: args["compact"] != nil)
            return prior.envelope.conclusion == .completed ? 0 : 8
        }
    }
    if args["interactive"] != nil {
        return try await interactive(args, layout: layout, host: host)
    }
    return try await turn(args, layout: layout, host: host, terminal: false).code
}

private func turn(_ args: Arguments, layout: FloeLinuxStateLayout, host: FloeLinuxTaskHost,
                  terminal: Bool, schedule: FloeLinuxSchedule? = nil) async throws -> (code: Int32, id: UUID) {
    let workload: any FloeLinuxWorkload
    let stream = args["stream"] != nil
    let timeout = try args.number("timeout", 1...86400, 300)
    if args["summary"] != nil {
        workload = try FloeLinuxWorkspaceSummaryWorkload(maxEntries: args.number("max-entries", 0...100000, 100000),
                                                         maxDepth: args.number("max-depth", 0...64, 64))
        if let path = args["output"] {
            guard !path.hasPrefix("/") else { throw FloeLinuxHostError.usage("--output must be relative") }
            _ = try FloeLinuxOutputCommit.validateRelativePath(path)
        }
    } else if args["command"] != nil {
        workload = try FloeLinuxShellWorkload(command: args.input("command"))
    } else {
        guard let api = FloeLinuxChatWorkload.API(rawValue: args["api"] ?? "openai") else {
            throw FloeLinuxHostError.usage("--api must be openai or anthropic")
        }
        let env = ProcessInfo.processInfo.environment
        guard let model = args["model"] ?? env["FLOE_MODEL"], let endpoint = args["endpoint"] ?? env["FLOE_ENDPOINT"] else {
            throw FloeLinuxHostError.usage("chat requires --model and --endpoint")
        }
        var previous: FloeLinuxResultsReport?
        if args["resume"] != nil { previous = try await host.results(runID: args.uuid("resume")) }
        workload = try FloeLinuxChatWorkload(api: api, endpoint: endpoint, model: model, key: env["FLOE_API_KEY"],
            prompt: args.input("prompt"), layout: layout, previous: previous) { value in
                if terminal { display(value) }
                else if stream { try? emit(["delta": value]) }
            }
    }
    let interrupt = Interrupt()
    var descriptor = FloeLinuxTaskDescriptor(taskName: args["name"] ?? workload.identifier,
        workload: workload, timeoutSeconds: timeout, workspaceOutputRelativePath: args["output"])
    descriptor.schedule = schedule
    descriptor.stopRequested = { interrupt.stopped }
    let receipt = try await host.run(descriptor: descriptor)
    let compact = args["compact"] != nil || stream
    if terminal {
        display("\n[\(receipt.run.runID) · \(receipt.errorDetail ?? receipt.conclusion.rawValue)]\n")
    } else if workload is FloeLinuxChatWorkload {
        let report = try await host.results(runID: receipt.run.runID)
        let reply = try report.envelope.workloadResultJSON.flatMap {
            try JSONDecoder().decode(FloeLinuxChatWorkload.Transcript.self, from: Data($0.utf8)).turns.last?.reply
        }
        try emit(ChatReceipt(receipt: receipt, reply: reply), compact: compact)
    } else {
        try emit(receipt, compact: compact)
    }
    return (exitCode(receipt), receipt.run.runID)
}

// Never interpret terminal controls embedded in a provider response.
private func display(_ value: String) {
    let text = value.unicodeScalars.filter {
        $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
    }
    FileHandle.standardOutput.write(Data(String(text).utf8))
}

private func interactive(_ args: Arguments, layout: FloeLinuxStateLayout, host: FloeLinuxTaskHost) async throws -> Int32 {
    var current = args
    var code: Int32 = 0
    let help = "/help  /new  /history  /resume UUID  /quit\n"
    display(help)
    while true {
        display("floe> ")
        guard let line = readLine(), line != "/quit" else { return code }
        if line == "/help" {
            display(CommandGuide().interactive)
            continue
        }
        if line == "/new" {
            current.values["resume"] = nil
            continue
        }
        if line == "/history" {
            let items = try await host.list().filter {
                $0.runRef.owner == layout.owner && $0.runRef.workspace == layout.workspace &&
                    $0.runRef.workload == "chat" && $0.terminalPhase == .runCompleted
            }
            for item in items.suffix(20) {
                display("\(item.runRef.runID)  \(item.requestedAt)  \(item.lastNote)\n")
            }
            continue
        }
        if line.hasPrefix("/resume "), let id = UUID(uuidString: String(line.dropFirst(8))) {
            current.values["resume"] = id.uuidString
            continue
        }
        if line.hasPrefix("/") { display(help); continue }
        if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
        current.values["prompt"] = line
        let result = try await turn(current, layout: layout, host: host, terminal: true)
        code = result.code
        if code == 0 { current.values["resume"] = result.id.uuidString }
    }
}

private func observe(_ args: Arguments, layout: FloeLinuxStateLayout) async throws -> Int32 {
    let waiting = args.command == "task wait"
    let deadline = try ContinuousClock.now.advanced(by: .seconds(args.number("timeout", 1...86400, 300)))
    let id = try args.uuid("run")
    var cursor = try args.number("after", 0...Int.max, 0)
    while true {
        let entries = try FloeLinuxJournal.load(path: layout.journalPath).filter { $0.run.runID == id }
        guard let tail = entries.last else { throw FloeLinuxHostError.runNotFound("unknown run") }
        if !waiting {
            for entry in entries where entry.sequence > cursor {
                try emit(entry)
                cursor = entry.sequence
            }
            if args["follow"] == nil || tail.phase.isTerminal { return 0 }
        } else if tail.phase.isTerminal {
            let report = try await FloeLinuxTaskHost(layout: layout).results(runID: id)
            try emit(report, compact: args["compact"] != nil)
            if report.envelope.uncertainOutputRelativePath != nil { return 13 }
            switch report.envelope.conclusion {
            case .completed: return 0
            case .cancelled: return report.envelope.errorDetail == "deadline expired" ? 124 : 130
            default: return 8
            }
        } else if ContinuousClock.now >= deadline { return 124 }
        if !FloeLinuxLeaseLock.isHeld(path: layout.leasePath) {
            // Close the race with a terminal append immediately before unlock.
            if try FloeLinuxJournal.tail(path: layout.journalPath)?.digest != tail.digest { continue }
            throw FloeLinuxHostError.staleRun(runID: id, epoch: tail.run.epoch)
        }
        try await Task.sleep(for: .milliseconds(250))
    }
}

private func run(_ args: Arguments) async throws -> Int32 {
    let compact = args["compact"] != nil
    switch args.command {
    case "probe":
        try emit(FloeLinuxBridgeCore.probe(mode: FloeLinuxModeGate.parseMode(args["mode"])), compact: compact)
        return 0
    case "bridge digest":
        try emit(FloeLinuxBridgeCore.digest(path: args.require("input")), compact: compact)
        return 0
    default: break
    }
    let root = try args.require("state-root")
    switch args.command {
    case "task init":
        try emit(["stateRoot": FloeLinuxStateLayout.initialize(root).stateRoot], compact: compact)
        return 0
    case "task run", "chat": return try await execute(args, root: root)
    default: break
    }
    let layout = try FloeLinuxStateLayout.validateStateRootOnly(root)
    let host = FloeLinuxTaskHost(layout: layout)
    switch args.command {
    case "task schedule": try emit(args.schedule(), compact: compact)
    case "task status":
        let report = try await host.status()
        if args["human"] != nil {
            try FileHandle.standardOutput.write(contentsOf: Data(CommandGuide().status(report).utf8))
        } else {
            try emit(report, compact: compact)
        }
    case "task list":
        let limit = try args.number("limit", 1...100000, Int.max)
        let task = args["task"] == nil ? nil : try args.uuid("task")
        let items = try await host.list().filter { item in
            (task == nil || item.runRef.taskID == task) &&
            (args["owner"] == nil || item.runRef.owner == args["owner"]) &&
            (args["workload"] == nil || item.runRef.workload == args["workload"])
        }
        if args["human"] != nil {
            try CommandGuide().list(items.suffix(limit)) { line in
                try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
            }
        } else {
            try emit(Array(items.suffix(limit)), compact: compact)
        }
    case "task cancel":
        let id = try args.uuid("run")
        try await host.cancel(runID: id, leaseID: args.uuid("lease"), reason: args["reason"] ?? "requested by operator",
                              requestedBy: args["requested-by"] ?? "cli")
        try emit(CancellationReceipt(runID: id), compact: compact)
    case "task recover":
        guard let epoch = UInt64(try args.require("epoch")) else { throw FloeLinuxHostError.usage("invalid --epoch") }
        try emit(await host.recover(runID: args.uuid("run"), leaseID: args.uuid("lease"),
                                    epoch: epoch, reason: args.require("reason")), compact: compact)
    case "task results":
        let report = try await host.results(runID: args.uuid("run"))
        if args["body"] != nil {
            guard let json = report.envelope.workloadResultJSON else {
                throw FloeLinuxHostError.workloadFailed("no result body, inspect task results")
            }
            try FileHandle.standardOutput.write(contentsOf: Data((json + "\n").utf8))
        } else { try emit(report, compact: compact) }
    case "task logs":
        let data = try await host.commandOutput(runID: args.uuid("run"), stderr: args["stderr"] != nil)
        try FileHandle.standardOutput.write(contentsOf: data)
    case "task events", "task wait": return try await observe(args, layout: layout)
    default: throw FloeLinuxHostError.usage("unknown command, see --help")
    }
    return 0
}

do {
    signal(SIGPIPE, SIG_IGN)
    let args = Array(CommandLine.arguments.dropFirst())
    if let help = try CommandGuide().help(args) {
        print(help)
    } else if args.first == "providers" {
        try ProviderDirectory.run(args, guide: CommandGuide())
    } else if args == ["--version"] {
        print(FloeLinuxCapabilityReport.version)
    } else {
        exit(try await run(Arguments(args)))
    }
} catch {
    let failure = error as? FloeLinuxHostError ?? .internalError("operation failed")
    // A rejected flag or mode can include control characters. Keep diagnostics on one line.
    let detail = String(failure.description.unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
    })
    FileHandle.standardError.write(Data(("error: \(detail)\n").utf8))
    exit(failure.exitCode)
}
