// SPDX-License-Identifier: MPL-2.0
//
// MacProjectRecoveryModels — durable value types for Mac workspace write
// journaling, per-file/turn undo and incremental project versions.
//
// Every record binds the real `WorkspaceRecord.id` plus the physical root
// directory identity (`st_dev` / `st_ino`), so rebinding a workspace row to a
// different folder (or replacing the folder itself) invalidates old undo and
// version records instead of applying them to an unrelated tree. Paths stored
// here are always standardized workspace-relative paths; absolute host paths
// never enter receipts or model-visible summaries.

import Foundation
import Darwin
import FloeCore

// MARK: - Bilingual copy (Foundation-only)

enum MacRecoveryText {
    static var isChinese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true
    }

    static func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    static func bytes(_ count: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, count))
    }
}

// MARK: - Errors

public enum MacRecoveryError: Error, Equatable, LocalizedError, Sendable {
    case workspaceRebound
    case storeUnavailable(String)
    case invalidArguments(String)
    case pathEscapesWorkspace(String)
    case secretPath(String)
    case symlinkOrLink(String)
    case notRegularFile(String)
    case notFound(String)
    case openEditor(String)
    case locked(String)
    case revisionChanged(String)
    case baselineUnavailable(String)
    case nonUndoable(String)
    case destinationInsideWorkspace
    case destinationNotEmpty(String)
    case destinationInvalid(String)
    case alreadyExists(String)
    case unsupportedFileSystem(String)
    case corruptBlob(String)
    case tooLarge(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .workspaceRebound:
            MacRecoveryText.t(
                "项目文件夹已重新绑定或被替换，为保护当前文件，旧记录不能用于此文件夹。",
                "The project folder was rebound or replaced. Older records cannot be applied to this folder.")
        case .storeUnavailable(let reason):
            MacRecoveryText.t("恢复存储不可用：\(reason)", "Recovery storage is unavailable: \(reason)")
        case .invalidArguments(let reason):
            MacRecoveryText.t("参数无效：\(reason)", "Invalid arguments: \(reason)")
        case .pathEscapesWorkspace(let path):
            MacRecoveryText.t("“\(path)”超出工作区范围。", "“\(path)” resolves outside the workspace.")
        case .secretPath(let path):
            MacRecoveryText.t("“\(path)”属于受保护的敏感文件，已跳过。", "“\(path)” is sensitive credential material and was skipped.")
        case .symlinkOrLink(let path):
            MacRecoveryText.t("“\(path)”是链接或硬链接文件，不能安全撤销。", "“\(path)” is a symbolic link or hard-linked file and cannot be undone safely.")
        case .notRegularFile(let path):
            MacRecoveryText.t("“\(path)”不是普通文件。", "“\(path)” is not a regular file.")
        case .notFound(let path):
            MacRecoveryText.t("找不到“\(path)”。", "“\(path)” was not found.")
        case .openEditor(let path):
            MacRecoveryText.t("请先保存并关闭“\(path)”的编辑器，再执行撤销或恢复。",
                              "Save and close the editor for “\(path)” before undoing or restoring.")
        case .locked(let path):
            MacRecoveryText.t("“\(path)”正被其他应用锁定或编辑。", "“\(path)” is locked or being edited by another app.")
        case .revisionChanged(let path):
            MacRecoveryText.t("“\(path)”在确认后又发生了变化，请重新检查差异。",
                              "“\(path)” changed again after review. Review the diff again.")
        case .baselineUnavailable(let path):
            MacRecoveryText.t("未可靠捕获“\(path)”的写前原件，无法自动撤销。",
                              "The pre-write original of “\(path)” was not reliably captured, so it cannot be undone automatically.")
        case .nonUndoable(let reason):
            MacRecoveryText.t("此操作不可撤销：\(reason)", "This action cannot be undone: \(reason)")
        case .destinationInsideWorkspace:
            MacRecoveryText.t("恢复目标必须是工作区之外的独立目录。", "Restore destination must be a separate folder outside the workspace.")
        case .destinationNotEmpty(let path):
            MacRecoveryText.t("目标目录“\(path)”不为空，请选择空目录或新目录。",
                              "Destination “\(path)” is not empty. Choose an empty or new folder.")
        case .destinationInvalid(let reason):
            MacRecoveryText.t("目标目录无效：\(reason)", "Invalid destination: \(reason)")
        case .alreadyExists(let path):
            MacRecoveryText.t("“\(path)”已存在，未覆盖。", "“\(path)” already exists and was not overwritten.")
        case .unsupportedFileSystem(let path):
            MacRecoveryText.t("文件系统不支持安全原子替换：“\(path)”。", "The file system does not support safe atomic replacement for “\(path)”.")
        case .corruptBlob(let digest):
            MacRecoveryText.t("恢复内容校验失败（\(digest.prefix(12))…）。", "Recovery content failed verification (\(digest.prefix(12))…).")
        case .tooLarge(let limit):
            MacRecoveryText.t("内容超过 \(MacRecoveryText.bytes(Int64(limit))) 限制。", "Content exceeds the \(MacRecoveryText.bytes(Int64(limit))) limit.")
        }
    }
}

