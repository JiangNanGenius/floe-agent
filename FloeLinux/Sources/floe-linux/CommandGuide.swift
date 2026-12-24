// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLinuxCore

/// Plain text is opt-in. Never interpolate model responses, notes, user paths or shell commands.
struct CommandGuide {
    let chinese: Bool

    init() {
        let env = ProcessInfo.processInfo.environment
        let language = ["LC_ALL", "LC_MESSAGES", "LANG"].compactMap { env[$0] }.first { !$0.isEmpty }
        chinese = language?.lowercased().hasPrefix("zh") == true
    }

    private func t(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    var directory: URL {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return executable.resolvingSymlinksInPath().deletingLastPathComponent()
    }

    private func installed(_ name: String, executable: Bool = false) -> Bool {
        let path = directory.appendingPathComponent(name).path
        let fm = FileManager.default
        var folder: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &folder), !folder.boolValue else { return false }
        return executable ? fm.isExecutableFile(atPath: path) : fm.isReadableFile(atPath: path)
    }

    private var wrapped: Bool {
        directory.appendingPathComponent("floe-linux-core").resolvingSymlinksInPath()
            == Bundle.main.executableURL?.resolvingSymlinksInPath()
            && installed("floe-linux", executable: true)
    }

    private var home: String {
        var rows = [
            "Floe Linux \(FloeLinuxCapabilityReport.version)",
            "",
            "  floe-linux help chat     " + t("Chat and resume", "对话与续聊"),
            "  floe-linux help task     " + t("Run and track tasks", "执行与跟踪任务")
        ]
        if installed(ProviderDirectory.file) {
            rows.append("  floe-linux help providers " + t("Offline provider and model lookup", "离线查询供应商和模型"))
        }
        if installed("floe-tools", executable: true) {
            rows.append("  floe-linux help tools    " + t("Offline tools", "离线工具"))
        }
        if wrapped && installed("Device/device.py") {
            rows.append("  floe-linux help device   " + t("Devices and service", "设备与服务"))
        }
        if wrapped && installed("Desktop/desktop.py") {
            rows.append("  floe-linux help desktop  " + t("Desktop", "桌面工作台"))
        }
        rows += ["", "  floe-linux help bridge   " + t("Directory digest", "目录摘要"),
                 "  floe-linux help probe    " + t("Capabilities", "运行能力"),
                 "  floe-linux help all      " + t("All core options", "全部核心参数"),
                 "", t("Try a local task", "从一个本地任务开始"), "  floe-linux help task init",
                 "  floe-linux help task run"]
        return rows.joined(separator: "\n")
    }

    var interactive: String {
        [
            "/help         " + t("Show commands", "查看命令"),
            "/history      " + t("Completed chats here", "当前工作区已完成的对话"),
            "/resume UUID  " + t("Continue on the next message", "从下一条消息开始续聊"),
            "/new          " + t("Start fresh", "新对话"),
            "/quit         " + t("Exit", "退出")
        ].joined(separator: "\n") + "\n"
    }

    func help(_ args: [String]) throws -> String? {
        let path: [String]
        if args.isEmpty || args == ["help"] || args == ["--help"] || args == ["-h"] {
            return home
        } else if args.first == "help" {
            path = Array(args.dropFirst())
        } else if (args.last == "--help" || args.last == "-h") && args.count <= 3 {
            path = Array(args.dropLast())
        } else {
            return nil
        }
        guard path.allSatisfy({ !$0.isEmpty && !$0.contains(" ") }) else { throw badTopic }
        return try topic(path.joined(separator: " "))
    }

    private var badTopic: FloeLinuxHostError {
        .usage(t("Unknown topic. Try floe-linux help.", "未找到该主题，请用 floe-linux help 查看入口。"))
    }

