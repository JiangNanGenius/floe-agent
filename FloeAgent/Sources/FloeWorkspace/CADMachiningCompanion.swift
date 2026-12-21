// SPDX-License-Identifier: MPL-2.0
import Foundation
import Crypto
import Darwin
import FloeCore
import FloeTools

/// The single CAD machining and printing sidecar shared by the native host and
/// guarded workspace file operations. Ordinary files never enter this path.
public enum CADMachiningCompanion {
    public static func directory(forCADURL url: URL) -> URL {
        let key = SHA256.hash(data: Data(url.lastPathComponent.utf8)).map { String(format:"%02x",$0) }.joined()
        return url.deletingLastPathComponent().appendingPathComponent(".floe-machining",isDirectory:true)
            .appendingPathComponent(String(key.prefix(24)),isDirectory:true)
    }

    /// A shared lease spans an actual write/computation or open workbench.
    /// Transfers take an exclusive lease under WorkspaceFileService's existing
    /// mutation lock. The lease file stays outside the directory being moved.
    public static func storageLease(cadURL: URL, directory: URL) throws -> AnyObject {
        // Serialize acquiring the first lease with a move/delete that sees
        // no sidecar yet. Never hold the mutation lock for the editor lifetime.
        let mutation = WorkspaceMutationLocks.lock(for: cadURL)
        mutation.lock(); defer { mutation.unlock() }
        guard FileManager.default.fileExists(atPath:cadURL.path) else {
            throw WorkspaceToolError.invalidArguments(text("CAD 文档的位置已改变，请重新打开后编辑加工设置。","The CAD document moved. Reopen it before editing machining settings."))
        }
        try rejectLink(directory.deletingLastPathComponent()); try rejectLink(directory)
        let lease = try Lease(directory:directory,exclusive:false)
        guard FileManager.default.fileExists(atPath:cadURL.path) else { throw WorkspaceToolError.notFound(cadURL.lastPathComponent) }
        return lease
    }