// MARK: - File identity & state

/// Fixed-width, Codable projection of `stat` (Swift 6 `stat` is not Sendable).
public struct MacRecoveryFileIdentity: Codable, Equatable, Sendable {
    public var device: UInt64
    public var inode: UInt64
    public var byteCount: Int64
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: Int64
    public var changedSeconds: Int64
    public var changedNanoseconds: Int64
    public var permissions: UInt16
    public var linkCount: UInt16

    public init(_ info: stat) {
        device = UInt64(info.st_dev)
        inode = UInt64(info.st_ino)
        byteCount = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        permissions = UInt16(info.st_mode & 0o777)
        linkCount = UInt16(info.st_nlink)
    }

    public var modificationTime: TimeInterval {
        TimeInterval(modifiedSeconds) + TimeInterval(modifiedNanoseconds) / 1_000_000_000
    }
}

public enum MacNonUndoableReason: Codable, Equatable, Sendable {
    case shellCommand
    case untrackedTool(String)
    case baselineNotCaptured
    case captureTooLarge(limit: Int)
    case unreadableOriginal
    case hardLinked
    case unsupportedType
    case sensitivePath
    case directoryNotEmpty

    public var title: String {
        switch self {
        case .shellCommand:
            MacRecoveryText.t("Shell 命令未保留写前原件", "Shell command did not preserve pre-write originals")
        case .untrackedTool(let tool):
            MacRecoveryText.t("“\(tool)”未保留写前原件", "“\(tool)” did not preserve pre-write originals")
        case .baselineNotCaptured:
            MacRecoveryText.t("未捕获写前原件", "Pre-write original was not captured")
        case .captureTooLarge(let limit):
            MacRecoveryText.t("原件超过 \(MacRecoveryText.bytes(Int64(limit)))，未保留副本",
                              "Original exceeded \(MacRecoveryText.bytes(Int64(limit))) and was not copied")
        case .unreadableOriginal:
            MacRecoveryText.t("原件无法读取", "Original could not be read")
        case .hardLinked:
            MacRecoveryText.t("硬链接文件不支持自动撤销", "Hard-linked files cannot be undone automatically")
        case .unsupportedType:
            MacRecoveryText.t("特殊文件类型不支持自动撤销", "Special file type cannot be undone automatically")
        case .sensitivePath:
            MacRecoveryText.t("敏感文件受保护", "Sensitive file is protected")
        case .directoryNotEmpty:
            MacRecoveryText.t("目录非空，不能随撤销移除", "Directory is not empty and cannot be removed by undo")
        }
    }
}

