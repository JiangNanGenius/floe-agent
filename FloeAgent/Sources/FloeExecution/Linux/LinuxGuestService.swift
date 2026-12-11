// FloeExecution — Linux guest backend contract (shared ARM64).
//
// Floe Linux environments run a real Debian userland inside the pinned
// shared ARM64 interpreter (ThirdParty/ARM64EMU). This file owns the
// protocol, limits and error vocabulary; `LinuxGuestCommandService` owns the
// actual VM. The app injects one service through
// `FloePlatformServices.setLinuxCommandService`.
//
// Honesty rules:
//  - `ownsLinuxEnvironment` answers for a Linux environment even while its
//    guest is stopped, so host-side package fallbacks never touch it.
//  - `supports` is true only while that guest is actually running.
//  - A guest image starts only from a manifest whose qualification record
//    says it is qualified; the 2018 demo image is never assumed to be ready.
//
// Sharing rule: one guest per environment, and the same guest serves the
// shell, localPython and localService paths for that environment. The engine
// links one process-wide slirp instance, so at most one guest runs at a time.

import Foundation
import FloeCore
import FloeTools
import FloeLinuxGPU

/// One COLD start whose resident disk resolves to a known older trusted
/// catalog image while this build's catalog default is newer. Both ids are
/// provenance (`LinuxResidentImageResolver` selected `installedImageID` from
/// the disk's own origin, `currentImageID` is the pinned catalog default),
/// never a comparison of free-form name/version text.
public struct LinuxGuestStartupImageContext: Sendable, Equatable {
    public let environmentID: String
    public let installedImageID: String
    public let currentImageID: String

    public init(environmentID: String, installedImageID: String, currentImageID: String) {
        self.environmentID = environmentID
        self.installedImageID = installedImageID
        self.currentImageID = currentImageID
    }
}

/// The app's answer for one cold start. `upgrade` means the user explicitly
/// chose the preserving rebuild: this start is refused so the rebuild runs
/// with no start lease, and the caller retries once it finishes.
public enum LinuxGuestStartupImageDecision: Sendable, Equatable {
    case useInstalled
    case upgrade
}

/// App-injected consent seam, called by `LinuxGuestRegistry` BEFORE any start
/// lease or admission. A nil handler keeps the previous behavior (focused
/// tests, non-app embeddings); the app installs the real foreground decision.
public typealias LinuxGuestStartupImageDecisionHandler =
    @Sendable (LinuxGuestStartupImageContext) async -> LinuxGuestStartupImageDecision

/// Thrown instead of booting an older guest once the user chose the preserving
/// upgrade. Deliberately NOT a `LinuxGuestError`: the generic prepare-and-retry
/// paths only retry `imageNotQualified`, so this refusal is surfaced as-is.
public struct LinuxGuestImageUpgradePending: Error, LocalizedError, Sendable, Equatable {
    public let environmentID: String
    public let installedImageID: String
    public let currentImageID: String

    public init(environmentID: String, installedImageID: String, currentImageID: String) {
        self.environmentID = environmentID
        self.installedImageID = installedImageID
        self.currentImageID = currentImageID
    }

    public var errorDescription: String? {
        FloeL10n.isChinese
            ? "正在把 Linux 环境升级到当前版本，本次启动未执行。工作区和已有文件会保留，旧运行盘也会保留以便恢复；新环境是全新的系统，旧 Linux 里安装的软件需要重新安装。升级完成后请再次启动；如果任务提示运行位置已变化，请按提示确认新的 Linux 运行位置。"
            : "Linux is upgrading to the current environment, so this start was not performed. The workspace and files are kept, and the old runtime disk is preserved for recovery; the new environment is a fresh system, so software installed inside the old Linux must be reinstalled. Start it again when the upgrade finishes. If a task reports that its runtime location changed, confirm the new Linux location when prompted."
    }
}

public enum LinuxGuestError: Error, LocalizedError, Sendable, Equatable {
    case notOwned(environmentID: String)
    case notRunning(environmentID: String)
    case imageNotQualified(environmentID: String, reason: String)
    case guestBusy(environmentID: String)
    /// The device's bounded guest admission is already used up. Reported
    /// before a VM is created; no other running guest is ever killed or
    /// stopped to make room, and nothing waits forever for a slot.
    case capacityReached(detail: String)
    /// A stop did not actually stop the VM (the engine run loop did not leave
    /// its last slice inside its budget), so the guest stays quarantined: its
    /// disk is not reused by a new VM and the reserved capacity is retained
    /// until a later stop succeeds.
    case stopFailed(environmentID: String, detail: String)
    case startFailed(String)
    case outputLimitExceeded(limit: Int)
    case timedOut(seconds: TimeInterval)
    case serviceForwardingUnavailable(String)
    case consoleUnavailable(String)
    case invalidConfiguration(String)
    /// The guest image's runner predates protocol 3 (no HELLO/CAPS answer or
    /// a lower protocol): concurrent tokens would corrupt output, so the
    /// channel fails closed until the runner component is updated.
    case runnerUpgradeRequired(required: String, found: String?)
    /// The negotiated runner predates the additive per-process environment
    /// frames (CAPS `env=1`). Secret values were NOT sent and no inline
    /// export fallback exists; the guest image component must be updated.
    case perProcessEnvironmentUnsupported(found: String?)
    /// The request asks for two harts but THIS image (kernel/firmware) has
    /// no SMP capability evidence. This is a permanent shape/image mismatch,
    /// reported immediately as an actionable error — distinct from a
    /// temporary quota shortage (which queues). A dual guest is never
    /// silently booted single; only an explicitly authorized caller accepts
    /// a single-hart downgrade.
    case smpUnsupportedByImage(environmentID: String)
    /// The requested shape can NEVER fit this device's immutable pool quota,
    /// even with no guest running (e.g. two vCPUs on a one-vCPU quota, or a
    /// 2 GiB guest on a 512 MiB pool). Distinct from a temporary shortage:
    /// queueing would wait forever, so the caller hears an actionable error.
    case shapeExceedsPoolCapacity(detail: String)
    /// The requested vCPU count is expressible by the engine but is NOT
    /// qualified for THIS release (B4 gate; the qualified ladder is stated by
    /// `GuestReleaseShapePolicy.production`, currently one to three harts).
    /// Independent of the image manifest (`smp=true` is not authority),
    /// engine SMP capability, device quota or environment variables.
    /// Explicit requests fail with this actionable error instead of booting a
    /// different shape silently; only an explicitly authorized auto plan may
    /// fall back to one hart, recorded.
    case releaseShapeUnsupported(requested: Int, maximum: Int)
    /// A *known* external workspace root could not re-establish its durable
    /// security-scoped access when the guest was about to export it. The VM
    /// is not booted: a scope-free 9P share of an unreadable folder would
    /// surface as silent I/O errors inside the guest, so the start fails
    /// closed with this actionable reason instead.
    case shareAccessUnavailable(environmentID: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .notOwned(let id):
            return "Linux guest for environment \(id) is not owned by this service"
        case .notRunning(let id):
            return "Linux environment \(id) is not running yet; start it before running guest commands"
        case .imageNotQualified(_, let reason):
            return "Linux guest image is not qualified: \(reason)"
        case .guestBusy(let id):
            return "Linux guest \(id) is already running, starting or stopping; wait for the current operation to finish"
        case .capacityReached(let detail):
            return "Linux guest capacity reached: \(detail)"
        case .stopFailed(let id, let detail):
            return "Linux guest \(id) did not stop: \(detail)"
        case .startFailed(let detail):
            return "Linux guest failed to start: \(detail)"
        case .outputLimitExceeded(let limit):
            return "Linux command output exceeded the \(limit) byte limit"
        case .timedOut(let seconds):
            return "Linux command timed out after \(Int(seconds)) seconds"
        case .serviceForwardingUnavailable(let detail):
            return "Linux service forwarding is unavailable: \(detail)"
        case .consoleUnavailable(let detail):
            return "Linux guest console is unavailable: \(detail)"
        case .invalidConfiguration(let detail):
            return "Linux guest configuration is invalid: \(detail)"
        case .runnerUpgradeRequired(let required, let found):
            let detail = found.map { " (guest reported: \($0))" } ?? " (guest runner does not answer capability negotiation)"
            return "The Linux guest runner is too old: this build requires \(required)\(detail). Update the guest image component."
        case .perProcessEnvironmentUnsupported(let found):
            let detail = found.map { " (guest reported: \($0))" } ?? " (the guest did not report per-process environment support)"
            return "This Linux guest runner does not support per-process secret environment delivery\(detail). No secret value was sent and no inline export fallback was used. Update the Linux guest image component (runner 2.1.0 or newer), then retry."
        case .smpUnsupportedByImage(let id):
            return "The Linux image for environment \(id) does not support two cores: its verified manifest does not prove SMP (the matching CONFIG_SMP kernel/firmware pair). Install or update the Linux image component (Settings → Execution environment) and retry, or start a new environment once the SMP-capable image is published; an explicit 2-core request is refused and never silently reduced to one core."
        case .shapeExceedsPoolCapacity(let detail):
            return "This device cannot run the requested guest shape: \(detail)"
        case .releaseShapeUnsupported(let requested, let maximum):
            return "This release qualifies at most \(maximum) guest core(s); \(requested) cores are not part of the qualified ladder. Choose a supported count."
        case .shareAccessUnavailable(let id, let detail):
            return "Linux guest \(id) was not started: its external workspace is no longer accessible (\(detail)); re-authorize the folder in Files"
        }
    }
}

