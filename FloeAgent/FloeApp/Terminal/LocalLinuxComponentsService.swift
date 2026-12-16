// SPDX-License-Identifier: MPL-2.0

#if canImport(UIKit)
import Foundation
import Observation
import FloeCore
import FloeExecution
import FloeEnvironments
import FloeTools

enum LinuxSoftwareGroup: String, CaseIterable, Identifiable, Sendable {
    case recommended, basics, development, science, multimedia, graphics

    static var individual: [Self] { allCases.filter { $0 != .recommended } }

    static func split(_ names: [String]) -> (system: [String], python: [String]) {
        let python = Set(science.packages)
        return (names.filter { !python.contains($0) }, names.filter { python.contains($0) })
    }

    var id: String { rawValue }

    // A batch of large wheels can exceed the single-package UI's three minutes.
    var pythonInstallDeadline: ShellExecutionDeadline? { self == .science || self == .recommended ? .seconds(900) : nil }

    static func safeDetails(_ output: String) -> String {
        let sanitized = output.replacingOccurrences(of: #"(?i)\b(?:https?|ftp)://\S+"#,
                                                    with: "…", options: .regularExpression)
        return SecretRedactor.redact(sanitized)
    }

    var packages: [String] {
        switch self {
        case .recommended: Self.individual.flatMap(\.packages)
        case .basics: ["git", "curl", "wget", "less", "procps"]
        case .development: ["build-essential", "cmake", "pkg-config"]
        case .science: ["scipy", "pandas", "Pillow", "requests", "aiohttp"]
        case .multimedia: ["ffmpeg", "v4l-utils"]
        case .graphics: ["mesa-utils", "vulkan-tools"]
        }
    }

    var commands: [String] {
        switch self {
        case .recommended: Self.individual.flatMap(\.commands)
        case .basics: ["git", "curl", "wget", "less", "ps", "top"]
        case .development: ["gcc", "g++", "make", "cmake", "pkg-config"]
        case .science: ["scipy", "pandas", "PIL", "requests", "aiohttp"]
        case .multimedia: ["ffmpeg", "ffprobe", "v4l2-ctl"]
        case .graphics: ["glxinfo", "vulkaninfo"]
        }
    }