    public static func locationGeneration(directory:URL) throws -> Data {
        let file = directory.appendingPathComponent("location-generation")
        try rejectLink(file)
        guard FileManager.default.fileExists(atPath:file.path) else { return Data() }
        guard (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 128 else { throw WorkspaceToolError.invalidArguments(text("加工资料的位置记录无效，请重新打开文档。","The machining location record is invalid. Reopen the document.")) }
        return try Data(contentsOf:file)
    }

    /// Called only while the service's root mutation lock is held. Returns
    /// false for files/packages without this companion, preserving old behavior.
    static func transferIfPresent(source:URL,destination:URL,copy:Bool,
                                  guard pathGuard:WorkspacePathGuard,
                                  mutationGuard:(@Sendable (URL)throws->Void)?,
                                  cancellation:CancellationToken?) throws -> Bool {
        let fm = FileManager.default
        guard source.pathExtension.lowercased() == "floecad" else { return false }
        let target = directory(forCADURL:destination)
        try pathGuard.assertWritable(target)
        guard let original = try existingCompanion(for: source, guard: pathGuard) else {
            try requireNoPendingOwner(source)
            if destination.pathExtension.lowercased() == "floecad" {
                try rejectLink(target.deletingLastPathComponent()); try rejectLink(target)
                guard !fm.fileExists(atPath:target.path) else { throw WorkspaceToolError.alreadyExists(destination.lastPathComponent) }
            }
            return false
        }
        guard destination.pathExtension.lowercased() == "floecad" else {
            throw WorkspaceToolError.invalidArguments(text("移动带有加工资料的 CAD 文档时，请保留 .floecad 扩展名。","Keep the .floecad extension when moving a CAD document with machining data."))
        }
        try rejectLink(target.deletingLastPathComponent()); try rejectLink(target)
        try mutationGuard?(original); try mutationGuard?(target)
        guard !fm.fileExists(atPath:target.path) else { throw WorkspaceToolError.alreadyExists(destination.lastPathComponent) }
        let first = try Lease(directory: original.path < target.path ? original : target,exclusive:true)
        let second = try Lease(directory: original.path < target.path ? target : original,exclusive:true)
        let printLock = try lockPrinting(in: original)
        defer { withExtendedLifetime((first, second, printLock)) {} }
        try cancellation?.throwIfCancelled()
        guard !fm.fileExists(atPath:destination.path), !fm.fileExists(atPath:target.path) else { throw WorkspaceToolError.alreadyExists(destination.lastPathComponent) }
        let journalDirectory = original.deletingLastPathComponent().appendingPathComponent(".transactions",isDirectory:true)
        try pathGuard.assertWritable(journalDirectory); try rejectLink(journalDirectory)
        try fm.createDirectory(at:journalDirectory,withIntermediateDirectories:true)
        let operationID = UUID().uuidString.lowercased()
        let journal = journalDirectory.appendingPathComponent(operationID+".json")
        let stage = target.deletingLastPathComponent().appendingPathComponent(".copy-"+operationID,isDirectory:true)
        let stagedCAD = destination.deletingLastPathComponent().appendingPathComponent("."+destination.lastPathComponent+".copy-"+operationID,isDirectory:true)
        try pathGuard.assertWritable(stage); try pathGuard.assertWritable(stagedCAD)
        var receipt:[String:Any] = ["formatVersion":1,"operationID":operationID,"operation":copy ? "copy":"move",
            "sourceCAD":source.path,"destinationCAD":destination.path,"sourceCompanion":original.path,"destinationCompanion":target.path]
        func record(_ state:String,_ error:String? = nil) throws {
            receipt["state"] = state; receipt["updatedAt"] = Date().timeIntervalSince1970
            if let error { receipt["error"] = error }
            try JSONSerialization.data(withJSONObject:receipt,options:[.sortedKeys]).write(to:journal,options:.atomic)
        }
        try record("prepared")
        var companionPromoted = false, cadPromoted = false
        do {
            try fm.createDirectory(at:destination.deletingLastPathComponent(),withIntermediateDirectories:true)
            try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
            if copy {
                try fm.copyItem(at:source,to:stagedCAD)
                try verifyCopy(source, stagedCAD, cancellation: cancellation)
                try fm.createDirectory(at: stage, withIntermediateDirectories: false)
                try copyEditableCompanion(original: original, stage: stage, cancellation: cancellation)
                try cancellation?.throwIfCancelled()
                try fm.moveItem(at:stage,to:target); companionPromoted = true
                try fm.moveItem(at:stagedCAD,to:destination); cadPromoted = true
            } else {
                try fm.moveItem(at:original,to:target); companionPromoted = true
                try fm.moveItem(at:source,to:destination); cadPromoted = true
            }
            try Data(operationID.utf8).write(to:target.appendingPathComponent("location-generation"),options:.atomic)
            try record("committed")
            return true
        } catch {
            let originalError = error.localizedDescription
            var recoveryErrors:[String] = []
            func recover(_ action:()throws->Void) { do { try action() } catch { recoveryErrors.append(error.localizedDescription) } }
            if copy {
                if cadPromoted { recover { try fm.removeItem(at:destination) } }
                if companionPromoted { recover { try fm.removeItem(at:target) } }
                for url in [stage,stagedCAD] where fm.fileExists(atPath:url.path) { recover { try fm.removeItem(at:url) } }
            } else {
                if cadPromoted { recover { try fm.moveItem(at:destination,to:source) } }
                if companionPromoted { recover { try fm.moveItem(at:target,to:original) } }
            }
            let details = ([originalError]+recoveryErrors).joined(separator:"; ")
            recover { try record(recoveryErrors.isEmpty ? "rolledBack":"recoveryRequired",details) }
            throw WorkspaceToolError.invalidArguments(text("CAD 与加工资料传输未完成：","CAD machining transfer failed: ")+([originalError]+recoveryErrors).joined(separator:"; ")+text("。恢复记录：",". Recovery record: ")+journal.path)
        }
    }

    /// Return only a companion owned by a native CAD package. Computing a
    /// selection fingerprint must not create any sidecar or lease file.
    static func existingCompanion(for source: URL, guard pathGuard: WorkspacePathGuard) throws -> URL? {
        let fm = FileManager.default
        guard source.pathExtension.lowercased() == "floecad" else { return nil }
        let root = directory(forCADURL: source)
        try pathGuard.assertWritable(root)
        try rejectLink(root.deletingLastPathComponent())
        try rejectLink(root)
        guard fm.fileExists(atPath: root.path) else { return nil }
        for name in ["manifest.json", "document.json"] {
            let file = source.appendingPathComponent(name)
            try rejectLink(file)
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalidPrint }
        }
        return root
    }