/// A reaped timeout carrying only the command parser's already bounded output.
/// Diagnostic descriptions intentionally omit output; callers must use the
/// explicit fields through the existing sanitized tool-output path.
public struct LinuxGuestCommandTimeout: Error, LocalizedError, CustomStringConvertible,
    CustomDebugStringConvertible, Sendable, Equatable {
    public let seconds: TimeInterval
    public let partialStdout: String
    public let partialStderr: String
    public let outputTruncated: Bool

    public init(seconds: TimeInterval, partialStdout: String, partialStderr: String, outputTruncated: Bool) {
        self.seconds = seconds
        self.partialStdout = partialStdout
        self.partialStderr = partialStderr
        self.outputTruncated = outputTruncated
    }
    public var underlyingError: LinuxGuestError { .timedOut(seconds: seconds) }
    public var errorDescription: String? { underlyingError.errorDescription }
    public var description: String { errorDescription ?? "Linux command timed out" }
    public var debugDescription: String { description }
}

/// Bounds applied to every guest. The RAM ceiling is deliberately small: the
/// guest is an interpreted ARM64 machine sharing memory with the app.
public struct LinuxGuestLimits: Sendable, Equatable {
    public var defaultRAMMB: Int
    public var maxRAMMB: Int
    public var minRAMMB: Int
    /// Per-command output ceiling, and the hard ceiling callers are clamped to.
    public var defaultMaxOutputBytes: Int
    public var maxOutputBytes: Int
    /// Ceiling for the command portion of one EXEC/SPAWN envelope (working
    /// directory plus argv). Large script bodies are staged by the shell
    /// backend and never count here; this is a protocol-safety bound on the
    /// reassembled command itself, not a user-visible script size limit.
    public var maxCommandBytes: Int
    /// Ceiling for one reassembled console envelope: command bytes plus the
    /// stdin field plus framing. It exists because stdin travels the same
    /// EXEC envelope as the command; the guest runner never accepts a whole
    /// envelope above its own MAX_PAYLOAD (256 KiB), so the host pre-checks
    /// exactly that and reports an oversized stdin as a stdin problem, never
    /// as a "command exceeds" message. The tool's own stdin policy is a
    /// separate, smaller bound owned by the shell validation layer.
    public var maxEnvelopeBytes: Int
    /// Ceiling for the per-process sensitive environment block (EXECENV /
    /// OPENENV). Kept at the runner's own MAX_ENV_BYTES (64 KiB) so the host
    /// never frames an environment the pinned runner would reject; this is a
    /// separate budget from the command text and stdin.
    public var maxSensitiveEnvironmentBytes: Int
    public var defaultCommandTimeout: TimeInterval
    public var maxCommandTimeout: TimeInterval
    /// How long to wait for the guest console to answer a command.
    public var commandTimeout: TimeInterval
    /// How long to wait after an interrupt for the guest runner to close out.
    public var interruptGrace: TimeInterval
    /// How long the host serves one optional guest control request
    /// (`floe-host` bridge) before cancelling it and answering with a bounded
    /// timeout error. Deliberately shorter than the runner's own
    /// HOST_ARCHIVE_TIMEOUT_MS (300s) so the guest learns the truth from the
    /// host instead of timing out blind.
    public var hostRequestTimeout: TimeInterval
    /// Host forwarding table limit (engine FLOE_VM_MAX_HOSTFWD).
    public var maxServiceForwards: Int
    /// Upper bound on simultaneously running guest commands (guest table
    /// MAX_CONCURRENT_COMMANDS). Each command gets its own token, pipes, cwd
    /// and process group.
    public var maxConcurrentCommands: Int
    /// Upper bound on simultaneously open interactive PTY sessions (guest
    /// table MAX_CONCURRENT_SESSIONS).
    public var maxConcurrentSessions: Int
    /// Upper bound on simultaneously active guests (running VMs plus starts
    /// in flight). Per-command/session caps do not bound process memory when
    /// every environment has its own VM, so admission is counted and
    /// reserved explicitly. At least two guests must fit at `maxRAMMB` each.
    public var maxActiveGuests: Int
    /// Total guest RAM budget in MB. A start is refused before any VM is
    /// created when its reserved RAM would exceed this; running guests are
    /// never killed to make room.
    public var maxGuestRAMMB: Int
    /// How long the start path waits for the booted runner's FLOE-HELLO
    /// answer before treating it as a legacy (pre-protocol-3) runner. This is
    /// a real guest boot/negotiation budget, not a handshake timeout:
    /// `handle.start()` returns when the VM thread is launched, so a fresh
    /// interpreter boot can take tens of seconds before the runner reads the
    /// console. Default 60s, always finite; a silent runner never hangs a
    /// start. Tests override it with a small value.
    public var runnerProbeTimeout: TimeInterval

    /// Hard reassembly ceiling of the guest runner (`floe_exec.c`
    /// MAX_PAYLOAD). The host never frames an envelope above it, whatever
    /// the host-side configuration numbers say.
    public static let runnerEnvelopeBytes = 256 * 1024

    /// - Parameters:
    ///   - defaultRAMMB: default for an environment that declares no RAM
    ///     and where the advisory has no workload evidence: the 256 MiB
    ///     floor covers ordinary shell work. The GuestResourceAdvisory
    ///     recommends a larger shape from declared workload signals; the
    ///     device pool bucket (512 MiB on ≤4 GB devices) is the fleet
    ///     ceiling, not a per-VM default. Changing this is a policy change,
    ///     not proof of the cause of the historical ~182 MiB guest.
    ///   - maxRAMMB: per-VM ceiling matching the approved ladder (2 GiB).
    public init(
        defaultRAMMB: Int = 256,
        maxRAMMB: Int = 2048,
        minRAMMB: Int = 96,
        defaultMaxOutputBytes: Int = 256 * 1024,
        maxOutputBytes: Int = 1024 * 1024,
        maxCommandBytes: Int = 32 * 1024,
        maxEnvelopeBytes: Int = 256 * 1024,
        maxSensitiveEnvironmentBytes: Int = 64 * 1024,
        defaultCommandTimeout: TimeInterval = 300,
        maxCommandTimeout: TimeInterval = 1800,
        commandTimeout: TimeInterval = 300,
        interruptGrace: TimeInterval = 2,
        hostRequestTimeout: TimeInterval = 240,
        maxServiceForwards: Int = 16,
        maxConcurrentCommands: Int = 8,
        maxConcurrentSessions: Int = 4,
        maxActiveGuests: Int = 4,
        maxGuestRAMMB: Int = 1536,
        runnerProbeTimeout: TimeInterval = 60
    ) {
        self.defaultRAMMB = defaultRAMMB
        self.maxRAMMB = maxRAMMB
        self.minRAMMB = minRAMMB
        self.defaultMaxOutputBytes = defaultMaxOutputBytes
        self.maxOutputBytes = maxOutputBytes
        // The guest runner never reassembles an envelope beyond its own
        // MAX_PAYLOAD (256 KiB), and every command is an envelope, so BOTH
        // bounds are pinned inside the runner ceiling: a custom host number
        // can never advertise more than the guest will accept. Staged large
        // scripts are unaffected — they never ride the envelope.
        self.maxCommandBytes = max(1024, min(Self.runnerEnvelopeBytes, maxCommandBytes))
        self.maxEnvelopeBytes = max(self.maxCommandBytes, min(Self.runnerEnvelopeBytes, maxEnvelopeBytes))
        // The runner's MAX_ENV_BYTES is 64 KiB and its block is a field in
        // the 256 KiB envelope, so both the runner bound and the envelope
        // bound apply.
        self.maxSensitiveEnvironmentBytes = max(
            1024,
            min(Self.runnerEnvelopeBytes, maxSensitiveEnvironmentBytes)
        )
        self.defaultCommandTimeout = defaultCommandTimeout
        self.maxCommandTimeout = maxCommandTimeout
        self.commandTimeout = commandTimeout
        self.interruptGrace = interruptGrace
        self.hostRequestTimeout = max(1, min(600, hostRequestTimeout))
        self.maxServiceForwards = maxServiceForwards
        self.maxConcurrentCommands = max(1, min(32, maxConcurrentCommands))
        self.maxConcurrentSessions = max(1, min(8, maxConcurrentSessions))
        self.maxActiveGuests = max(1, min(16, maxActiveGuests))
        self.maxGuestRAMMB = max(2 * minRAMMB, min(8 * 1024, maxGuestRAMMB))
        self.runnerProbeTimeout = max(0.2, min(60, runnerProbeTimeout))
    }

    public static let standard = LinuxGuestLimits()

    public func clampedRAMMB(_ requested: Int?) -> Int {
        max(minRAMMB, min(maxRAMMB, requested ?? defaultRAMMB))
    }

    public func clampedOutputBytes(_ requested: Int?) -> Int {
        max(1024, min(maxOutputBytes, requested ?? defaultMaxOutputBytes))
    }