/// Complete pre- or post-write state of one workspace path.
public struct MacRecoveryFileState: Codable, Equatable, Sendable {
    public var exists: Bool
    public var isDirectory: Bool
    public var byteCount: Int
    public var sha256: String?
    /// Content-addressed blob in the recovery store (equals `sha256` when captured).
    public var blobID: String?
    public var identity: MacRecoveryFileIdentity?
    public var isText: Bool
    public var nonUndoableReason: MacNonUndoableReason?

    public init(
        exists: Bool,
        isDirectory: Bool = false,
        byteCount: Int = 0,
        sha256: String? = nil,
        blobID: String? = nil,
        identity: MacRecoveryFileIdentity? = nil,
        isText: Bool = false,
        nonUndoableReason: MacNonUndoableReason? = nil
    ) {
        self.exists = exists
        self.isDirectory = isDirectory
        self.byteCount = byteCount
        self.sha256 = sha256
        self.blobID = blobID
        self.identity = identity
        self.isText = isText
        self.nonUndoableReason = nonUndoableReason
    }

    public static let missing = MacRecoveryFileState(exists: false)

    public static func directory(_ identity: MacRecoveryFileIdentity? = nil) -> MacRecoveryFileState {
        MacRecoveryFileState(exists: true, isDirectory: true, identity: identity)
    }

    /// Content equality ignores inode/timestamps: a file rewritten with
    /// byte-identical contents is already at the desired revision.
    public func matchesContent(_ other: MacRecoveryFileState) -> Bool {
        exists == other.exists && isDirectory == other.isDirectory
            && byteCount == other.byteCount && sha256 == other.sha256
    }

    /// Whether this state can be materialized by undo (missing, empty
    /// directory, or captured bytes whose digest is known).
    public var isRestorable: Bool {
        if !exists || isDirectory { return true }
        return nonUndoableReason == nil && blobID != nil && sha256 != nil
    }
}

// MARK: - Write journal

public enum MacRecoveryOperation: String, Codable, Sendable {
    case create
    case write
    case append
    case patch
    case replace
    case makeDirectory
    case editorSave
    case saveCopy
    case duplicate
    case importFile
    case officeCopy

    public var title: String {
        switch self {
        case .create: MacRecoveryText.t("新建", "Created")
        case .write: MacRecoveryText.t("写入", "Wrote")
        case .append: MacRecoveryText.t("追加", "Appended")
        case .patch, .replace: MacRecoveryText.t("修改", "Edited")
        case .makeDirectory: MacRecoveryText.t("新建文件夹", "Created folder")
        case .editorSave: MacRecoveryText.t("手动保存", "Saved")
        case .saveCopy, .duplicate, .officeCopy: MacRecoveryText.t("另存副本", "Saved copy")
        case .importFile: MacRecoveryText.t("导入", "Imported")
        }
    }
}

/// Trusted caller identity for one committed write. Constructed only from
/// the host's workspace record and `ToolContext`, never from tool arguments.
public struct MacWorkspaceWriteContext: Sendable, Equatable {
    public var workspaceID: UUID
    public var conversationID: UUID?
    public var runID: UUID
    public var callID: String?
    public var tool: String
    public var operation: MacRecoveryOperation
    public var path: String

    public init(workspaceID: UUID, conversationID: UUID?, runID: UUID, callID: String?,
                tool: String, operation: MacRecoveryOperation, path: String) {
        self.workspaceID = workspaceID
        self.conversationID = conversationID
        self.runID = runID
        self.callID = callID
        self.tool = tool
        self.operation = operation
        self.path = path
    }
}

public struct MacWorkspaceWriteRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sequence: Int
    public var workspaceID: UUID
    public var rootDevice: UInt64
    public var rootInode: UInt64
    public var conversationID: UUID?
    public var runID: UUID
    public var callID: String?
    public var tool: String
    public var operation: MacRecoveryOperation
    public var path: String
    public var before: MacRecoveryFileState
    public var after: MacRecoveryFileState
    public var createdAt: Date
    public var undoneAt: Date?
    public var undoneBy: UUID?

    public var isUndone: Bool { undoneAt != nil }

    /// True when undoing this write would mutate the workspace and every
    /// required original byte is retained.
    public var isUndoable: Bool {
        guard !isUndone else { return false }
        if before.exists && !before.isRestorable { return false }
        if !after.exists { return false }
        return true
    }
}