    static let inventoryScript = #"""
    set -eu
    export LC_ALL=C
    test -x /usr/bin/dpkg-query
    /usr/bin/dpkg-query -W -f='${Package}\t${Version}\t${Status}\n' "$@" 2>/dev/null || test "$?" -eq 1
    printf 'inventory-end\n'
    """#

    static let pythonInventory = #"""
    import importlib.metadata as metadata, sys
    for name in sys.argv[1:]:
        try: print(name, metadata.version(name), "install ok installed", sep="\t")
        except metadata.PackageNotFoundError: pass
    print("inventory-end")
    """#

    static func versions(_ output: String, names: [String]) throws -> [String: String] {
        let rows = output.split(whereSeparator: \.isNewline)
        guard rows.last == "inventory-end" else {
            throw FloeError.validationFailed(IDELanguageRunText.t("组件列表不完整。", "Incomplete package list."))
        }
        var result = [String: String]()
        for row in rows.dropLast() {
            let columns = row.split(separator: "\t")
            if columns.count == 3, names.contains(String(columns[0])),
               columns[2] == "install ok installed" || columns[2] == "hold ok installed",
               columns[1].utf8.count <= 96 {
                result[String(columns[0])] = String(columns[1])
            }
        }
        return result
    }

    static let checkCommands = #"""
    set -eu
    for tool in "$@"; do
        command -v "$tool" >/dev/null || { printf 'Missing command: %s\n' "$tool" >&2; exit 1; }
    done
    """#

    enum AptPhase { case preview, download, install }

    static func apt(_ phase: AptPhase, packages: [String]) -> [String] {
        let options: [String] = switch phase {
        case .preview: ["--print-uris", "--download-only"]
        case .download: ["--download-only"]
        case .install: ["--no-download"]
        }
        return ["/usr/bin/env", "LC_ALL=C", "DEBIAN_FRONTEND=noninteractive",
                "/usr/bin/apt-get", "-o", "APT::Color=0", "--no-remove", "--no-install-recommends", "-y"]
            + options + ["install"] + packages
    }

    /// --print-uris may include private repository URLs. Retain only size fields.
    static func estimate(_ output: String) -> (download: String?, disk: String?) {
        var download: String?
        var disk: String?
        for line in output.split(whereSeparator: \.isNewline) {
            if let match = line.firstMatch(of: #/^Need to get ([0-9.]+ [kMGT]?B)(?:\/[0-9.]+ [kMGT]?B)? of archives\.$/#) {
                download = String(match.1)
            } else if let match = line.firstMatch(of: #/^After this operation, ([0-9.]+ [kMGT]?B) of additional disk space will be used\.$/#) {
                disk = String(match.1)
            }
        }
        return (download, disk)
    }
}

/// EnvironmentPackageJobs owns the task across navigation and drains it on deletion.
/// Only a plan issued for this environment and its current missing packages can install.
@MainActor @Observable final class LocalLinuxComponentsService {
    static let shared = LocalLinuxComponentsService()

    struct Plan: Identifiable, Sendable {
        let id = UUID()
        let group: LinuxSoftwareGroup
        let missing: [String]
        let download: String?
        let disk: String?
    }

    struct Status {
        var phase: String?
        var canCancel = false
        var versions: [String: String]?
        var plan: Plan?
        var message: String?
        var failed = false
        var details = ""
    }

    enum Request: Sendable {
        case check
        case prepare(LinuxSoftwareGroup)
        case install(Plan)
    }

    private var records = [String: Status]()

    func status(_ id: String) -> Status { records[id] ?? Status() }

    func start(_ request: Request, id: String, app: AppEnvironment) {
        let jobs = EnvironmentPackageJobs.shared
        guard !jobs.running.contains(id) else { return }
        if case .install(let plan) = request, records[id]?.plan?.id != plan.id { return }
        if records.count >= 16, let key = records.keys.first(where: { $0 != id && !jobs.running.contains($0) }) {
            records[key] = nil
        }
        let title = IDELanguageRunText.t("正在准备 Linux…", "Preparing Linux…")
        records[id] = Status(phase: title, canCancel: true, versions: records[id]?.versions)
        jobs.start(id: id, title: title) { [self] in
            let token = CancellationToken()
            return try await withTaskCancellationHandler {
                try await execute(request, id: id, app: app, token: token)
            } onCancel: { token.cancel() }
        }
    }

    func cancel(_ id: String) {
        guard records[id]?.canCancel == true else { return }
        records[id]?.canCancel = false
        records[id]?.phase = IDELanguageRunText.t("正在取消…", "Cancelling…")
        EnvironmentPackageJobs.shared.cancel(id: id)
    }

    private func execute(_ request: Request, id: String, app: AppEnvironment, token: CancellationToken) async throws -> String {
        defer {
            records[id]?.phase = nil
            records[id]?.canCancel = false
        }
        let t = IDELanguageRunText.t
        do {
            try token.throwIfCancelled()
            let unavailable = FloeError.validationFailed(t("请选择可用的 Linux 环境。", "Select an available Linux environment."))
            guard let record = await app.environmentRegistry.record(id: id),
                  record.kind.isWritableLayer, record.effectiveExecutionBackend == .linuxVM,
                  record.state == .active, !record.requiresRebuild,
                  let runner = FloePlatformServices.shared.linuxCommandRunner(),
                  await runner.ownsLinuxEnvironment(environmentID: id) else { throw unavailable }
            let lease = try await app.executionManagementLease(id, cancellation: token)
            let message: String
            do {
                guard let environment = lease.context.environment, environment.id == id else { throw unavailable }
                try await FloePlatformServices.shared.activateLinuxGuestWithPreparation(id: id, cancellation: token)
                message = try await process(request, environment: environment, runner: runner, token: token)
            } catch {
                await lease.finish()
                throw error
            }
            await lease.finish()
            records[id]?.message = message
            return message
        } catch {
            records[id]?.plan = nil
            if token.isCancelled || Task.isCancelled || error is CancellationError {
                records[id]?.message = t("已取消。可重新检查组件。", "Cancelled. Check components again to refresh.")
                throw CancellationError()
            }
            log(error.localizedDescription, id: id)
            let message = t("未完成。请查看详情，检查网络、软件源和剩余空间后重试。",
                            "Couldn’t finish. See details and check the connection, package sources and free space before retrying.")
            records[id]?.failed = true
            records[id]?.message = message
            throw FloeError.validationFailed(message)
        }
    }

    private func log(_ output: String, id: String) {
        let previous = records[id]?.details ?? ""
        records[id]?.details = String((previous + "\n" + LinuxSoftwareGroup.safeDetails(output)).suffix(8192))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func process(_ request: Request, environment: ToolEnvironment, runner: any LinuxCommandRunning,
                         token: CancellationToken) async throws -> String {
        let id = environment.id
        let t = IDELanguageRunText.t
        func run(_ argv: [String], timeout: TimeInterval = 120) async throws -> String {
            try token.throwIfCancelled()
            let result = try await runner.run(environmentID: id, argv: argv, workingDirectory: nil,
                                              standardInput: nil, timeout: timeout, maxOutputBytes: 128 * 1024, cancellation: token)
            try token.throwIfCancelled()
            guard result.exitCode == 0 else {
                throw FloeError.validationFailed(result.stderr.isEmpty ? "Exit \(result.exitCode)" : result.stderr)
            }
            return result.stdout
        }

        func inspect() async throws -> [String: String] {
            let names = LinuxSoftwareGroup.individual.filter { $0 != .science }.flatMap(\.packages)
            let system = try await run(["/bin/sh", "-c", LinuxSoftwareGroup.inventoryScript, "components"] + names)
            var versions = try LinuxSoftwareGroup.versions(system, names: names)
            let python = LinuxSoftwareGroup.science.packages
            let argv = LinuxGuestPythonEnvironment.activatedArgv(
                command: "python3", arguments: ["-I", "-B", "-c", LinuxSoftwareGroup.pythonInventory] + python)
            let installed = try await run(argv)
            versions.merge(try LinuxSoftwareGroup.versions(installed, names: python)) { _, new in new }
            records[id]?.versions = versions
            return versions
        }

        records[id]?.phase = t("正在检查版本…", "Checking versions…")
        let versions = try await inspect()
        let group: LinuxSoftwareGroup
        switch request {
        case .check: return t("检查完成。", "Check complete.")
        case .prepare(let selected): group = selected
        case .install(let plan): group = plan.group
        }
        let missing = group.packages.filter { versions[$0] == nil }
        let batch = LinuxSoftwareGroup.split(missing)
        if case .prepare = request, !missing.isEmpty {
            var size: (download: String?, disk: String?) = (nil, nil)
            if !batch.system.isEmpty {
                records[id]?.phase = t("正在更新软件源索引…", "Refreshing package lists…")
                _ = try await run(["/usr/bin/apt-get", "-o", "APT::Update::Error-Mode=any", "update"], timeout: 600)
                records[id]?.phase = t("正在估算所需空间…", "Estimating storage…")
                size = LinuxSoftwareGroup.estimate(try await run(LinuxSoftwareGroup.apt(.preview, packages: batch.system)))
            }
            records[id]?.plan = Plan(group: group, missing: missing, download: size.download, disk: size.disk)
            return t("请确认安装方案。", "Review the installation plan.")
        }
        if case .install(let plan) = request, plan.missing != missing {
            throw FloeError.validationFailed(t("组件已变更，请重新检查。", "Components changed. Check again."))
        }
        if !batch.system.isEmpty {
            records[id]?.phase = t("正在下载软件包…", "Downloading packages…")
            let output = try await run(LinuxSoftwareGroup.apt(.download, packages: batch.system), timeout: 900)
            log(output, id: id)
            // Avoid a user-initiated interruption between dpkg unpack and configuration.
            records[id]?.canCancel = false
            records[id]?.phase = t("正在安装，请保持 Linux 运行…", "Installing. Keep Linux running…")
            let install = try await run(LinuxSoftwareGroup.apt(.install, packages: batch.system), timeout: 900)
            log(install, id: id)
        }
        records[id]?.canCancel = true
        if !batch.python.isEmpty {
            records[id]?.phase = t("正在下载并安装 Python 包…", "Downloading and installing Python packages…")
            let packages = try FloePlatformServices.shared.languagePackageService()
            let output = try await packages.pythonFromShell(environment: environment, operation: .install(batch.python),
                                                            installDeadline: group.pythonInstallDeadline, cancellation: token)
            log(output, id: id)
        }
        records[id]?.phase = t("正在验证组件…", "Verifying components…")
        let actual = missing.isEmpty ? versions : try await inspect()
        guard group.packages.allSatisfy({ actual[$0] != nil }) else {
            throw FloeError.validationFailed(t("部分组件未安装。", "Some components are missing."))
        }
        if group == .science || group == .recommended {
            let args = ["-I", "-B", "-c", "import importlib, sys; [importlib.import_module(name) for name in sys.argv[1:]]"]
            _ = try await run(LinuxGuestPythonEnvironment.activatedArgv(command: "python3", arguments: args + LinuxSoftwareGroup.science.commands))
        }
        if group != .science {
            let commands = group == .recommended
                ? LinuxSoftwareGroup.individual.filter { $0 != .science }.flatMap(\.commands) : group.commands
            _ = try await run(["/bin/sh", "-c", LinuxSoftwareGroup.checkCommands, "verify"] + commands)
        }
        return missing.isEmpty ? t("验证已完成。", "Verification complete.") : t("安装和验证已完成。", "Installed and verified.")
    }
}
#endif