    /// Legacy bounded clamp. UNCHANGED semantics for the internal control and
    /// preparation callers that state their own budgets (SPAWN/KILL/ALIVE
    /// control exchanges, service starts, provisioning); it is no longer the
    /// EXEC execution-deadline path. `maxCommandTimeout` (1800) must never be
    /// used to synthesize "unlimited" — unlimited is the absence of a host
    /// watchdog, not a cap.
    public func clampedTimeout(_ requested: TimeInterval?) -> TimeInterval {
        let value = requested.flatMap { $0.isFinite ? $0 : nil } ?? defaultCommandTimeout
        return max(1, min(maxCommandTimeout, value))
    }

    /// Resolves the EXEC execution deadline under the default-unlimited
    /// policy. `.unlimited` is returned as-is (the pinned guest runner has no
    /// duration field; the host simply arms no watchdog). A finite deadline
    /// keeps its exact value under the documented 1-second guest floor and
    /// checked host representability; an invalid finite value fails safe to
    /// the policy default instead of inventing a surprise kill. No product
    /// duration cap is applied here.
    public func executionDeadline(_ requested: ShellExecutionDeadline) -> ShellExecutionDeadline {
        switch requested {
        case .unlimited:
            return .unlimited
        case .seconds(let value):
            guard value.isFinite, value > 0,
                  value <= ShellExecutionDeadline.maximumRepresentableSeconds else {
                return .unlimited
            }
            return .seconds(max(1, value))
        }
    }
}

/// One virtio-9p share exported into the guest. The guest mounts these with
/// `mount -t 9p -o trans=virtio <tag> <mountpoint>`; the tag is the mount tag.
public struct LinuxGuestShare: Sendable, Hashable {
    /// Maximum virtio-9p shares the pinned engine supports.
    public static let maximumShares = 4
    public static let environmentTag = "floe-env"
    public static let workspaceTag = "workspace"
    public static let cacheTag = "floe-cache"

    public var tag: String
    public var hostDirectory: URL

    public init(tag: String, hostDirectory: URL) {
        self.tag = tag
        self.hostDirectory = hostDirectory
    }
}

/// Guest mount points for the two Floe shares. These are part of the contract
/// with the guest runner (`FloeAgent/LinuxGuest/runner/floe_exec.c`), which
/// mounts `floe-env` at `/floe/env` and `workspace` at `/workspace` before it
/// reads commands; changing them requires changing both sides together.
public enum LinuxGuestMountPoint {
    public static let environment = "/floe/env"
    public static let workspace = "/workspace"
    public static let sharedCache = "/floe/cache"
}

/// Maps host paths to guest paths using the environment's 9p shares. Every
/// host path handed to the guest (cwd, entry script, log file, Python target)
/// goes through this type, so the guest never receives a host path and the
/// host never accepts a guest path outside a declared share.
public struct LinuxGuestPathMap: Sendable {
    private let entries: [(host: String, guest: String)]

    public init(shares: [LinuxGuestShare]) {
        var entries: [(host: String, guest: String)] = []
        for share in shares {
            let host = share.hostDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            let guest: String
            switch share.tag {
            case LinuxGuestShare.environmentTag: guest = LinuxGuestMountPoint.environment
            case LinuxGuestShare.workspaceTag: guest = LinuxGuestMountPoint.workspace
            case LinuxGuestShare.cacheTag: guest = LinuxGuestMountPoint.sharedCache
            default: guest = "/floe/" + share.tag
            }
            entries.append((host, guest))
        }
        // Longest host prefix wins so a share nested under another one still
        // maps to its own mount point.
        self.entries = entries.sorted { $0.host.count > $1.host.count }
    }

    /// Guest path for a host path inside one of the shares, nil otherwise.
    /// `..` components are rejected instead of normalized into an escape.
    public func guestPath(forHostPath path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        guard !path.split(separator: "/").contains("..") else { return nil }
        let host = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        for entry in entries {
            if host == entry.host { return entry.guest }
            if host.hasPrefix(entry.host + "/") {
                return entry.guest + String(host.dropFirst(entry.host.count))
            }
        }
        return nil
    }

    /// Host URL for a guest path under one of the mount points, nil otherwise.
    public func hostPath(forGuestPath path: String) -> URL? {
        guard !path.split(separator: "/").contains("..") else { return nil }
        for entry in entries {
            if path == entry.guest { return URL(fileURLWithPath: entry.host, isDirectory: true) }
            if path.hasPrefix(entry.guest + "/") {
                let relative = String(path.dropFirst(entry.guest.count + 1))
                return URL(fileURLWithPath: entry.host, isDirectory: true).appendingPathComponent(relative)
            }
        }
        return nil
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// Guest root of the environment write layer, when the descriptor shares it.
    public var environmentGuestRoot: String? {
        entries.first { $0.guest == LinuxGuestMountPoint.environment }?.guest
    }

    /// Guest root of the workspace, when the descriptor shares it.
    public var workspaceGuestRoot: String? {
        entries.first { $0.guest == LinuxGuestMountPoint.workspace }?.guest
    }
}

/// Encodes environment variables as a raw `env KEY=VALUE …` prefix. Keys and
/// values are validated so an environment dictionary can never smuggle NULs
/// or framing bytes into a guest command line.
public enum LinuxGuestEnvironmentEncoding {
    public static func argv(_ variables: [String: String]) -> [String]? {
        let allowed = variables.filter { key, value in
            guard !value.contains("\u{0}") else { return false }
            guard let first = key.first, first.isLetter || first == "_" else { return false }
            return key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }
        guard !allowed.isEmpty else { return nil }
        return allowed.keys.sorted().map { "\($0)=\(allowed[$0]!)" }
    }
}

/// Optional capability for services that can map host paths to their guest
/// shares. `exec.localPython` and the shell use it to hand the guest a cwd and
/// Python target instead of a macOS path the guest cannot see.
public protocol LinuxGuestPathMapping: Sendable {
    func linuxGuestPathMap(environmentID: String) async -> LinuxGuestPathMap?
}

/// One host→guest TCP/UDP service forward through slirp. A guest service
/// (localService) becomes reachable on the host loopback address.
public struct LinuxGuestServiceForward: Sendable, Hashable {
    public var hostAddress: String
    public var hostPort: UInt16
    public var guestPort: UInt16
    public var isUDP: Bool

    public init(hostAddress: String = "127.0.0.1", hostPort: UInt16, guestPort: UInt16, isUDP: Bool = false) {
        self.hostAddress = hostAddress
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.isUDP = isUDP
    }
}

/// Everything the guest runtime needs to know about one Floe environment.
/// The app resolves this from the environment registry; a descriptor exists
/// only for environments explicitly declared as Linux guests.
public struct LinuxGuestEnvironmentDescriptor: Sendable {
    public var id: String
    /// Container owner (conversation or workspace UUID string) for ownership
    /// checks and diagnostics; never a credential or a path.
    public var ownerID: String?
    /// Task/run that requested the guest when one is known. Guest sessions
    /// record it so stop-by-task can release exactly its own guest.
    public var taskID: String?
    /// Writable environment layer, shared as the guest's persistent data dir.
    public var writableDirectory: URL?
    /// virtio-9p shares, in deterministic order (tag naming is the app's).
    public var shares: [LinuxGuestShare]
    /// Identifier of the guest image manifest (bios/kernel/rootfs).
    public var imageID: String
    /// Keeps Linux ownership while a resident origin cannot be resolved.
    /// Start/status must surface this failure, never fall back to another base.
    public var imageResolutionFailure: String?
    public var ramMB: Int?
    /// vCPUs granted by the resource pool (1 or 2). nil defaults to one hart;
    /// the registry sets this from the pool lease/admission at start time.
    /// A dual value is only valid for an image with SMP capability evidence.
    public var vcpus: Int?
    /// Networking is opt-in: the engine has one process-wide slirp instance,
    /// so only one network-enabled guest can exist at a time.
    public var networkEnabled: Bool
    public var serviceForwards: [LinuxGuestServiceForward]

    public init(
        id: String,
        ownerID: String? = nil,
        taskID: String? = nil,
        writableDirectory: URL? = nil,
        shares: [LinuxGuestShare] = [],
        imageID: String,
        imageResolutionFailure: String? = nil,
        ramMB: Int? = nil,
        vcpus: Int? = nil,
        networkEnabled: Bool = false,
        serviceForwards: [LinuxGuestServiceForward] = []
    ) {
        self.id = id
        self.ownerID = ownerID
        self.taskID = taskID
        self.writableDirectory = writableDirectory
        self.shares = shares
        self.imageID = imageID
        self.imageResolutionFailure = imageResolutionFailure
        self.ramMB = ramMB
        self.vcpus = vcpus
        self.networkEnabled = networkEnabled
        self.serviceForwards = serviceForwards
    }
}

/// A held host-side access lease for a descriptor's 9P shares. The app
/// implements this with iOS security-scoped bookmarks: an external workspace
/// folder is only reachable while its scope is held, and a plain path is not
/// durable across relaunches. The registry holds one lease per boot for
/// exactly as long as the VM may touch the shares and releases it after the
/// VM is confirmed stopped (and its runtime disk/slot work finished).
///
/// A reference type on purpose: copies all refer to the same hold, and
/// `release()` runs the underlying stop exactly once. Transfer, failure and
/// quarantine paths may each call it without risking an unbalanced second
/// `stopAccessingSecurityScopedResource`.
public final class LinuxGuestShareAccessLease: @unchecked Sendable {
    private let lock = NSLock()
    private var releaseAction: (@Sendable () -> Void)?

    public init(release: @escaping @Sendable () -> Void) {
        self.releaseAction = release
    }