public struct MacWorkspaceRunJournal: Codable, Equatable, Sendable {
    public static let formatVersion = 1
    public var version: Int
    public var workspaceID: UUID
    public var rootDevice: UInt64
    public var rootInode: UInt64
    public var conversationID: UUID?
    public var runID: UUID
    public var updatedAt: Date
    public var records: [MacWorkspaceWriteRecord]

    public init(workspaceID: UUID, rootDevice: UInt64, rootInode: UInt64,
                conversationID: UUID?, runID: UUID) {
        self.version = Self.formatVersion
        self.workspaceID = workspaceID
        self.rootDevice = rootDevice
        self.rootInode = rootInode
        self.conversationID = conversationID
        self.runID = runID
        self.updatedAt = Date()
        self.records = []
    }
}

// MARK: - Undo planning & results

public enum MacUndoRequest: Sendable {
    /// One specific write record.
    case record(UUID)
    /// Selected write records within one turn.
    case records([UUID], runID: UUID, conversationID: UUID?)
    /// Whole turn back to each path's first pre-write state.
    case turn(runID: UUID, conversationID: UUID?)
    /// Latest write to one path (optionally scoped to one session).
    case latestForPath(String, conversationID: UUID?)
    /// Latest writes across the whole workspace (most recent batch per path).
    case recentWorkspace(limit: Int)
}

public struct MacUntrackedActivity: Identifiable, Equatable, Sendable {
    public var id: String
    public var runID: UUID
    public var tool: String
    public var reason: MacNonUndoableReason
}

public struct MacUndoConflict: Sendable, Equatable {
    /// Post-write state the agent/tool last committed.
    public var expectedCurrent: MacRecoveryFileState
    /// Pre-write state undo wants to restore.
    public var target: MacRecoveryFileState
    /// State actually found on disk when the plan was built.
    public var current: MacRecoveryFileState
    public var baseText: String?
    public var targetText: String?
    public var currentText: String?
}

public enum MacUndoAssessment: Sendable, Equatable {
    /// Disk still holds `expectedCurrent`; restore `target` automatically.
    case ready
    /// Disk already holds `target` (e.g. repeated write or prior undo).
    case alreadyRestored
    /// Disk diverged from `expectedCurrent`; needs per-item diff confirmation.
    case conflict(MacUndoConflict)
    /// Cannot be undone automatically or safely.
    case blocked(MacRecoveryError)
}

public struct MacUndoPlanItem: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var path: String
    public var recordIDs: [UUID]
    public var toolNames: [String]
    public var latestSequence: Int
    public var expectedCurrent: MacRecoveryFileState
    public var target: MacRecoveryFileState
    public var assessment: MacUndoAssessment
}

public struct MacUndoPlan: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var workspaceID: UUID
    public var runIDs: [UUID]
    public var items: [MacUndoPlanItem]
    public var untrackedActivities: [MacUntrackedActivity]

    public var readyItems: [MacUndoPlanItem] { items.filter { $0.assessment == .ready } }
    public var conflictItems: [MacUndoPlanItem] {
        items.filter { if case .conflict = $0.assessment { return true }; return false }
    }
    public var blockedItems: [MacUndoPlanItem] {
        items.filter { if case .blocked = $0.assessment { return true }; return false }
    }
}

public enum MacUndoItemOutcome: Identifiable, Equatable, Sendable {
    case restored(path: String)
    case removedCreated(path: String, movedToTrash: Bool)
    case alreadyRestored(path: String)
    case needsConfirmation(path: String)
    case blocked(path: String, error: MacRecoveryError)
    case failed(path: String, message: String)

    public var id: String {
        switch self {
        case .restored(let p), .removedCreated(let p, _), .alreadyRestored(let p),
             .needsConfirmation(let p), .blocked(let p, _), .failed(let p, _):
            p
        }
    }

