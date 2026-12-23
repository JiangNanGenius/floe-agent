// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLinuxCore

struct Arguments {
    let command: String
    var values: [String: String] = [:]
    static let flags: Set<String> = ["summary", "interactive", "stream", "follow", "compact", "body", "stderr", "human"]
    static let common = ["mode", "state-root", "compact"]
    static let run = ["workspace", "owner", "name", "timeout"]
    static let schedule = ["schedule", "at", "cadence", "timezone", "interval"]
    static let chat = ["model", "api", "endpoint", "prompt", "resume", "stream"]

    init(_ args: [String]) throws {
        guard let first = args.first else { throw FloeLinuxHostError.usage("see --help") }
        var tokens = args.dropFirst()
        var action: String?
        if first == "task" || first == "bridge", let next = tokens.first, !next.hasPrefix("--") {
            action = tokens.removeFirst()
        }
        while let token = tokens.popFirst() {
            let key = String(token.dropFirst(2))
            guard token.hasPrefix("--"), !key.isEmpty, values[key] == nil else {
                throw FloeLinuxHostError.usage("unexpected argument or duplicate option")
            }
            if Self.flags.contains(key) { values[key] = "true"; continue }
            guard let value = tokens.popFirst(), !value.hasPrefix("--"), !value.isEmpty else {
                throw FloeLinuxHostError.usage("--\(key) needs a value")
            }
            values[key] = value
        }
        if let option = values.removeValue(forKey: "action") {
            guard action == nil, first == "task" || first == "bridge" else {
                throw FloeLinuxHostError.usage("unexpected or duplicate action")
            }
            action = option
        }
        command = first + (action.map { " " + $0 } ?? "")
        let mode = try FloeLinuxModeGate.parseMode(values["mode"])
        var allowed = Self.common
        switch command {
        case "probe": allowed = ["mode", "compact"]
        case "bridge digest":
            try FloeLinuxModeGate.requireBridge(mode, command: command)
            allowed = ["mode", "input", "compact"]
        default:
            try FloeLinuxModeGate.requireExecution(mode, command: command)
            switch command {
            case "task init": break
            case "task status": allowed += ["human"]
            case "task schedule": allowed += Self.schedule
            case "task list": allowed += ["limit", "owner", "workload", "task", "human"]
            case "task results": allowed += ["run", "body"]
            case "task wait": allowed += ["run", "timeout"]
            case "task logs": allowed += ["run", "stderr"]
            case "task events": allowed += ["run", "after", "follow"]
            case "task cancel": allowed += ["run", "lease", "reason", "requested-by"]
            case "task recover": allowed += ["run", "lease", "epoch", "reason"]
            case "chat":
                allowed += Self.run + Self.chat + ["interactive"]
                if values["interactive"] != nil && (values["stream"] != nil || values["prompt"] != nil || values["compact"] != nil) {
                    throw FloeLinuxHostError.usage("--interactive cannot be combined with --stream, --prompt or --compact")
                }
            case "task run":
                allowed += Self.run
                if values["schedule"] != nil {
                    allowed += Self.schedule
                    guard values["resume"] == nil else { throw FloeLinuxHostError.usage("schedule cannot resume a chat") }
                }
                let selectors = ["summary", "command", "prompt"].filter { values[$0] != nil }
                guard selectors.count == 1 else {
                    throw FloeLinuxHostError.usage("select exactly one of --summary, --command or --prompt")
                }
                switch selectors[0] {
                case "summary": allowed += ["summary", "max-entries", "max-depth", "output"]
                case "command": allowed += ["command"]
                default: allowed += Self.chat
                }
            default: throw FloeLinuxHostError.usage("unknown command, see --help")
            }
        }
        if values["human"] != nil && values["compact"] != nil {
            throw FloeLinuxHostError.usage("--human cannot be combined with --compact")
        }
        if let key = values.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw FloeLinuxHostError.usage("unexpected --\(key) for \(command)")
        }
    }

    subscript(_ key: String) -> String? { values[key] }

    func require(_ key: String) throws -> String {
        guard let value = self[key] else { throw FloeLinuxHostError.usage("missing --\(key)") }
        return value
    }

    func uuid(_ key: String) throws -> UUID {
        guard let value = UUID(uuidString: try require(key)) else {
            throw FloeLinuxHostError.usage("--\(key) must be a UUID")
        }
        return value
    }

    func number(_ key: String, _ range: ClosedRange<Int>, _ fallback: Int) throws -> Int {
        guard let raw = self[key] else { return fallback }
        guard let value = Int(raw), range.contains(value) else {
            throw FloeLinuxHostError.usage("--\(key) must be in \(range)")
        }
        return value
    }

    func schedule() throws -> FloeLinuxSchedule {
        try FloeLinuxSchedule(id: uuid("schedule"), cadence: require("cadence"), at: require("at"), timezone: self["timezone"],
                              interval: self["interval"] == nil ? nil : number("interval", 1...315360000, 1))
    }

    func input(_ key: String) throws -> String {
        let raw = try require(key)
        if raw != "-" || self["interactive"] != nil { return raw }
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= 256 * 1024 else { throw FloeLinuxHostError.usage("stdin exceeds 256 KiB") }
        }
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty, !data.contains(0) else {
            throw FloeLinuxHostError.usage("expected nonempty UTF-8 stdin")
        }
        return text
    }
}

let usage = """
floe-linux \(FloeLinuxCapabilityReport.version)    Local tasks and text chat / 本地任务与对话
  probe --mode bridge|execution
  bridge digest --mode bridge --input PATH

Use --mode execution --state-root DIR for every command below.
以下命令均需指定 --mode execution --state-root DIR。
  task init                              Create private state / 初始化私有目录
  task run --workspace DIR --owner ID [--timeout SEC] [--name TITLE]
      --summary [--max-entries N] [--max-depth N] [--output RELATIVE.json]
    | --command 'COMMAND'                  Local sh, no sandbox / 本机执行，无沙箱
    | --prompt TEXT [chat options]         Text only / 纯文本对话
  chat --workspace DIR --owner ID (--prompt TEXT | --interactive) --model MODEL --endpoint URL
       [--api openai|anthropic] [--stream] [--resume RUN] [--timeout SEC]
  task schedule --schedule UUID --at ISO8601 --cadence once|daily|weekly|interval
       [--timezone IANA] [--interval SEC]   Preview / 预览
  Add the same options to task run to run once per due occurrence.
  将相同参数用于 task run，每个到期时间只执行一次。
  task status [--human]                  Current lease / 当前任务和租约
  task list [--limit N] [--owner ID] [--workload TYPE] [--task TASK] [--human]
  task events --run RUN [--after N] [--follow]    JSON Lines / 增量事件
  task wait --run RUN [--timeout SEC]     Wait for completion / 等待任务结束
  task logs --run RUN [--stderr]          Raw command output / 命令原始输出
  task results --run RUN [--body]         Verified results / 校验后读取结果
  task cancel --run RUN --lease LEASE [--reason TEXT] [--requested-by ID]
  task recover --run RUN --lease LEASE --epoch N --reason TEXT

Use - for stdin with --command or --prompt. Use --compact for single-line JSON.
命令或提示词用 - 从标准输入读取。--compact 输出单行 JSON。
FLOE_MODEL, FLOE_ENDPOINT, FLOE_API_KEY   Full endpoint URL / 完整接口地址
"""