    /// Ends the hold once; later calls are no-ops.
    public func release() {
        lock.lock()
        let action = releaseAction
        releaseAction = nil
        lock.unlock()
        action?()
    }
}

/// App-injected source of Linux guest descriptors. Returning nil means the
/// environment is not a Linux guest this service owns (native environments
/// stay native). Implementations must keep returning the descriptor while the
/// guest is stopped: the shell relies on ownership to avoid host-layer writes.
public protocol LinuxGuestEnvironmentProviding: Sendable {
    func linuxGuestEnvironment(id: String) async -> LinuxGuestEnvironmentDescriptor?

    /// Optional durable access for the descriptor's shares, acquired by the
    /// registry once per boot before the shares are first used and released
    /// only after the VM is confirmed stopped. The app returns a lease when a
    /// share is an external, security-scoped folder (iOS resolves those
    /// through a bookmark; a bare path has no authority after relaunch).
    /// Throwing is reserved for a *known* external workspace whose durable
    /// grant cannot be re-established: booting anyway would export a folder
    /// the host cannot read, so the start fails with that typed error instead.
    /// A provider without durable share access — focused tests, host tools —
    /// keeps the nil default and the previous behavior.
    func acquireShareAccess(
        environmentID: String,
        descriptor: LinuxGuestEnvironmentDescriptor
    ) async throws -> LinuxGuestShareAccessLease?
}

public extension LinuxGuestEnvironmentProviding {
    func acquireShareAccess(
        environmentID: String,
        descriptor: LinuxGuestEnvironmentDescriptor
    ) async throws -> LinuxGuestShareAccessLease? { nil }
}

/// A guest image manifest. `qualified` alone is never trusted: a startable
/// image must also carry a qualification record (`qualificationRun` plus a
/// SHA-512 digest for every artifact), and the resolver hashes the actual
/// bytes before the registry starts the guest. A user-edited `qualified: true`
/// without matching digests is reported as unqualified.
///
/// Capability declarations (`smp_capable`, `smpCapable` or
/// `capabilities.smp`) live in this verbatim manifest and are lifted into the
/// Runtime v2 manifest by `RuntimeV2ImageStore.declaredCapabilities`; the
/// pool's image gate reads them to admit a second hart. `smp_capable: true`
/// is therefore an IMAGE claim that its own kernel/firmware are the verified
/// CONFIG_SMP pair — it is never inferred from the engine, and an image
/// assembled from the reworked pair must be built with `--smp-capable`
/// (`build-guest-image.sh` only accepts it next to real `SMP-BUILD.txt`
/// multi-hart evidence).
public struct LinuxGuestImageArtifact: Sendable, Equatable, Codable {
    public enum Role: String, Codable, Sendable {
        case bios
        case kernel
        case initrd
        case disk
        /// The standalone guest runner used to upgrade an existing persistent
        /// disk in place. Deliberately distinct from `disk`: the runner is a
        /// small executable with its own size/digest records, and reusing the
        /// disk role would collide with the base-disk checks and with the
        /// environment disk it is copied into.
        case runner
    }

    public var role: Role
    public var path: String
    public var sha512: String
    public var bytes: Int64

    public init(role: Role, path: String, sha512: String, bytes: Int64) {
        self.role = role
        self.path = path
        self.sha512 = sha512
        self.bytes = bytes
    }
}

/// Provenance of a guest image. Distributing an image is a separate decision
/// from running one locally: a GPL-derived guest userland needs its source and
/// build configuration to be published, so the official download entry only
/// accepts an image whose manifest carries this record *and* whose archive
/// digest is pinned by this build.
public struct LinuxGuestImageProvenance: Sendable, Equatable, Codable {
    public var sourceURL: String?
    public var buildConfigurationURL: String?
    public var license: String?
    /// False unless the corresponding source and license obligations are
    /// published for exactly this image.
    public var distributionAllowed: Bool

    public init(
        sourceURL: String? = nil,
        buildConfigurationURL: String? = nil,
        license: String? = nil,
        distributionAllowed: Bool = false
    ) {
        self.sourceURL = sourceURL
        self.buildConfigurationURL = buildConfigurationURL
        self.license = license
        self.distributionAllowed = distributionAllowed
    }
}

/// Device support of the exact verified kernel/initrd/userspace image.
/// Older manifests omit this record and retain their fixed-memory CPU path.
public struct LinuxGuestImageDeviceCapabilities: Sendable, Equatable, Codable {
    public var onlineMemory: Bool?
    public var vulkanGPU: Bool?
    public var localDisplay: Bool?
    /// Optional verified graphics declaration. Missing in older manifests; a
    /// present but internally invalid declaration must reject the image
    /// instead of advertising a feature without artifact evidence.
    public var graphics: LinuxGraphicsCapabilities?
    /// The verified image carries both the virtio-media guest module and the
    /// installed `floe-codec` client. Absent in older manifests means the
    /// machine is created with no video device and reports an honest
    /// unavailable status.
    public var videoAcceleration: Bool?

    public init(onlineMemory: Bool? = nil, vulkanGPU: Bool? = nil, localDisplay: Bool? = nil,
                graphics: LinuxGraphicsCapabilities? = nil, videoAcceleration: Bool? = nil) {
        self.onlineMemory = onlineMemory
        self.vulkanGPU = vulkanGPU
        self.localDisplay = localDisplay
        self.graphics = graphics
        self.videoAcceleration = videoAcceleration
    }

    /// Validated declaration; nil when absent or invalid.
    public var verifiedGraphics: LinuxGraphicsCapabilities? {
        guard let graphics, graphics.isValid else { return nil }
        return graphics
    }
}

public struct LinuxGuestImage: Sendable, Equatable, Codable {
    public var id: String
    public var biosPath: String
    public var kernelPath: String?
    public var initrdPath: String?
    public var diskPath: String?
    public var diskReadWrite: Bool
    public var cmdline: String?
    public var qualified: Bool
    public var qualificationEvidence: String?
    /// Identifier of the qualification run that produced the digests below
    /// (workflow run URL or id). Required for a startable image.
    public var qualificationRun: String?
    /// SHA-512 bound artifact list. Required for a startable image.
    public var artifacts: [LinuxGuestImageArtifact]?
    public var provenance: LinuxGuestImageProvenance?
    /// Optional standalone runner binary (`path` relative to the image
    /// directory, `sha512`, `bytes`) plus the exact CAPS payload it answers
    /// (e.g. "runner=2.0.0 protocol=3 maxCommands=8 maxSessions=4 net=up";
    /// the `net=` field is the runner's first-boot network state, see
    /// `LinuxGuestNetworkStatus`). When
    /// present, an environment whose persistent disk still boots an older
    /// runner is upgraded in-guest from these verified bytes — never by
    /// wiping the disk.
    public var runnerArtifact: LinuxGuestImageArtifact?
    public var runnerCapabilities: String?
    /// Exact predecessor base images an existing environment disk may have
    /// been cloned from. Absent in older manifests (nil = no adoption).
    public var compatibleOrigins: [LinuxGuestCompatibleDiskOrigin]?
    public var deviceCapabilities: LinuxGuestImageDeviceCapabilities?

    public init(
        id: String,
        biosPath: String,
        kernelPath: String? = nil,
        initrdPath: String? = nil,
        diskPath: String? = nil,
        diskReadWrite: Bool = true,
        cmdline: String? = nil,
        qualified: Bool = false,
        qualificationEvidence: String? = nil,
        qualificationRun: String? = nil,
        artifacts: [LinuxGuestImageArtifact]? = nil,
        provenance: LinuxGuestImageProvenance? = nil,
        runnerArtifact: LinuxGuestImageArtifact? = nil,
        runnerCapabilities: String? = nil,
        compatibleOrigins: [LinuxGuestCompatibleDiskOrigin]? = nil,
        deviceCapabilities: LinuxGuestImageDeviceCapabilities? = nil
    ) {
        self.id = id
        self.biosPath = biosPath
        self.kernelPath = kernelPath
        self.initrdPath = initrdPath
        self.diskPath = diskPath
        self.diskReadWrite = diskReadWrite
        self.cmdline = cmdline
        self.qualified = qualified
        self.qualificationEvidence = qualificationEvidence
        self.qualificationRun = qualificationRun
        self.artifacts = artifacts
        self.provenance = provenance
        self.runnerArtifact = runnerArtifact
        self.runnerCapabilities = runnerCapabilities
        self.compatibleOrigins = compatibleOrigins
        self.deviceCapabilities = deviceCapabilities
    }

    /// The declared artifact paths with their roles, in manifest order.
    public var declaredArtifacts: [(role: LinuxGuestImageArtifact.Role, path: String)] {
        var result: [(LinuxGuestImageArtifact.Role, String)] = [(.bios, biosPath)]
        if let kernelPath { result.append((.kernel, kernelPath)) }
        if let initrdPath { result.append((.initrd, initrdPath)) }
        if let diskPath { result.append((.disk, diskPath)) }
        // The standalone runner is a declared, verified artifact too. When the
        // manifest already carries an explicit runner digest entry the path is
        // listed once; otherwise the runnerArtifact record is the digest.
        if let runnerArtifact,
           !(artifacts?.contains { $0.role == .runner && $0.path == runnerArtifact.path } ?? false) {
            result.append((.runner, runnerArtifact.path))
        }
        return result
    }