    public var path: String { id }

    public var summaryLine: String {
        switch self {
        case .restored(let path):
            MacRecoveryText.t("已恢复 \(path)", "Restored \(path)")
        case .removedCreated(let path, let trashed):
            trashed
                ? MacRecoveryText.t("已移除新建文件 \(path)（已放入废纸篓）", "Removed new file \(path) (moved to Trash)")
                : MacRecoveryText.t("已移除新建文件 \(path)", "Removed new file \(path)")
        case .alreadyRestored(let path):
            MacRecoveryText.t("已是目标版本 \(path)", "Already at target revision: \(path)")
        case .needsConfirmation(let path):
            MacRecoveryText.t("待确认冲突 \(path)", "Conflict awaiting confirmation: \(path)")
        case .blocked(let path, let error):
            MacRecoveryText.t("未撤销 \(path)：\(error.localizedDescription)", "Not undone \(path): \(error.localizedDescription)")
        case .failed(let path, let message):
            MacRecoveryText.t("撤销失败 \(path)：\(message)", "Undo failed \(path): \(message)")
        }
    }
}

public struct MacUndoResult: Sendable, Equatable {
    public var outcomes: [MacUndoItemOutcome]

    public var restoredCount: Int {
        outcomes.reduce(0) {
            if case .restored = $1 { return $0 + 1 }
            if case .removedCreated = $1 { return $0 + 1 }
            return $0
        }
    }
    public var pendingConfirmationCount: Int {
        outcomes.reduce(0) { if case .needsConfirmation = $1 { return $0 + 1 }; return $0 }
    }
    public var unresolvedCount: Int {
        outcomes.reduce(0) {
            switch $1 {
            case .needsConfirmation, .blocked, .failed: return $0 + 1
            default: return $0
            }
        }
    }
}

// MARK: - Project versions

public struct MacProjectVersionEntry: Codable, Equatable, Sendable {
    public var sha256: String
    public var byteCount: Int64
    public var permissions: UInt16
    public var isText: Bool

    public init(sha256: String, byteCount: Int64, permissions: UInt16, isText: Bool) {
        self.sha256 = sha256
        self.byteCount = byteCount
        self.permissions = permissions
        self.isText = isText
    }
}

public enum MacProjectOmissionReason: Codable, Equatable, Sendable {
    case sensitive
    case symlink
    case excludedDirectory
    case tooLarge(limit: Int64)
    case versionByteBudgetExceeded
    case unreadable
    case hardLinked
    case unsupportedType
    case changedDuringCapture

    public var title: String {
        switch self {
        case .sensitive: MacRecoveryText.t("敏感文件（密钥、凭据或配置）", "Sensitive file (keys, credentials or config)")
        case .symlink: MacRecoveryText.t("符号链接或替身", "Symbolic link or alias")
        case .excludedDirectory: MacRecoveryText.t("版本控制或构建缓存目录", "Version-control or build-cache directory")
        case .tooLarge(let limit): MacRecoveryText.t("超过单文件 \(MacRecoveryText.bytes(limit)) 上限", "Exceeds per-file \(MacRecoveryText.bytes(limit)) limit")
        case .versionByteBudgetExceeded: MacRecoveryText.t("超出单个版本总容量预算", "Exceeds per-version byte budget")
        case .unreadable: MacRecoveryText.t("无法读取", "Unreadable")
        case .hardLinked: MacRecoveryText.t("硬链接文件", "Hard-linked file")
        case .unsupportedType: MacRecoveryText.t("不支持的文件类型", "Unsupported file type")
        case .changedDuringCapture: MacRecoveryText.t("保存过程中被修改", "Changed while saving")
        }
    }
}

public struct MacProjectVersionOmission: Codable, Equatable, Sendable, Identifiable {
    public var path: String
    public var reason: MacProjectOmissionReason
    public var byteCount: Int64?

    public var id: String { path }