    private var state: String { #"--mode execution --state-root "$HOME/.floe-state""# }
    private var scope: String { state + #" --workspace "$HOME/floe-work" --owner "$(id -un)""# }

    private func topic(_ name: String) throws -> String {
        switch name {
        case "all": return usage
        case "probe":
            return t("Check one mode at a time.", "分别查看两种模式的能力。") +
                "\nfloe-linux probe --mode bridge\nfloe-linux probe --mode execution"
        case "bridge", "bridge digest":
            return t("Read a local directory without opening task state.", "只读本地目录，不打开任务状态。")
                + "\nfloe-linux bridge digest --mode bridge --input \"$HOME/floe-work\""
        case "tools" where installed("floe-tools", executable: true):
            var lines = [t("Offline tools · UTF-8 on stdin", "离线工具 · 从标准输入读取 UTF-8"),
                         "printf '2+3*4' | floe-tools calc",
                         "printf '1.5' | floe-tools convert h min",
                         #"printf '{"b":2,"a":1}' | floe-tools text sort"#,
                         "floe-tools sha256 ./sample.bin",
                         "floe-tools --help"]
            if wrapped && installed("Tools/floe_tools.py") { lines.append("floe-linux tools --help") }
            return lines.joined(separator: "\n")
        case "device" where wrapped && installed("Device/device.py"):
            return t("Device bundle · check an existing service", "设备组件 · 查看已有服务状态")
                + "\nfloe-linux device --state-root \"$HOME/.local/state/floe-linux\" status\nfloe-linux device --help"
        case "desktop" where wrapped && installed("Desktop/desktop.py"):
            return t("Open the GTK workbench in a graphical session.", "在图形会话中打开 GTK 工作台。")
                + "\nfloe-linux desktop"
        case "providers":
            return [
                t("Search the local chat catalog. No state or network access.",
                  "离线查询对话目录，不读取任务状态或联网。"),
                "floe-linux providers [--provider ID] [--api openai|anthropic] [--search TEXT] [--human|--compact]",
                "floe-linux providers --human",
                "floe-linux providers --api anthropic --human",
                "floe-linux providers --provider deepseek --human",
                "floe-linux providers --search deepseek --compact",
                t("Chat Completions and Anthropic Messages only. Use the full endpoint with chat.",
                  "仅列出 Chat Completions 和 Anthropic Messages，chat 使用完整地址。"),
                t("Suggestions do not verify account access. Manual IDs still work.",
                  "候选不代表账户权限。仍可手填模型 ID。")
            ].joined(separator: "\n")
        case "chat":
            return [
                t("Set FLOE_MODEL and FLOE_ENDPOINT first. Keep keys out of commands.",
                  "先配置 FLOE_MODEL 和 FLOE_ENDPOINT。请勿在命令中填写密钥。"),
                setup,
                "floe-linux chat \(scope) --interactive",
                t("Use /history, then /resume UUID or /new. Type /help for more.",
                  "输入 /history 后可用 /resume UUID 续聊，或用 /new 新建。输入 /help 查看命令。"),
                t("One turn from stdin", "从标准输入发送一条消息"),
                "printf 'Hello' | floe-linux chat \(scope) --prompt -",
                t("Add --resume RUN for the same owner and workspace. --stream emits JSON Lines.",
                  "同一所有者和工作区可加 --resume RUN 续聊。--stream 输出逐行 JSON。")
            ].joined(separator: "\n")
        case "task":
            return [
                setup,
                "floe-linux task run \(scope) --summary",
                t("Observe from another terminal", "在另一个终端查看"),
                "floe-linux task status \(state) --human",
                "floe-linux task list \(state) --limit 5 --human",
                t("Run in the foreground. Use your own timer for scheduled calls.",
                  "任务在前台运行。定时调用需自行配置计时器。"),
                "floe-linux task list --help",
                t("Task subcommands", "任务子命令"),
                "  init   run   schedule   status   list",
                "  events   wait   results   logs   cancel   recover"
            ].joined(separator: "\n")
        default:
            guard name.hasPrefix("task ") else { throw badTopic }
            return try task(String(name.dropFirst(5)))
        }
    }

    private var setup: String {
        [
            t("First use · keep the private state directory separate from the workspace.",
              "首次使用需分开存放私有状态和工作区。"),
            "mkdir -p \"$HOME/floe-work\"",
            "floe-linux task init \(state)"
        ].joined(separator: "\n")
    }

    private func task(_ action: String) throws -> String {
        let cmd = "floe-linux task \(action) \(state)"
        let id = #" --run "$RUN""#
        let lease = id + #" --lease "$LEASE""#
        let read = t("Set RUN to the run ID from task list.", "将 RUN 设为 task list 中的运行 ID。")
        let owned = t("Read RUN and LEASE from the same task status JSON (tail.run).",
                      "从同一次 task status 的 JSON 中读取 tail.run 的 runID 和 leaseID，分别设为 RUN 和 LEASE。")
        switch action {
        case "init": return setup
        case "run":
            return [t("Choose exactly one of --summary, --command or --prompt.",
                      "--summary、--command 和 --prompt 只能选一个。"),
                    "floe-linux task run \(scope) --summary --max-depth 4",
                    t("Commands run as your OS user without a sandbox. --timeout accepts 1–86400 seconds.",
                      "命令直接以当前系统用户运行，无沙箱。--timeout 可设 1 至 86400 秒。"),
                    "floe-linux task run \(scope) --command 'pwd'",
                    t("Enter - for --command or --prompt to read stdin.",
                      "--command 或 --prompt 后用 - 从标准输入读取。"),
                    "floe-linux help task schedule"].joined(separator: "\n")
        case "list", "status":
            let options = action == "list" ? " --limit 5" : ""
            let hint = action == "list"
                ? t("Filter by --owner, --task or --workload. See task status for the active lease.",
                    "用 --owner、--task 或 --workload 筛选。当前租约请查 task status。")
                : t("For a stale run, check effects before recovery. See floe-linux help task recover.",
                    "失联后请先核实实际影响，再查看 floe-linux help task recover。")
            return [cmd + options + " --human", cmd + options + " --compact", hint,
                    t("Default JSON. Choose --human or --compact, never both.",
                      "默认输出 JSON。--human 和 --compact 不能同时使用。")].joined(separator: "\n")
        case "schedule":
            return [t("Preview only. Use the same schedule ID and options on task run when due.",
                      "仅预览。到期时需用相同计划编号和参数调用 task run。"),
                    cmd + " --schedule 0A6AAF58-58AB-43E4-AE25-3B3B44420B36 --cadence daily --at 2026-12-23T09:00:00+08:00 --timezone Asia/Shanghai",
                    t("A claimed occurrence is not repeated. Scheduling cannot resume chat.",
                      "同一已领取的触发时间不会重跑。计划不能用于续聊。")].joined(separator: "\n")
        case "wait":
            return [read, cmd + id + " --timeout 30",
                    t("Timeout (124) stops waiting only.", "超时返回 124，仅结束等待。")].joined(separator: "\n")
        case "events":
            return [read, cmd + id + " --after 0 --follow",
                    t("JSON Lines. Reconnect using the last sequence as --after.",
                      "逐行 JSON。重连时把最后收到的 sequence 传给 --after。")].joined(separator: "\n")
        case "logs":
            return [read, cmd + id + " --stderr | od -c",
                    t("Raw bytes can contain terminal controls. Omit --stderr for stdout.",
                      "原始字节可能含终端控制符。省略 --stderr 可读取标准输出。")].joined(separator: "\n")
        case "results":
            return [read, cmd + id, t("Use --body for result JSON only.", "加 --body 只输出结果 JSON。")].joined(separator: "\n")
        case "cancel":
            return [owned, cmd + lease, t("Check task status after requesting cancellation.",
                                           "请求取消后请再次查询 task status。")].joined(separator: "\n")
        case "recover":
            return [owned, t("Only for stale runs. Check external effects first. Set EPOCH to tail.run.epoch.",
                             "仅限失联任务。先核实外部影响，将 EPOCH 设为 tail.run.epoch。"),
                    cmd + lease + #" --epoch "$EPOCH" --reason "Checked external effects""#,
                    t("Marks the run failed with unknown effects. Does not retry.",
                      "将本次运行标记为失败且影响未知，不会重跑。")].joined(separator: "\n")
        default: throw badTopic
        }
    }
}

extension CommandGuide {
    private func stateLabel(_ state: FloeLinuxRunState) -> String {
        switch state {
        case .completed: return t("Completed", "已完成")
        case .failed: return t("Failed", "失败")
        case .cancelled: return t("Cancelled", "已取消")
        case .idle: return t("Idle", "空闲")
        case .running: return t("Running", "运行中")
        case .cancelRequested: return t("Cancellation requested", "等待取消")
        case .stale: return t("Stale", "已失联")
        }
    }

    func status(_ report: FloeLinuxStatusReport) -> String {
        var lines = [stateLabel(report.state)]
        if let run = report.tail?.run {
            lines.append(run.runID.uuidString)
        }
        switch report.state {
        case .stale:
            lines.append(t("Check external effects first.", "请先核实外部影响。"))
            lines.append("floe-linux help task recover")
        case .running, .cancelRequested: lines.append("floe-linux help task events")
        case .completed, .failed, .cancelled: lines.append("floe-linux help task results")
        case .idle: lines.append("floe-linux help task run")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func list(_ items: ArraySlice<FloeLinuxRunListItem>, write: (String) throws -> Void) rethrows {
        guard !items.isEmpty else {
            try write(t("No matching runs.\n", "没有匹配的运行记录。\n"))
            return
        }
        let dates = ISO8601DateFormatter()
        var unresolved = false
        for item in items {
            let state: String
            switch item.terminalPhase {
            case .runCompleted: state = stateLabel(.completed)
            case .runCancelled: state = stateLabel(.cancelled)
            case .runFailed: state = stateLabel(.failed)
            default:
                state = t("Unresolved", "待查状态")
                unresolved = true
            }
            let type: String
            switch item.runRef.workload {
            case "chat": type = t("Chat", "对话")
            case "exec": type = t("Command", "命令")
            case "workspace-summary": type = t("Summary", "目录摘要")
            default: type = t("Task", "任务")
            }
            try write("\(state) · \(type)\n\(dates.string(from: item.requestedAt))\n\(item.runRef.runID)\n")
        }
        if unresolved { try write("floe-linux help task status\n") }
    }
}