    private static func requireNoPendingOwner(_ source: URL) throws {
        guard source.pathExtension.lowercased() == "floecad" else { return }
        let root = directory(forCADURL: source)
        let locks = root.deletingLastPathComponent().appendingPathComponent(".locks")
        try rejectLink(locks)
        let file = locks.appendingPathComponent(root.lastPathComponent + ".lock")
        try rejectLink(file)
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try Lease(directory: root, exclusive: true)
        }
    }

    /// The caller holds the recursive workspace mutation lock. Check the UI's
    /// original selection again under the owner lease, before changing either
    /// path. Retain a verified recovery pair through recursive removal.
    static func deleteIfPresent(source: URL, guard pathGuard: WorkspacePathGuard,
                                mutationGuard: (@Sendable (URL) throws -> Void)?,
                                cancellation: CancellationToken?, verifySelection: () throws -> Void) throws -> Bool {
        guard let root = try existingCompanion(for: source, guard: pathGuard) else {
            try requireNoPendingOwner(source)
            return false
        }
        try mutationGuard?(root)
        let lease = try Lease(directory: root, exclusive: true)
        let printLock = try lockPrinting(in: root)
        defer { withExtendedLifetime((lease, printLock)) {} }
        let fm = FileManager.default
        let transactions = root.deletingLastPathComponent().appendingPathComponent(".transactions", isDirectory: true)
        try pathGuard.assertWritable(transactions)
        try rejectLink(transactions)
        let stage = transactions.appendingPathComponent("delete-" + UUID().uuidString, isDirectory: true)
        try pathGuard.assertWritable(stage)
        try mutationGuard?(stage)
        try verifySelection()
        try fm.createDirectory(at: transactions, withIntermediateDirectories: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let pair = stage.appendingPathComponent("pending", isDirectory: true)
        let backup = stage.appendingPathComponent("recovery", isDirectory: true)
        let cad = pair.appendingPathComponent(source.lastPathComponent)
        let companion = pair.appendingPathComponent(root.lastPathComponent)
        var movedCAD = false, movedCompanion = false, removing = false
        do {
            try fm.createDirectory(at: pair, withIntermediateDirectories: false)
            try cancellation?.throwIfCancelled()
            try fm.moveItem(at: root, to: companion)
            movedCompanion = true
            try fm.moveItem(at: source, to: cad)
            movedCAD = true
            try fm.copyItem(at: pair, to: backup)
            try verifyCopy(pair, backup, cancellation: cancellation)
            try Task.checkCancellation()
            try cancellation?.throwIfCancelled()
            removing = true
            try fm.removeItem(at: pair)
        } catch let failure {
            do {
                let intact = removing ? backup : pair
                if movedCompanion { try fm.moveItem(at: intact.appendingPathComponent(root.lastPathComponent), to: root) }
                if movedCAD { try fm.moveItem(at: intact.appendingPathComponent(source.lastPathComponent), to: source) }
                try fm.removeItem(at: stage)
            } catch {
                throw WorkspaceToolError.invalidArguments(text("删除未完成，请检查恢复目录 ", "Deletion was incomplete. Check the recovery folder ") + stage.path)
            }
            throw failure
        }
        do { try fm.removeItem(at: stage) }
        catch {
            throw WorkspaceToolError.invalidArguments(text("文档已移除，但恢复副本未清理完毕，请检查 ", "The document was removed. Check the remaining recovery files in ") + stage.path)
        }
        return true
    }

    private static var invalidPrint: WorkspaceToolError {
        .invalidArguments(text("打印资料缺失、已损坏或不受支持。请在原 CAD 文档中检查打印盘后重试。",
                               "Print data is missing, damaged or unsupported. Check the original CAD print plates and try again."))
    }

    /// Keep the CAD owner lease and the same manifest lock used by PrintProjectDisk.
    /// No lock file is created while inspecting an existing workspace.
    private static func lockPrinting(in root: URL) throws -> FileHandle? {
        let folder = root.appendingPathComponent("Printing", isDirectory: true)
        try rejectLink(folder)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        let fd = Darwin.open(folder.appendingPathComponent(".print.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw invalidPrint
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { throw invalidPrint }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw WorkspaceToolError.invalidArguments(text("正在更新打印盘，请稍后重试。", "The print plate is being updated. Try again shortly."))
        }
        return handle
    }

    private static func copyEditableCompanion(original: URL, stage: URL, cancellation: CancellationToken?) throws {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: original.path)
        let hasPrint = names.contains("Printing")
        if hasPrint {
            try copyPrint(from: original.appendingPathComponent("Printing"), to: stage.appendingPathComponent("Printing"),
                          cancellation: cancellation)
        }
        // Never archive the original Printing directory as part of CAM recovery.
        // A print-only sidecar legitimately has no CAM draft or calculation.
        let cam = names.filter { $0 != "Printing" && $0 != "location-generation" && $0 != ".DS_Store" }
        guard !hasPrint || !cam.isEmpty else { return }
        try prepareCopiedDraft(original: original, target: stage)
        let recovery = stage.appendingPathComponent("recovery/original-job", isDirectory: true)
        try fm.createDirectory(at: recovery, withIntermediateDirectories: true)
        for name in cam {
            try cancellation?.throwIfCancelled()
            let from = original.appendingPathComponent(name)
            try rejectLink(from)
            try fm.copyItem(at: from, to: recovery.appendingPathComponent(name))
        }
        try verifyCopy(original, recovery, excluding: Set(names).subtracting(cam), cancellation: cancellation)
    }

    /// Read only regular, independently owned files relative to a pinned
    /// directory. A manifest value never becomes an arbitrary filesystem path.
    private static func readPrintFile(_ name: String, at directory: Int32, limit: Int) throws -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalidPrint }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat(), after = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit,
              let data = try file.read(upToCount: limit + 1), data.count == info.st_size,
              fstatat(directory, name, &after, AT_SYMLINK_NOFOLLOW) == 0, after.st_ino == info.st_ino,
              after.st_dev == info.st_dev, after.st_size == info.st_size else { throw invalidPrint }
        return data
    }

    private static func copyPrint(from original: URL, to target: URL, cancellation: CancellationToken?) throws {
        typealias Row = [String: Any]
        let fd = Darwin.open(original.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw invalidPrint }
        defer { Darwin.close(fd) }
        let manifest = try readPrintFile("print.json", at: fd, limit: 512 * 1_024 - 1)
        guard let input = try JSONSerialization.jsonObject(with: manifest) as? Row,
              let project = input["projectID"] as? String, UUID(uuidString: project) != nil,
              let selected = input["plateID"] as? String, let active = UUID(uuidString: selected),
              let plates = input["plates"] as? [Row], (1...32).contains(plates.count),
              let objects = input["objects"] as? [Row], objects.count <= 200,
              let preset = input["preset"] as? String, ["generic-marlin-pla-v1", "generic-ctb-v3-v1"].contains(preset),
              let layer = input["layerHeight"] as? Double, layer.isFinite, layer > 0,
              input["cadAttached"] as? Bool == true else { throw invalidPrint }

        var assets = Set<String>()
        func collect(_ value: Any?, digest: Any? = nil) throws {
            guard let name = value as? String, name.utf8.count == 69, name.hasSuffix(".mesh"),
                  name.prefix(64).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  digest == nil || digest as? String == String(name.prefix(64)) else { throw invalidPrint }
            assets.insert(name)
        }
        // Allow only editable state. Results, delivery records, destination
        // identifiers and any future service metadata stay with the original.
        var next = input.filter { ["preset", "layerHeight", "processSettings", "machine", "meshName", "meshAsset", "cadAttached"].contains($0.key) }
        if let mesh = input["meshAsset"] {
            try collect(mesh)
            guard objects.contains(where: { ($0["meshAsset"] as? String) == (mesh as? String) &&
                ($0["plateID"] as? String).flatMap(UUID.init(uuidString:)) == active }) else { throw invalidPrint }
        }
        let id = UUID().uuidString
        next["projectID"] = id
        next["revision"] = 0
        var mapping = [UUID: String]()
        next["plates"] = try plates.map { row -> Row in
            guard let key = row["id"] as? String, let originalID = UUID(uuidString: key), mapping[originalID] == nil,
                  let name = row["name"] as? String else { throw invalidPrint }
            let replacement = UUID().uuidString
            mapping[originalID] = replacement
            return ["id": replacement, "name": name]
        }
        guard let selectedID = mapping[active] else { throw invalidPrint }
        next["plateID"] = selectedID
        var seen = Set<UUID>()
        next["objects"] = try objects.map { row -> Row in
            guard let key = row["id"] as? String, let originalID = UUID(uuidString: key), seen.insert(originalID).inserted,
                  let plate = row["plateID"] as? String, let plateID = UUID(uuidString: plate), let newPlate = mapping[plateID],
                  row["name"] is String, row["toolID"] is Int else { throw invalidPrint }
            try collect(row["meshAsset"])
            var updated = row.filter { ["name", "meshAsset", "toolID", "cadPlacement"].contains($0.key) }
            if let placement = row["cadPlacement"] {
                guard let fields = placement as? Row, let digest = fields["sourceGeometrySHA256"] as? String,
                      let rotation = fields["rotation"] as? [Double], rotation.count == 4,
                      abs(rotation.reduce(0) { $0 + $1 * $1 } - 1) < 1e-5,
                      let scale = fields["scale"] as? Double, scale.isFinite, scale > 0, fields["repair"] is Bool,
                      let prior = input["sourceSnapshot"] as? Row, digest == prior["geometrySHA256"] as? String else { throw invalidPrint }
            }
            updated["id"] = UUID().uuidString
            updated["plateID"] = newPlate
            return updated
        }
        if let value = input["sourceSnapshot"] {
            guard var source = value as? Row, source["kind"] as? String == "cad",
                  let digest = source["geometrySHA256"] as? String else { throw invalidPrint }
            try collect(source["geometryAsset"], digest: digest)
            if let placement = source["initialPlacement"] {
                guard let fields = placement as? Row, fields["sourceGeometrySHA256"] as? String == digest,
                      let prepared = fields["geometrySHA256"] as? String else { throw invalidPrint }
                try collect(fields["geometryAsset"], digest: prepared)
            }
            source["sourceOwnerID"] = id
            source["sourceDocumentID"] = "cad:" + id
            source["sourceLocator"] = "CAD/" + id
            source.removeValue(forKey: "workspaceID")
            source.removeValue(forKey: "conversationID")
            next["sourceSnapshot"] = source
        }
        let encoded = try JSONSerialization.data(withJSONObject: next, options: [.sortedKeys])
        guard encoded.count < 512 * 1_024 else { throw invalidPrint }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        var total = 0
        for name in assets.sorted() {
            try Task.checkCancellation()
            try cancellation?.throwIfCancelled()
            let bytes = try readPrintFile(name, at: fd, limit: 36_000_000)
            total += bytes.count
            let expected = SHA256.hash(data: bytes)
            guard total <= 256 * 1_024 * 1_024, bytes.count.isMultiple(of: 36),
                  expected.map({ String(format: "%02x", $0) }).joined() + ".mesh" == name else { throw invalidPrint }
            try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                for index in stride(from: 0, to: buffer.count, by: 4) {
                    guard buffer.loadUnaligned(fromByteOffset: index, as: Float.self).isFinite else { throw invalidPrint }
                }
            }
            let copied = target.appendingPathComponent(name)
            try bytes.write(to: copied, options: .withoutOverwriting)
            guard try digest(copied) == expected else { throw invalidPrint }
        }
        guard try readPrintFile("print.json", at: fd, limit: 512 * 1_024 - 1) == manifest else { throw invalidPrint }
        let saved = target.appendingPathComponent("print.json")
        try encoded.write(to: saved, options: .withoutOverwriting)
        guard try Data(contentsOf: saved) == encoded else { throw invalidPrint }
    }

    private static func prepareCopiedDraft(original:URL,target:URL) throws {
        let fm = FileManager.default
        let draft = original.appendingPathComponent("draft.json"), archive = original.appendingPathComponent("latest.floemanufacturing")
        let input = fm.fileExists(atPath:draft.path) ? draft : archive
        try rejectLink(input)
        let size = try input.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
        guard size <= 64_000_000 else { throw WorkspaceToolError.invalidArguments(text("加工资料较大，无法复制此工艺设置。","The machining input exceeds the copy size limit.")) }
        guard let envelope = try JSONSerialization.jsonObject(with:Data(contentsOf:input)) as? [String:Any],
              var study = input == draft ? envelope : envelope["study"] as? [String:Any],
              let oldID = study["id"] as? String, UUID(uuidString:oldID) != nil,
              var source = study["source"] as? [String:Any] else {
            throw WorkspaceToolError.invalidArguments(text("请先打开 CAD 并保存加工设置，再复制文档。","Open and save the CAD machining settings before copying this document."))
        }
        let newID = UUID().uuidString.lowercased(), ownerID = UUID().uuidString.lowercased()
        let origin:[String:Any] = ["formatVersion":1,"originalStudyID":oldID,"originalSource":source,"newStudyID":newID,"newSourceOwnerID":ownerID]
        study["id"] = newID; source["documentID"] = "cad:"+ownerID; study["source"] = source
        try JSONSerialization.data(withJSONObject:study,options:[.sortedKeys]).write(to:target.appendingPathComponent("draft.json"),options:.atomic)
        try JSONSerialization.data(withJSONObject:origin,options:[.sortedKeys]).write(to:target.appendingPathComponent("copy-origin.json"),options:.atomic)
    }

    private static func verifyCopy(_ source:URL,_ copy:URL,excluding: Set<String> = [],cancellation:CancellationToken?) throws {
        let fm = FileManager.default
        var traversalError: Error?
        guard let files = fm.enumerator(at:source,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],
            errorHandler: { _, error in traversalError = error; return false }) else { throw WorkspaceToolError.notFound(source.lastPathComponent) }
        var count = 0
        for case let file as URL in files {
            try cancellation?.throwIfCancelled(); count += 1
            guard count <= 10_000 else { throw WorkspaceToolError.invalidArguments("Machining companion copy file budget exceeded.") }
            let relative = String(file.path.dropFirst(source.path.count+1))
            if excluding.contains(relative) { files.skipDescendants(); continue }
            let values = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw WorkspaceToolError.invalidArguments("Machining companions cannot contain symbolic links.") }
            guard values.isRegularFile == true else { continue }
            guard try digest(file) == digest(copy.appendingPathComponent(relative)) else { throw WorkspaceToolError.invalidArguments("Machining copy verification failed: "+relative) }
        }
        if let traversalError { throw traversalError }
    }
    private static func digest(_ url:URL) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom:url); defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount:1_048_576), !data.isEmpty { hash.update(data:data) }
        return hash.finalize()
    }
    static func rejectLink(_ url:URL) throws {
        do {
            if let type = try FileManager.default.attributesOfItem(atPath:url.path)[.type] as? FileAttributeType, type == .typeSymbolicLink {
                throw WorkspaceToolError.invalidArguments(text("加工资料目录不能使用符号链接。","Machining storage cannot be a symbolic link."))
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError,NSFileReadNoSuchFileError].contains(error.code) {
            return
        }
    }

    /// Restores a previously captured CAD package and its machining/printing
    /// sidecar to their original paths without overwriting any existing item.
    /// Called under the workspace mutation lock after preflight verification;
    /// a failed second move rolls back the first so no half-pair is published.
    static func restoreDeletedPair(
        cadPayload: URL,
        companionPayload: URL?,
        destinationCAD: URL,
        expectedCombinedSHA256: String,
        guard pathGuard: WorkspacePathGuard,
        mutationGuard: (@Sendable (URL) throws -> Void)?,
        cancellation: CancellationToken? = nil
    ) throws {
        let fm = FileManager.default
        guard destinationCAD.pathExtension.lowercased() == "floecad" else {
            throw WorkspaceRecoveryError.corrupted("CAD companion entry does not target a .floecad package")
        }
        let targetCompanion = directory(forCADURL: destinationCAD)
        try pathGuard.assertWritable(destinationCAD)
        try pathGuard.assertWritable(targetCompanion)
        try rejectLink(targetCompanion.deletingLastPathComponent())
        try rejectLink(targetCompanion)
        try mutationGuard?(destinationCAD)
        try mutationGuard?(targetCompanion)
        var cadInfo = stat(), companionInfo = stat()
        guard lstat(destinationCAD.path, &cadInfo) != 0, lstat(targetCompanion.path, &companionInfo) != 0 else {
            throw WorkspaceRecoveryError.conflict(path: destinationCAD.lastPathComponent, reason: "CAD document or machining storage already exists")
        }
        // Hold the exclusive owner lease so an open machining workbench cannot
        // race the pair restoration.
        let lease = try Lease(directory: targetCompanion, exclusive: true)
        let printLock = try lockPrinting(in: targetCompanion)
        defer { withExtendedLifetime((lease, printLock)) {} }

        let store = WorkspaceRecoveryStore(rootURL: pathGuard.rootURL)
        let cadParent = destinationCAD.deletingLastPathComponent()
        let companionParent = targetCompanion.deletingLastPathComponent()
        try fm.createDirectory(at: cadParent, withIntermediateDirectories: true)
        try fm.createDirectory(at: companionParent, withIntermediateDirectories: true)
        let operationID = UUID().uuidString.lowercased()
        let stagedCAD = cadParent.appendingPathComponent(".floe-restore-" + operationID, isDirectory: true)
        let stagedCompanion = companionParent.appendingPathComponent(".floe-restore-" + operationID, isDirectory: true)
        try pathGuard.assertWritable(stagedCAD)
        try pathGuard.assertWritable(stagedCompanion)
        try fm.createDirectory(at: stagedCAD, withIntermediateDirectories: false)
        if companionPayload != nil {
            try fm.createDirectory(at: stagedCompanion, withIntermediateDirectories: false)
        }
        defer {
            try? fm.removeItem(at: stagedCAD)
            try? fm.removeItem(at: stagedCompanion)
        }
        try store.copyTree(from: cadPayload, to: stagedCAD, maximumBytes: Int64.max, cancellation: cancellation)
        if let companionPayload {
            try store.copyTree(from: companionPayload, to: stagedCompanion, maximumBytes: Int64.max, cancellation: cancellation)
        }
        let cadDigest = try WorkspaceRecoveryTreeDigest.capture(of: stagedCAD, maximumBytes: Int64.max).digest
        let combined: String
        if companionPayload != nil {
            let sidecarDigest = try WorkspaceRecoveryTreeDigest.capture(of: stagedCompanion, maximumBytes: Int64.max).digest
            combined = FloeDigest.sha256Hex(Data("cad-pair\0\(cadDigest)\0\(sidecarDigest)".utf8))
        } else {
            combined = cadDigest
        }
        guard combined == expectedCombinedSHA256 else {
            throw WorkspaceRecoveryError.corrupted("CAD pair staging digest mismatch")
        }
        try mutationGuard?(destinationCAD)
        try mutationGuard?(targetCompanion)
        guard lstat(destinationCAD.path, &cadInfo) != 0, lstat(targetCompanion.path, &companionInfo) != 0 else {
            throw WorkspaceRecoveryError.conflict(path: destinationCAD.lastPathComponent, reason: "destination appeared during restore")
        }
        var companionPromoted = false
        do {
            if companionPayload != nil {
                try fm.moveItem(at: stagedCompanion, to: targetCompanion)
                companionPromoted = true
            }
            try fm.moveItem(at: stagedCAD, to: destinationCAD)
        } catch {
            if companionPromoted {
                try? fm.moveItem(at: targetCompanion, to: stagedCompanion)
            }
            throw error
        }
    }
    private final class Lease {
        private let descriptor:Int32
        init(directory:URL,exclusive:Bool) throws {
            let folder = directory.deletingLastPathComponent().appendingPathComponent(".locks",isDirectory:true)
            try CADMachiningCompanion.rejectLink(folder)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let file = folder.appendingPathComponent(directory.lastPathComponent+".lock")
            let fileDescriptor = Darwin.open(file.path,O_CREAT|O_RDWR|O_NOFOLLOW,0o600)
            guard fileDescriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
            guard flock(fileDescriptor,(exclusive ? LOCK_EX:LOCK_SH)|LOCK_NB) == 0 else {
                let error = errno; Darwin.close(fileDescriptor)
                if error == EWOULDBLOCK { throw WorkspaceToolError.invalidArguments(CADMachiningCompanion.text("请先关闭打印或加工工作台，或等待任务完成。","Close the printing or machining workbench, or wait for the job to finish.")) }
                throw POSIXError(POSIXErrorCode(rawValue:error) ?? .EIO)
            }
            descriptor = fileDescriptor
        }
        deinit { flock(descriptor,LOCK_UN); Darwin.close(descriptor) }
    }
    private static func text(_ zh:String,_ en:String) -> String { Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh:en }
}