    public init(path: String, reason: MacProjectOmissionReason, byteCount: Int64? = nil) {
        self.path = path
        self.reason = reason
        self.byteCount = byteCount
    }
}

public struct MacProjectVersionManifest: Codable, Identifiable, Equatable, Sendable {
    public static let formatVersion = 1
    public var version: Int
    public var id: UUID
    public var workspaceID: UUID
    public var rootDevice: UInt64
    public var rootInode: UInt64
    public var name: String
    public var note: String?
    public var createdAt: Date
    public var conversationID: UUID?
    public var runID: UUID?
    public var parentVersionID: UUID?
    public var files: [String: MacProjectVersionEntry]
    public var totalBytes: Int64
    public var newBytes: Int64
    public var reusedBytes: Int64
    public var omissions: [MacProjectVersionOmission]
    public var omissionTotalCount: Int

    public var fileCount: Int { files.count }
}

public struct MacProjectVersionEstimate: Equatable, Sendable {
    public var fileCount: Int
    public var totalBytes: Int64
    public var newBytes: Int64
    public var reusedBytes: Int64
    public var newFileCount: Int
    public var reusedFileCount: Int
    public var omissions: [MacProjectVersionOmission]
    public var omissionTotalCount: Int
}

public enum MacProjectVersionChange: String, Sendable, Equatable {
    case added
    case modified
    case deleted
    case unchanged

    public var title: String {
        switch self {
        case .added: MacRecoveryText.t("新增", "Added")
        case .modified: MacRecoveryText.t("修改", "Modified")
        case .deleted: MacRecoveryText.t("删除", "Deleted")
        case .unchanged: MacRecoveryText.t("未变", "Unchanged")
        }
    }
}

public struct MacProjectVersionComparisonItem: Identifiable, Equatable, Sendable {
    public var path: String
    public var change: MacProjectVersionChange
    public var before: MacProjectVersionEntry?
    public var after: MacProjectVersionEntry?

    public var id: String { path }
}

public struct MacProjectVersionComparison: Equatable, Sendable {
    public var items: [MacProjectVersionComparisonItem]

    public var changedItems: [MacProjectVersionComparisonItem] { items.filter { $0.change != .unchanged } }
    public var addedCount: Int { items.filter { $0.change == .added }.count }
    public var modifiedCount: Int { items.filter { $0.change == .modified }.count }
    public var deletedCount: Int { items.filter { $0.change == .deleted }.count }
}

public struct MacProjectVersionRestoreResult: Sendable, Equatable {
    public var restoredFiles: Int
    public var restoredBytes: Int64
    public var omittedItems: [MacProjectVersionOmission]
}

// MARK: - Policy

public struct MacProjectRecoveryPolicy: Sendable, Equatable {
    /// Maximum size of one pre/post write snapshot retained for undo.
    public var maxSnapshotBytes: Int
    /// Maximum size of one file admitted into a project version.
    public var maxVersionFileBytes: Int64
    /// Maximum total logical bytes admitted into one project version.
    public var maxVersionTotalBytes: Int64
    /// Directory names never traversed when saving a project version.
    public var excludedDirectories: Set<String>
    /// Maximum omission rows retained in a manifest (plus total count).
    public var maxRecordedOmissions: Int

    public init(
        maxSnapshotBytes: Int = 8 * 1024 * 1024,
        maxVersionFileBytes: Int64 = 16 * 1024 * 1024,
        maxVersionTotalBytes: Int64 = 512 * 1024 * 1024,
        excludedDirectories: Set<String> = [".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", ".swiftpm"],
        maxRecordedOmissions: Int = 500
    ) {
        self.maxSnapshotBytes = maxSnapshotBytes
        self.maxVersionFileBytes = maxVersionFileBytes
        self.maxVersionTotalBytes = maxVersionTotalBytes
        self.excludedDirectories = excludedDirectories
        self.maxRecordedOmissions = maxRecordedOmissions
    }

    public static let `default` = MacProjectRecoveryPolicy()
}