    /// Artifact URL for a declared path. Relative paths resolve inside the
    /// image directory (the portable, distributable form); absolute paths are
    /// kept for locally built images and must still verify inside the
    /// directory. Nothing is normalized out of the image directory silently:
    /// the verifier rejects escapes.
    public func artifactURL(_ path: String, imageDirectory: URL) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return imageDirectory.appendingPathComponent(path)
    }

    public func artifactDigest(role: LinuxGuestImageArtifact.Role) -> LinuxGuestImageArtifact? {
        if let matched = artifacts?.first(where: { $0.role == role }) { return matched }
        // The standalone runner carries its own digest record. Requiring a
        // duplicate entry in `artifacts` would create two sources of truth for
        // the same bytes, so the runnerArtifact record is authoritative when
        // no explicit runner entry exists.
        if role == .runner, let runnerArtifact { return runnerArtifact }
        return nil
    }

    /// Structural qualification check: `qualified`, a named qualification run,
    /// a digest for every declared artifact, and existing regular files. The
    /// digest bytes themselves are verified by `LinuxGuestImageVerifier`,
    /// which knows the image root; this function must not be used alone as
    /// proof that an image is startable.
    /// Typed structural/contract issue. Every branch is a typed case so a
    /// missing artifact or a path problem is never a bare string carrying the
    /// host path, and callers can classify recovery.
    public func qualificationIssue(
        imageDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> LinuxImageVerificationIssue? {
        if !qualified {
            let evidence = qualificationEvidence?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .structural(detail:
                "no modern Linux qualification run has passed (\(evidence?.isEmpty == false ? evidence! : "no evidence recorded"))"
            )
        }
        let run = qualificationRun?.trimmingCharacters(in: .whitespacesAndNewlines)
        if run?.isEmpty != false {
            return .structural(detail: "manifest claims qualified but records no qualification run id")
        }
        guard let artifacts, !artifacts.isEmpty else {
            return .structural(detail:
                "manifest claims qualified but carries no artifact digests; import the image through a verified archive"
            )
        }
        for declared in declaredArtifacts {
            guard let digest = artifactDigest(role: declared.role) else {
                return .noDigest(role: declared.role.rawValue)
            }
            if digest.path != declared.path {
                return .structural(detail: "\(declared.role.rawValue) digest path does not match the manifest path")
            }
            let normalized = digest.sha512.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.count != 128 || normalized.contains(where: { !$0.isHexDigit }) {
                return .structural(detail: "\(declared.role.rawValue) digest is not a SHA-512 hex string")
            }
            if digest.bytes <= 0 {
                return .structural(detail: "\(declared.role.rawValue) digest records no size")
            }
        }
        if let imageDirectory {
            // Containment first: a declared `..` component or an absolute
            // path outside the image directory is an escape, not merely a
            // missing file.
            let root = imageDirectory.resolvingSymlinksInPath().standardizedFileURL
            for declared in declaredArtifacts {
                if declared.path.contains("\u{0}") {
                    return .pathContainsNUL
                }
                if declared.path.split(separator: "/").contains("..") {
                    return .artifactEscapes(role: declared.path)
                }
                let resolved = artifactURL(declared.path, imageDirectory: imageDirectory)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
                if resolved.path != root.path, !resolved.path.hasPrefix(root.path + "/") {
                    return .artifactEscapes(role: declared.path)
                }
            }
        }
        for declared in declaredArtifacts {
            let url: URL
            if let imageDirectory {
                url = artifactURL(declared.path, imageDirectory: imageDirectory)
            } else {
                url = URL(fileURLWithPath: declared.path)
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                return .artifactMissing(role: declared.role.rawValue)
            }
        }
        if let graphics = deviceCapabilities?.graphics {
            let issues = graphics.issues()
            if !issues.isEmpty {
                return .structural(detail:
                    "graphics capabilities are invalid: " + issues.map(\.description).joined(separator: "; "))
            }
        }
        if let runnerFailure = runnerUpgradeContractFailure() {
            return .structural(detail: runnerFailure)
        }
        for origin in compatibleOrigins ?? [] {
            let originID = origin.imageID.trimmingCharacters(in: .whitespacesAndNewlines)
            let originDigest = origin.artifactSHA512.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if originID.isEmpty || originID.contains("/") || originID.contains("\u{0}") {
                return .structural(detail: "compatible disk origin records an invalid image id")
            }
            if originDigest.count != 128 || originDigest.contains(where: { !$0.isHexDigit }) {
                return .structural(detail:
                    "compatible disk origin for \(originID) is not a SHA-512 hex string"
                )
            }
            if origin.artifactBytes <= 0 {
                return .structural(detail: "compatible disk origin for \(originID) records no size")
            }
        }
        return nil
    }

    /// Message bridge for the typed contract. Retained for callers that only
    /// need a user-facing reason; it never carries a host path.
    public func qualificationFailure(
        imageDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        qualificationIssue(imageDirectory: imageDirectory, fileManager: fileManager)?.message
    }

    /// Structural contract for the optional standalone runner upgrade
    /// artifact: a distinct `runner` role (never `disk`), an agreed duplicate
    /// digest entry if the manifest carries one, and a `runnerCapabilities`
    /// payload that declares protocol 3 or newer. Absent in older manifests,
    /// which stay valid.
    private func runnerUpgradeContractFailure() -> String? {
        guard let runnerArtifact else { return nil }
        if runnerArtifact.role != .runner {
            return "runner upgrade artifact declares role '\(runnerArtifact.role.rawValue)'; it must be the distinct 'runner' role, never 'disk'"
        }
        if let duplicate = artifacts?.first(where: { $0.role == .runner }) {
            let duplicateDigest = duplicate.sha512.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let runnerDigest = runnerArtifact.sha512.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if duplicate.path != runnerArtifact.path
                || duplicate.bytes != runnerArtifact.bytes
                || duplicateDigest != runnerDigest {
                return "runner upgrade artifact and its runner digest entry disagree"
            }
        }
        let capabilities = runnerCapabilities?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if capabilities.isEmpty {
            return "manifest declares a runner upgrade artifact but no runnerCapabilities payload; an in-guest upgrade would have nothing to verify"
        }
        let declaresProtocol = capabilities.split(separator: " ").contains { field in
            guard field.hasPrefix("protocol=") else { return false }
            return (Int(field.dropFirst("protocol=".count)) ?? 0) >= LinuxGuestFraming.requiredProtocol
        }
        if !declaresProtocol {
            return "runnerCapabilities '\(capabilities)' does not declare protocol \(LinuxGuestFraming.requiredProtocol) or newer"
        }
        return nil
    }

    /// The cmdline the guest must boot with. The Floe runner is injected as
    /// the guest init; a manifest that only configures console/root gets it
    /// appended so a qualified image always enters the command channel. If the
    /// manifest already names an init, it is left untouched (verified images
    /// must point at the runner).
    public var effectiveCmdline: String {
        LinuxGuestBootArguments.commandLine(
            base: cmdline,
            runnerPath: Self.runnerGuestPath,
            epoch: Int64(Date().timeIntervalSince1970)
        )
    }

    /// Absolute guest path of the injected Floe runner.
    public static let runnerGuestPath = "/usr/local/bin/floe-exec"
}

/// Resolves guest image ids to manifests. The app supplies a file-backed
/// implementation; tests supply in-memory images.
public protocol LinuxGuestImageResolving: Sendable {
    func linuxGuestImage(id: String) async -> LinuxGuestImage?
    /// Root the manifest paths are relative to / contained in. nil means the
    /// resolver cannot verify digests (in-memory test images).
    var imageRoot: URL? { get }
    /// nil when the resolver cannot verify digests; otherwise the reason the
    /// image must not start (missing artifact, digest mismatch, path escape).
    func linuxGuestImageVerificationFailure(id: String) async -> String?
}

public extension LinuxGuestImageResolving {
    var imageRoot: URL? { nil }
    func linuxGuestImageVerificationFailure(id: String) async -> String? { nil }
}

/// File-backed image catalog: `<root>/<id>/manifest.json`. The resolver is an
/// actor because verification hashes the artifacts once per changed file and
/// caches the result; nothing is bundled by default because no qualified
/// modern guest image exists yet.
public actor FileLinuxGuestImageResolver: LinuxGuestImageResolving {
    public nonisolated let root: URL
    private let verifier: LinuxGuestImageVerifier

    public init(root: URL, verifier: LinuxGuestImageVerifier = LinuxGuestImageVerifier()) {
        self.root = root
        self.verifier = verifier
    }

    public nonisolated var imageRoot: URL? { root }

    public func linuxGuestImage(id: String) async -> LinuxGuestImage? {
        let manifest = root.appendingPathComponent(id, isDirectory: true).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifest) else { return nil }
        return try? JSONDecoder().decode(LinuxGuestImage.self, from: data)
    }

    public func linuxGuestImageVerificationFailure(id: String) async -> String? {
        guard let image = await linuxGuestImage(id: id) else {
            return "no guest image manifest for id '\(id)'"
        }
        let directory = root.appendingPathComponent(id, isDirectory: true)
        return await verifier.verificationFailure(image: image, imageDirectory: directory)
    }

    /// Drops cached digest verification for one image (after import/removal).
    public func invalidate(id: String) async {
        await verifier.invalidate(id: id)
    }
}

/// One interactive guest session's state as seen by the host.
public struct LinuxGuestSessionInfo: Sendable, Equatable {
    public var sessionID: String
    public var alive: Bool
    public var exitCode: Int32?
    /// Recoverable session failure (e.g. the unread-output overflow): the
    /// session ended deliberately and the owner can reconnect to continue.
    public var failure: String?

    public init(sessionID: String, alive: Bool, exitCode: Int32? = nil, failure: String? = nil) {
        self.sessionID = sessionID
        self.alive = alive
        self.exitCode = exitCode
        self.failure = failure
    }
}

/// One exclusive lifecycle transaction on a shared guest service: a hard
/// restart holds the environment from before its stop until after its
/// replacement start is registered and verified. The token identifies the
/// transaction that owns the registry's existing per-environment lifecycle
/// lock; only the transaction's own stop/start calls may pass it, so a direct
/// start, execute, terminal or shape change cannot slip into the stop → start
/// window (it is refused with `guestBusy`).
public struct LinuxGuestLifecycleTransaction: Sendable, Equatable {
    public var environmentID: String
    /// Owner token minted by the shared service; opaque to callers.
    public var token: UInt64

    public init(environmentID: String, token: UInt64) {
        self.environmentID = environmentID
        self.token = token
    }
}

/// Lifecycle surface layered on top of `LinuxCommandRunning`. The package UI
/// and shell consume the command protocol; the app uses this to start, stop
/// and delete the guest that owns an environment.
public struct LinuxGuestInitialResetReceipt: Sendable, Equatable {
    public var imageID: String
    public var environmentIDs: [String]
    public init(imageID: String, environmentIDs: [String]) {
        self.imageID = imageID; self.environmentIDs = environmentIDs
    }
}

/// Live online-memory state of the shared machine. The three quantities stay
/// deliberately distinct and are never conflated: `desiredMiB` is the
/// persisted target the user chose, `effectiveMiB` is the machine's current
/// native budget, and `pluggedMiB` is the size the guest driver has actually
/// attached so far (device truth — NOT the guest's usable MemTotal, and never
/// reported as the target). A shrink requested while projects run stays
/// pending: `desiredMiB` sits below `effectiveMiB` until the final project
/// closes, so `pendingShrink` is true.
public struct LinuxSharedMemoryStatus: Sendable, Equatable {
    public var desiredMiB: Int
    public var effectiveMiB: Int
    public var pluggedMiB: Int?
    public var pendingShrink: Bool

    public init(desiredMiB: Int, effectiveMiB: Int, pluggedMiB: Int?, pendingShrink: Bool) {
        self.desiredMiB = desiredMiB
        self.effectiveMiB = effectiveMiB
        self.pluggedMiB = pluggedMiB
        self.pendingShrink = pendingShrink
    }
}

public protocol LinuxGuestControlling: Sendable {
    func sharedGuestConfiguration() async -> LinuxGuestLifecycleConfig?
    func configureSharedGuest(_ configuration: LinuxGuestLifecycleConfig) async throws
    func stopSharedGuest() async
    func sharedMachinePhase() async -> LinuxSharedMachinePhase?
    func sharedStartupStatus() async -> LinuxSharedStartupStatus?
    /// Live online-memory truth (desired/effective/plugged) for the settings
    /// surface; nil when the runtime has no shared online-memory device.
    func sharedMemoryStatus() async -> LinuxSharedMemoryStatus?
    func sharedGPUStatus() async -> ARM64GPUBudget?
    /// Live video truth; nil when the shared machine is powered off.
    func sharedVideoStatus() async -> ARM64VideoStatus?
    /// Apply the hardware-only/native-software policy between file sessions.
    func setSharedVideoNativeSoftware(_ enabled: Bool) async throws
    func stopSharedGuest(allowing observedActivities: [LinuxGuestActivityDetail]) async throws -> [String]
    func restoreInitialState(imageID: String,
        prepareForReset: @escaping @Sendable () async throws -> Void) async throws -> LinuxGuestInitialResetReceipt
    func rebuildPreservingData(imageID: String) async throws -> LinuxResidentRecoveryReceipt
    func rebuildPreservingData(imageID: String, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt
    func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt?
    func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard
    func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket?
    func rebuildPreservingData(imageID: String, repairTicket: LinuxResidentRepairTicket, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt
    func preferredGuestConfiguration(environmentID: String) async -> LinuxGuestLifecycleConfig?
    /// Starts the environment's guest. Returns false when this service does
    /// not own the environment (native environments are untouched). Throws
    /// with an honest reason when the guest cannot start.
    func startGuest(environmentID: String, taskID: String?) async throws -> Bool
    /// Starts the guest with an explicit typed shape (an explicit lifecycle
    /// start/restart): the descriptor is built carrying exactly `shape`'s
    /// vCPU/RAM request and admitted strictly under the release gate. A
    /// backend that cannot carry the shape throws instead of clamping it.
    /// nil `shape` is identical to `startGuest(environmentID:taskID:)`.
    func startGuest(
        environmentID: String,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool
    /// Per-launch states of every guest this service owns, with the actual
    /// granted shape. Used by the lifecycle manager to read back what the
    /// runtime really granted instead of trusting the request.
    func runtimeStates() async -> [LinuxGuestRuntimeState]
    /// Stops (and destroys) the guest; safe to call for any environment.
    /// Waits for the engine run loop to actually exit and reports running
    /// state truthfully the whole time (isRunning stays true until the VM
    /// thread left its last slice). A later startGuest works immediately
    /// after stopGuest returns.
    func stopGuest(environmentID: String) async
    /// Stops the guest and discards its runtime state while preserving the
    /// environment's persistent disk and shares. Resetting one environment
    /// never touches another environment's guest, disks or forwards; the
    /// next startGuest boots the same image and disk fresh.
    func resetGuest(environmentID: String) async
    /// Releases guest state before the environment's data is deleted.
    func deleteGuest(environmentID: String) async
    func guestIsRunning(environmentID: String) async -> Bool
    /// VERIFIED repair of this environment's durable guest disk after a stop
    /// that could not save its delta: the preserved bytes are proven
    /// (provenance + content) and captured into the environment delta before
    /// the repair exclusion lifts. Refuses while a guest is running. Throws
    /// with the honest reason when the bytes cannot be proven or no repair
    /// exclusion exists; nothing is deleted and the quarantine is preserved.
    func restoreRepair(environmentID: String) async throws -> RuntimeV2Store.RepairResolutionReport
    /// Image/last-error state for honest UI and shell output.
    func guestStatus(environmentID: String) async -> LinuxGuestStatus
    /// Stops guests started by this task id (task ownership teardown).
    func stopGuests(taskID: String) async
    /// Environment ids currently holding guest capacity: running sessions,
    /// starts in flight and stop-quarantined survivors. The heavy-runtime
    /// arbiter's activity probe consumes this (not `guestIsRunning`), because
    /// a starting or quarantined VM has no running vCPU yet still owns real
    /// memory and its disk.
    func environmentsWithGuestActivity() async -> [String]
    /// Verified activity/ownership facts for every environment holding guest
    /// capacity. The arbiter uses these to tell a logical run's own
    /// disposable tool guest from work that needs an explicit user decision.
    func guestActivityDetails() async -> [LinuxGuestActivityDetail]
    /// Scoped release of a logical run's OWN transient tool guest for that
    /// run's continuation. Revalidates ownership and transience inside the
    /// registry and refuses (never destroys) anything that stopped being
    /// transient; see `LinuxGuestRegistry.releaseTransientGuest`.
    func releaseTransientGuest(
        environmentID: String,
        expectedOwnerRunID: String
    ) async -> LinuxGuestTransientReleaseOutcome

    // MARK: exclusive lifecycle transaction (hard restart)

    /// Begins an exclusive stop → start transaction for one environment on
    /// the shared service. The production Linux runtime service holds the
    /// registry's existing per-environment lifecycle lock for the whole
    /// transaction: while it is held, a direct start, guest command,
    /// terminal or shape change is refused (`guestBusy`) instead of
    /// preempting the restart. Returns nil when the backend cannot hold an
    /// environment across the window; the lifecycle manager then keeps its
    /// per-call ordering (and still verifies the granted shape afterwards).
    func beginLifecycleTransaction(
        environmentID: String
    ) async throws -> LinuxGuestLifecycleTransaction?
    /// Releases a transaction token. A stale token is ignored; the
    /// environment's quarantine, when the stop never confirmed, is preserved.
    func endLifecycleTransaction(_ transaction: LinuxGuestLifecycleTransaction) async
    /// Stops the environment's actual instance under the transaction's
    /// ownership: no second lock acquisition, same destructive body and
    /// truthful quarantine semantics as an explicit stop. The caller still
    /// verifies the stop through the read-only probes.
    func stopForLifecycleTransaction(_ transaction: LinuxGuestLifecycleTransaction) async
    /// Starts the replacement instance under the transaction's ownership,
    /// carrying the explicit typed shape. Refuses when the transaction no
    /// longer owns the environment or an external stop was registered.
    func startForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool
    /// Runs ONE bounded ordered stage command on the transaction-owned
    /// guest's console channel. The transaction token is the authority: the
    /// call is admitted WITHOUT re-acquiring the environment lifecycle lock
    /// (so the ordered soft-restart sequence cannot deadlock on the lease it
    /// holds), while every direct/external command is refused for the whole
    /// transaction window. Backends without the seam refuse honestly.
    func runForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        argv: [String],
        timeout: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult
    /// Submits the orderly guest poweroff (`<poweroffPath> -f`) on the
    /// transaction-owned guest and reports which boundary was observed: the
    /// actual instance leaving (`.poweredOff`), the guest answering
    /// (`.refused`/`.completedWithoutPoweringOff`), or no boundary inside
    /// the deadline (`.unconfirmed` — an unknown outcome, never a force
    /// reset). Throws when the transaction no longer owns the environment.
    func requestOrderlyPoweroffForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        poweroffPath: String,
        deadline: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestSoftRestartPoweroffOutcome
    /// Host→guest port forwarding for a running guest.
    func forwardService(environmentID: String, forward: LinuxGuestServiceForward) async throws
    func removeServiceForward(environmentID: String, forward: LinuxGuestServiceForward) async

    // MARK: interactive sessions (shell.*)

    /// Opens an interactive PTY session inside the guest. `sessionID` is the
    /// shell session identity used by exchange/close/signal.
    func openSession(
        environmentID: String,
        sessionID: String,
        argv: [String],
        workingDirectory: String?,
        columns: Int,
        rows: Int
    ) async throws
    /// Reads buffered terminal output; returns nil output when nothing
    /// arrived before `waitMs` and the session is still alive.
    func readSession(
        sessionID: String,
        maxBytes: Int,
        waitMs: Int
    ) async -> (output: Data, info: LinuxGuestSessionInfo)?
    func writeSession(sessionID: String, text: String) async throws
    func signalSession(sessionID: String, signal: LinuxGuestSessionSignal) async
    func resizeSession(sessionID: String, columns: Int, rows: Int) async
    func closeSession(sessionID: String) async
    func sessionInfo(sessionID: String) async -> LinuxGuestSessionInfo?
}

public extension LinuxGuestControlling {
    func sharedGuestConfiguration() async -> LinuxGuestLifecycleConfig? { nil }
    func stopSharedGuest() async {}
    func sharedMachinePhase() async -> LinuxSharedMachinePhase? { nil }
    func sharedStartupStatus() async -> LinuxSharedStartupStatus? { nil }
    func sharedMemoryStatus() async -> LinuxSharedMemoryStatus? { nil }
    func sharedGPUStatus() async -> ARM64GPUBudget? { nil }
    func sharedVideoStatus() async -> ARM64VideoStatus? { nil }
    func setSharedVideoNativeSoftware(_ enabled: Bool) async throws {
        throw LinuxGuestError.invalidConfiguration("This runtime does not support video acceleration")
    }
    func stopSharedGuest(allowing observedActivities: [LinuxGuestActivityDetail]) async throws -> [String] {
        throw LinuxGuestError.invalidConfiguration("This backend cannot verify shared-machine power off")
    }
    func configureSharedGuest(_ configuration: LinuxGuestLifecycleConfig) async throws {
        throw LinuxGuestError.invalidConfiguration("This runtime does not use shared resource settings")
    }
    func restoreInitialState(imageID: String,
        prepareForReset: @escaping @Sendable () async throws -> Void) async throws -> LinuxGuestInitialResetReceipt {
        throw LinuxGuestError.invalidConfiguration("This runtime does not support restoring its initial state")
    }
    func restoreInitialState(imageID: String) async throws -> LinuxGuestInitialResetReceipt {
        try await restoreInitialState(imageID: imageID, prepareForReset: {})
    }
    func rebuildPreservingData(imageID: String) async throws -> LinuxResidentRecoveryReceipt {
        throw LinuxResidentRecoveryError.unsupported
    }
    func rebuildPreservingData(imageID: String, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        try await rebuildPreservingData(imageID: imageID)
    }
    func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt? { nil }
    func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard { throw LinuxResidentRecoveryError.unsupported }
    func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket? { nil }
    func rebuildPreservingData(imageID: String, repairTicket: LinuxResidentRepairTicket, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt { throw LinuxResidentRecoveryError.unsupported }
    func preferredGuestConfiguration(environmentID: String) async -> LinuxGuestLifecycleConfig? { nil }
    /// Default explicit-shape start: nil shape forwards to the shape-less
    /// start; a non-nil shape is refused honestly by a backend that cannot
    /// carry it, never silently reduced. The production Linux runtime service
    /// overrides this to merge the shape into the start descriptor.
    func startGuest(
        environmentID: String,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool {
        guard let shape else {
            return try await startGuest(environmentID: environmentID, taskID: taskID)
        }
        throw LinuxGuestError.invalidConfiguration(
            "this guest backend cannot start an explicit shape (\(shape.vcpus.count) vCPU, \(shape.memory.mb) MiB); refusing instead of booting a different guest"
        )
    }

    /// Default: a controller that does not publish per-launch states reports
    /// none; the concrete Linux runtime service overrides it with real session truth.
    func runtimeStates() async -> [LinuxGuestRuntimeState] { [] }

    /// Default: a controller that does not model capacity reports none. The
    /// production Linux runtime service overrides this with the registry's real
    /// reservation set.
    func environmentsWithGuestActivity() async -> [String] { [] }

    /// Default: no ownership facts. The arbiter then treats every reported
    /// guest as conflicting work — the safe direction.
    func guestActivityDetails() async -> [LinuxGuestActivityDetail] { [] }

    /// Default: scoped transient release is not supported, so the caller
    /// falls back to the explicit conflict decision. The production service
    /// overrides this.
    func releaseTransientGuest(
        environmentID: String,
        expectedOwnerRunID: String
    ) async -> LinuxGuestTransientReleaseOutcome {
        .refused(reason: "this Linux guest service does not support scoped transient release")
    }

    /// Default: no repair substrate, so the resolution refuses honestly
    /// instead of pretending. The production Linux runtime service overrides this
    /// with the Runtime v2 verified restore.
    func restoreRepair(environmentID: String) async throws -> RuntimeV2Store.RepairResolutionReport {
        throw LinuxGuestError.invalidConfiguration(
            "this Linux guest backend does not support environment disk repair"
        )
    }

    /// Default: this backend cannot hold an environment across a whole
    /// restart transaction, so the manager keeps its per-call ordering. The
    /// production Linux runtime service overrides this with the registry's real
    /// per-environment lifecycle ownership.
    func beginLifecycleTransaction(
        environmentID: String
    ) async throws -> LinuxGuestLifecycleTransaction? {
        nil
    }

    /// Default: nothing to release when no transaction was ever begun. The
    /// production service overrides this.
    func endLifecycleTransaction(_ transaction: LinuxGuestLifecycleTransaction) async {}

    /// Default: a per-call stop. Only reached for a backend whose
    /// `beginLifecycleTransaction` returned a transaction, which the default
    /// never does; the production service overrides this.
    func stopForLifecycleTransaction(_ transaction: LinuxGuestLifecycleTransaction) async {
        await stopGuest(environmentID: transaction.environmentID)
    }

    /// Default: a per-call explicit-shape start. Only reached for a backend
    /// whose `beginLifecycleTransaction` returned a transaction, which the
    /// default never does; the production service overrides this.
    func startForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool {
        try await startGuest(
            environmentID: transaction.environmentID, taskID: taskID, shape: shape
        )
    }

    /// Default: no transaction-scoped command seam, so the ordered soft
    /// restart refuses honestly instead of slipping a stage command past the
    /// lease. The production Linux runtime service overrides this.
    func runForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        argv: [String],
        timeout: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        throw LinuxGuestError.invalidConfiguration(
            "this Linux guest backend cannot run ordered commands under a lifecycle transaction"
        )
    }

    /// Default: no orderly-poweroff observation seam. The production Linux runtime
    /// service overrides this with the liveness-raced poweroff boundary.
    func requestOrderlyPoweroffForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        poweroffPath: String,
        deadline: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestSoftRestartPoweroffOutcome {
        throw LinuxGuestError.invalidConfiguration(
            "this Linux guest backend cannot observe an orderly guest poweroff"
        )
    }
}

/// First-boot network state the runner reports in its capability answer
/// (`net=up|partial|down`, see LinuxGuest/runner/floe_net.h). `up` means the
/// interface, default route and resolver file were applied and one resolver
/// in the runner's ordered plan (slirp's own 10.0.2.3 alias first) answered a
/// bounded query; `partial` means the interface is configured but no resolver
/// answered; `down` means the interface could not be configured. A runner
/// that predates the field reports nothing and is reported as `nil`
/// (unknown), never as ready.
public enum LinuxGuestNetworkStatus: String, Sendable, Equatable, CaseIterable {
    case up
    case partial
    case down

    /// Parses the `net=` field out of a FLOE-CAPS payload. Unknown or missing
    /// values return nil so a legacy runner is never mistaken for a working
    /// network.
    public static func from(capabilities: String?) -> LinuxGuestNetworkStatus? {
        guard let capabilities else { return nil }
        for field in capabilities.split(separator: " ") where field.hasPrefix("net=") {
            return LinuxGuestNetworkStatus(rawValue: String(field.dropFirst("net=".count)))
        }
        return nil
    }

    /// Only `up` is a working network. `partial` is deliberately not ready:
    /// package managers will fail with name-resolution errors.
    public var isReady: Bool { self == .up }

    /// Honest, non-alarming diagnostic. Localized UI text is separate.
    public var diagnostic: String? {
        switch self {
        case .up: return nil
        case .partial:
            return "the guest interface and route are up but DNS did not answer; apt/pip/npm will fail with name-resolution errors"
        case .down:
            return "the guest network interface could not be configured; apt/pip/npm and guest git fetches will not work"
        }
    }
}

/// Runtime status for diagnostics and honest UI states.
public struct LinuxGuestStartupFailure: Error, LocalizedError, Sendable, Equatable, Codable {
    public enum Reason: String, Sendable, Codable {
        case imageVerification, engineStartup, bootFailed, controlInterrupted
        case noResponse, incompleteResponse, rejectedResponse, malformedResponse, protocolMismatch
    }

    public enum BootStage: String, Sendable, Codable {
        case proc, sys, dev, devpts, memoryOnlinePolicy, kernelModule, disk
        case bindBase, readonlyBase, controlTTY, kernelPanic, other, ready
    }

    public enum Progress: String, Sendable, Codable, CaseIterable {
        case preparing, engine, firmware, kernel, drivers, disk, supervisor

        public var label: String {
            switch self {
            case .preparing: FloeL10n.bilingual(chinese: "检查磁盘和启动文件", english: "Checking disk and boot files")
            case .engine: FloeL10n.bilingual(chinese: "初始化虚拟机", english: "Initializing the virtual machine")
            case .firmware: FloeL10n.bilingual(chinese: "启动固件", english: "Starting firmware")
            case .kernel: FloeL10n.bilingual(chinese: "启动 Linux 内核", english: "Starting the Linux kernel")
            case .drivers: FloeL10n.bilingual(chinese: "加载 Linux 驱动", english: "Loading Linux drivers")
            case .disk: FloeL10n.bilingual(chinese: "挂载 Linux 磁盘", english: "Mounting the Linux disk")
            case .supervisor: FloeL10n.bilingual(chinese: "等待 Linux 就绪", english: "Waiting for Linux to become ready")
            }
        }
    }

    public let reason: Reason
    public let imageID: String
    public var attempt: Int?
    public var bootID: UUID?
    public var generation: UInt64?
    public var bootStage: BootStage?
    public var progress: Progress?
    public var elapsedSeconds: Int?
    public var reportedProtocol: Int?
    public var responseExit: Int32?
    public var engineCode: Int32?
    public var stopConfirmed: Bool?
    public var bootArtifactSHA256: [String: String]?
    public var vcpus: Int?
    public var memoryMiB: Int?
    public var gpuMemoryMiB: Int?
    public var compatibilityMode: Bool?
    public var extendedForDiskProgress: Bool?

    public var errorDescription: String? {
        switch reason {
        case .imageVerification:
            FloeL10n.bilingual(chinese: "Linux 镜像校验失败。请在‘管理运行环境’中修复镜像。", english: "Linux image verification failed. Repair the image in Manage Runtime Environment.")
        case .engineStartup, .bootFailed:
            FloeL10n.bilingual(chinese: "Linux 启动失败。请查看启动诊断。", english: "Linux failed to boot. See the startup diagnostics for details.")
        case .controlInterrupted:
            FloeL10n.bilingual(chinese: "Linux 启动时连接中断。请重试启动。", english: "The connection to Linux closed during startup. Try starting it again.")
        case .noResponse:
            FloeL10n.bilingual(chinese: "Linux 启动超时。请查看启动诊断。", english: "Linux startup timed out. See the startup diagnostics for details.")
        case .incompleteResponse, .rejectedResponse, .malformedResponse:
            FloeL10n.bilingual(chinese: "Linux 未能完成启动确认。请查看启动诊断。", english: "Linux did not complete its startup check. See the startup diagnostics for details.")
        case .protocolMismatch:
            FloeL10n.bilingual(chinese: "当前 Linux 镜像与此版本不兼容。请在‘管理运行环境’中检查镜像更新。", english: "This Linux image is incompatible with the app. Check for an image update in Manage Runtime Environment.")
        }
    }
}

public struct LinuxGuestStatus: Sendable, Equatable {
    public var environmentID: String
    public var running: Bool
    public var imageID: String?
    public var ramMB: Int?
    public var startedAt: Date?
    public var lastError: String?
    /// Image state independent of any start attempt, so the UI can explain an
    /// unqualified/missing image before the user tries to start the guest.
    public var imageInstalled: Bool?
    public var imageVerificationFailure: String?
    public var imageDistributable: Bool?
    /// Set by the last resetGuest/stopGuest: describes exactly what the
    /// operation affected (this environment only; disks preserved on reset).
    public var lastResetSharedImpact: String?
    /// Guests currently holding an admission slot (running VMs plus starts in
    /// flight), and the RAM reserved by them. Reported so the UI can explain
    /// a capacity refusal without guessing; nil when the service did not
    /// report capacity.
    public var activeGuestCount: Int?
    public var reservedGuestRAMMB: Int?
    /// Start requests currently waiting in the admission queue (Runtime v2:
    /// at most four VMs run and further requests queue instead of failing).
    /// nil when the service has no queue.
    public var queuedGuestCount: Int?
    /// First-boot network state reported by the running runner. nil means the
    /// runner did not report one (older runner) — an unknown state, not a
    /// working one.
    public var networkStatus: LinuxGuestNetworkStatus?
    /// Non-nil when the environment disk's logical capacity was grown (or
    /// already grew) but the in-guest ext4 filesystem could not be extended
    /// to match. The guest still runs at its previous filesystem capacity;
    /// the UI exposes this as a repair/update state instead of pretending the
    /// full disk is available.
    public var diskResizeFailure: String?
    /// Recorded disk-recovery exclusion, independent of whether Linux is
    /// powered on. nil means the backend cannot inspect this fact.
    public var diskRepairRequired: Bool?
    /// Structured startup evidence, separate from image and disk repair state.
    public var startupFailure: LinuxGuestStartupFailure?

    public init(
        environmentID: String,
        running: Bool,
        imageID: String? = nil,
        ramMB: Int? = nil,
        startedAt: Date? = nil,
        lastError: String? = nil,
        imageInstalled: Bool? = nil,
        imageVerificationFailure: String? = nil,
        imageDistributable: Bool? = nil,
        lastResetSharedImpact: String? = nil,
        activeGuestCount: Int? = nil,
        reservedGuestRAMMB: Int? = nil,
        networkStatus: LinuxGuestNetworkStatus? = nil,
        diskResizeFailure: String? = nil,
        queuedGuestCount: Int? = nil,
        diskRepairRequired: Bool? = nil,
        startupFailure: LinuxGuestStartupFailure? = nil
    ) {
        self.environmentID = environmentID
        self.running = running
        self.imageID = imageID
        self.ramMB = ramMB
        self.startedAt = startedAt
        self.lastError = lastError
        self.imageInstalled = imageInstalled
        self.imageVerificationFailure = imageVerificationFailure
        self.imageDistributable = imageDistributable
        self.lastResetSharedImpact = lastResetSharedImpact
        self.activeGuestCount = activeGuestCount
        self.reservedGuestRAMMB = reservedGuestRAMMB
        self.networkStatus = networkStatus
        self.diskResizeFailure = diskResizeFailure
        self.queuedGuestCount = queuedGuestCount
        self.diskRepairRequired = diskRepairRequired
        self.startupFailure = startupFailure
    }
}

/// One cumulative CPU-time sample for the host thread that executes emulator
/// slices. The metrics sampler turns two samples into a host-side CPU fraction
/// (a proxy for vCPU usage). Wall time uses a monotonic clock.
public struct LinuxGuestEmulatorCPUSample: Sendable, Equatable {
    public let cpuNanos: UInt64
    public let wallNanos: UInt64

    public init(cpuNanos: UInt64, wallNanos: UInt64) {
        self.cpuNanos = cpuNanos
        self.wallNanos = wallNanos
    }
}

/// Low-level guest console byte pipe. Implemented by the Linux runtime bridge; the
/// command channel and tests depend on this seam only.
public protocol LinuxGuestConsoleTransport: Sendable {
    func write(_ bytes: [UInt8]) async throws
    func close() async
    /// Console output chunks in order. A single consumer iterates it.
    func output() async -> AsyncStream<Data>
}

/// The fallback kernel has no RTC. Supply a fresh wall clock at each boot so
/// HTTPS and package signature dates use the device's time, not the image date.
/// The guest PID1 consumes this numeric parameter before accepting commands.
enum LinuxGuestBootArguments {
    static func commandLine(base: String?, runnerPath: String, epoch: Int64) -> String {
        let configured = base ?? "console=hvc0 root=/dev/vda rw loglevel=4"
        var fields = configured.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.hasPrefix("floe.epoch=") }
        if !fields.contains(where: { $0.hasPrefix("init=") }) {
            fields.append("init=" + runnerPath)
        }
        fields.append("floe.epoch=" + String(epoch))
        return fields.joined(separator: " ")
    }
}

/// The production Linux runtime service is the only `LinuxCommandRunning`
/// implementation whose `run`/`openSession` path reaches
/// `LinuxGuestCommandChannel` (through `LinuxGuestRegistry`). Adopting
/// this marker lets `LinuxGuestShellBackend` deliver a scoped sensitive
/// environment ticket through that existing signature; any other backend is
/// refused before a command runs instead of silently dropping the values.
extension LinuxGuestCommandService: LinuxGuestSensitiveEnvironmentDelivering {}
