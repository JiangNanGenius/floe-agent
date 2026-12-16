// FloeApp — Device-wide font library shared by every Floe workspace.

#if canImport(UIKit)
import Foundation
import CoreText
import CryptoKit
import FloeCore
import FloeExecution
import FloeModels
import FloeTools
import FloeWorkspace

struct ManagedFontRecord: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let fileName: String
    let displayName: String
    let familyNames: [String]
    let postScriptNames: [String]
    let byteCount: Int64
}

/// Real CoreText registration verification, shared by the bundled and the
/// device font stores.
///
/// `CTFontManagerCreateFontDescriptorsFromURL` parses a font file; it returns
/// descriptors for a file that was never registered for this process.
/// Treating those descriptors as proof of success is exactly how a failed CJK
/// registration stayed invisible while the engine rendered every Chinese
/// glyph as a tofu box. The only reliable check is that the process resolves
/// the font's declared PostScript name back to that same font.
enum CoreTextFontRegistration {
    /// `kCTFontManagerErrorAlreadyRegistered`: a duplicate registration, not a
    /// defect.
    static let alreadyRegisteredCode = 105

    enum Outcome: Equatable {
        case registered
        case alreadyRegistered
        case failed
    }

    private static func errorCode(_ error: Unmanaged<CFError>?) -> Int? {
        guard let error else { return nil }
        return ((error.takeRetainedValue() as Error) as NSError).code
    }

    /// The PostScript names a font file declares (parse-only, no registration).
    static func declaredPostScriptNames(at url: URL) -> [String] {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL)
                as? [CTFontDescriptor] else { return [] }
        return descriptors.compactMap {
            CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String
        }.filter { !$0.isEmpty }
    }

    /// True when this process resolves `name` to a font with exactly that
    /// PostScript name. A missing font resolves to a fallback (or nil), never
    /// to the requested name, so a merely parseable file can not satisfy this.
    static func resolves(postScriptName name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let font = CTFontCreateWithNameAndOptions(name as CFString, 12, nil,
                                                  CTFontOptions.preventAutoActivation)
        return (CTFontCopyPostScriptName(font) as String)
            .caseInsensitiveCompare(name) == .orderedSame
    }

    /// Classifies one registration attempt against real resolution.
    static func outcome(registered: Bool,
                        error: Unmanaged<CFError>?,
                        url: URL) -> (Outcome, String?) {
        let names = declaredPostScriptNames(at: url)
        if let resolved = names.first(where: resolves(postScriptName:)) {
            let duplicate = !registered && errorCode(error) == alreadyRegisteredCode
            return (duplicate ? .alreadyRegistered : .registered, resolved)
        }
        return (.failed, names.first)
    }

    /// Registers `url` for this process and verifies the registration (not the
    /// file's parseability). Returns the outcome and the resolved name, if any.
    static func register(url: URL) -> (Outcome, String?) {
        var error: Unmanaged<CFError>?
        let success = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        return outcome(registered: success, error: error, url: url)
    }
}

enum DeviceFontError: LocalizedError {
    case invalidFont
    case unsupportedExtension
    case tooLarge
    case badResponse(Int)
    case notFound
    case protectedFont

    var errorDescription: String? {
        switch self {
        case .invalidFont: FloeL10n.l("fonts.device_font_store.the_file_is_not_a_coretext")
        case .unsupportedExtension: FloeL10n.l("fonts.device_font_store.only_ttf_otf_ttc_and_otc")
        case .tooLarge: FloeL10n.l("fonts.device_font_store.the_font_file_exceeds_the_32")
        case .badResponse(let code): FloeL10n.l("fonts.device_font_store.font_download_failed_http", code)
        case .notFound: FloeL10n.l("fonts.device_font_store.this_floe_global_font_cannot_be")
        case .protectedFont: FontDesignText.t("内置字体不能删除。", "Included fonts cannot be deleted.")
        }
    }
}

/// Arbitrary downloaded fonts cannot be installed silently for every iOS app.
/// Floe therefore stores one validated copy in Application Support and
/// process-registers it at launch, making it global to every Floe workspace.
actor DeviceFontStore {
    static let maximumFontBytes = 32 * 1_024 * 1_024

    let rootURL: URL

    init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.rootURL = support
                .appendingPathComponent("FloeAgent", isDirectory: true)
                .appendingPathComponent("Fonts", isDirectory: true)
        }
    }

    func activateManagedFonts() -> [String] {
        var failures: [String] = []
        for url in fontFiles() {
            // A failed registration is only ignored when the process really
            // resolves the font (an already-registered font): descriptors that
            // merely parse from the file never count as success.
            let (outcome, _) = CoreTextFontRegistration.register(url: url)
            if outcome == .failed { failures.append(url.lastPathComponent) }
        }
        return failures
    }

    func list() -> [ManagedFontRecord] {
        fontFiles().compactMap { try? inspect(url: $0) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func importFont(from sourceURL: URL) throws -> ManagedFontRecord {
        try ensureDirectory()
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw DeviceFontError.invalidFont }
        guard let size = values.fileSize, size <= Self.maximumFontBytes else {
            throw DeviceFontError.tooLarge
        }
        let ext = try validatedExtension(sourceURL.pathExtension)
        let data = try Data(contentsOf: sourceURL, options: [.mappedIfSafe])
        guard data.count <= Self.maximumFontBytes else { throw DeviceFontError.tooLarge }
        return try persist(data: data, extension: ext)
    }

    /// Settings' font designer edits a copy of one actual managed font, never
    /// a CoreText/system-font URL or a path supplied by imported project data.
    func editableSource(id: String) throws -> FontDesignManagedSource {
        guard id.count == 64, id.allSatisfy({ $0.isHexDigit }),
              let url = fontFiles().first(where: { $0.deletingPathExtension().lastPathComponent == id }) else { throw DeviceFontError.notFound }
        guard ["ttf", "otf"].contains(url.pathExtension.lowercased()) else { throw DeviceFontError.unsupportedExtension }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= Self.maximumFontBytes,
              url.resolvingSymlinksInPath().deletingLastPathComponent() == rootURL.standardizedFileURL.resolvingSymlinksInPath() else { throw DeviceFontError.invalidFont }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maximumFontBytes, FloeDigest.sha256Hex(data) == id else { throw DeviceFontError.invalidFont }
        return FontDesignManagedSource(record: try inspect(url: url), data: data)
    }

    /// Verified read-only bytes for glyph coverage checks. Re-hashes the
    /// managed file so a damaged font never produces a misleading coverage
    /// report or reaches CoreText unchecked.
    func fontData(id: String) throws -> (record: ManagedFontRecord, data: Data) {
        guard id.count == 64, id.allSatisfy({ $0.isHexDigit }),
              let url = fontFiles().first(where: { $0.deletingPathExtension().lastPathComponent == id }) else { throw DeviceFontError.notFound }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= Self.maximumFontBytes,
              url.resolvingSymlinksInPath().deletingLastPathComponent() == rootURL.standardizedFileURL.resolvingSymlinksInPath() else { throw DeviceFontError.invalidFont }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.count <= Self.maximumFontBytes, FloeDigest.sha256Hex(data) == id else { throw DeviceFontError.invalidFont }
        return (try inspect(url: url), data)
    }

    /// Installs a separately named design version. Name conflicts, including
    /// system/bundled fonts, are rejected; this never replaces another URL.
    func importDesignedFont(from sourceURL: URL) throws -> ManagedFontRecord {
        try Task.checkCancellation()
        try ensureDirectory()
        let ext = sourceURL.pathExtension.lowercased()
        guard ["ttf", "otf"].contains(ext) else { throw DeviceFontError.unsupportedExtension }
        let values = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw DeviceFontError.invalidFont }
        guard let size = values.fileSize, size <= Self.maximumFontBytes else { throw DeviceFontError.tooLarge }
        let data = try Data(contentsOf: sourceURL)
        guard !data.isEmpty, data.count <= Self.maximumFontBytes else { throw DeviceFontError.tooLarge }
        let digest = FloeDigest.sha256Hex(data), destination = rootURL.appendingPathComponent(digest + "." + ext)
        let candidate = try inspect(url: sourceURL, idOverride: digest, fileNameOverride: destination.lastPathComponent)
        guard !candidate.postScriptNames.isEmpty else { throw DeviceFontError.invalidFont }
        for name in candidate.postScriptNames {
            if CoreTextFontRegistration.resolves(postScriptName: name) {
                guard resolvedFontURL(name) == destination.standardizedFileURL.resolvingSymlinksInPath() else { throw FontDesignError.nameInUse(name) }
            }
        }
        // Also reserve names in inactive managed files; do not rely on a stale
        // process font cache or silently create two different managed versions.
        for record in list() where record.id != digest {
            if let name = candidate.postScriptNames.first(where: { name in record.postScriptNames.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }) { throw FontDesignError.nameInUse(name) }
        }
        try Task.checkCancellation()
        let existed = FileManager.default.fileExists(atPath: destination.path)
        if existed {
            let values = try destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  try Data(contentsOf: destination) == data else { throw DeviceFontError.invalidFont }
        } else {
            let temporary = rootURL.appendingPathComponent("." + UUID().uuidString + "." + ext)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try data.write(to: temporary, options: [.atomic])
            _ = try inspect(url: temporary, idOverride: digest, fileNameOverride: destination.lastPathComponent)
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        do {
            try Task.checkCancellation()
            var registrationError: Unmanaged<CFError>?
            _ = CTFontManagerRegisterFontsForURL(destination as CFURL, .process, &registrationError)
            // This path verifies the exact registered file, not merely a matching
            // PostScript name that could still resolve to an older/system font.
            if let registrationError { _ = registrationError.takeRetainedValue() }
            guard candidate.postScriptNames.allSatisfy({ resolvedFontURL($0) == destination.standardizedFileURL.resolvingSymlinksInPath() }) else { throw FontDesignError.registrationFailed }
            let result = try inspect(url: destination)
            guard result.id == digest, result.byteCount == Int64(data.count),
                  try Data(contentsOf: destination) == data else { throw DeviceFontError.invalidFont }
            return result
        } catch {
            if !existed {
                var unregisterError: Unmanaged<CFError>?
                _ = CTFontManagerUnregisterFontsForURL(destination as CFURL, .process, &unregisterError)
                if let unregisterError { _ = unregisterError.takeRetainedValue() }
                try? FileManager.default.removeItem(at: destination)
            }
            throw error
        }
    }

    private func resolvedFontURL(_ name: String) -> URL? {
        let font = CTFontCreateWithNameAndOptions(name as CFString, 12, nil, .preventAutoActivation)
        guard (CTFontCopyPostScriptName(font) as String).caseInsensitiveCompare(name) == .orderedSame,
              let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL else { return nil }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    func install(from remoteURL: URL) async throws -> ManagedFontRecord {
        try PublicNetworkTargetPolicy.validate(remoteURL)
        let ext = try validatedExtension(remoteURL.pathExtension)
        let data = try await PublicFontDownloader.download(
            remoteURL,
            maximumBytes: Self.maximumFontBytes
        )
        return try persist(data: data, extension: ext)
    }

    func remove(id: String) throws {
        // Only the writable managed store is a deletion source. A caller
        // cannot delete a bundled font by supplying a different identifier,
        // injected root or a symlink to its registered URL.
        let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let bundled = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard root.path != bundled, !root.path.hasPrefix(bundled + "/") else { throw DeviceFontError.protectedFont }
        let rootValues = try rootURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else { throw DeviceFontError.invalidFont }
        guard id.count == 64, id.allSatisfy({ $0.isHexDigit }) else {
            throw DeviceFontError.notFound
        }
        guard let url = fontFiles().first(where: { $0.deletingPathExtension().lastPathComponent == id }) else {
            throw DeviceFontError.notFound
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= Self.maximumFontBytes,
              url.resolvingSymlinksInPath().deletingLastPathComponent() == root,
              FloeDigest.sha256Hex(try Data(contentsOf: url)) == id else { throw DeviceFontError.invalidFont }
        var error: Unmanaged<CFError>?
        _ = CTFontManagerUnregisterFontsForURL(url as CFURL, .process, &error)
        try FileManager.default.removeItem(at: url)
    }

    private func persist(data: Data, extension ext: String) throws -> ManagedFontRecord {
        try ensureDirectory()
        let digest = FloeDigest.sha256Hex(data)
        let destination = rootURL.appendingPathComponent("\(digest).\(ext)")
        if !FileManager.default.fileExists(atPath: destination.path) {
            let temporary = rootURL.appendingPathComponent(".\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try data.write(to: temporary, options: [.atomic])
            // Validate the bytes before they receive a stable managed name.
            _ = try inspect(url: temporary, idOverride: digest, fileNameOverride: destination.lastPathComponent)
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        var error: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(destination as CFURL, .process, &error)
        let (outcome, _) = CoreTextFontRegistration.outcome(registered: registered,
                                                            error: error,
                                                            url: destination)
        guard outcome != .failed else {
            // The bytes parse but this process can not resolve the font: it is
            // unusable, so it must not stay looking installed.
            try? FileManager.default.removeItem(at: destination)
            throw DeviceFontError.invalidFont
        }
        return try inspect(url: destination)
    }

    private func inspect(
        url: URL,
        idOverride: String? = nil,
        fileNameOverride: String? = nil
    ) throws -> ManagedFontRecord {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              !descriptors.isEmpty else { throw DeviceFontError.invalidFont }
        let familyNames = Set(descriptors.compactMap {
            CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String
        }).sorted()
        let postScriptNames = Set(descriptors.compactMap {
            CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String
        }).sorted()
        guard !familyNames.isEmpty || !postScriptNames.isEmpty else { throw DeviceFontError.invalidFont }
        let displayName = descriptors.compactMap {
            CTFontDescriptorCopyAttribute($0, kCTFontDisplayNameAttribute) as? String
        }.first ?? postScriptNames.first ?? familyNames.first ?? url.deletingPathExtension().lastPathComponent
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return ManagedFontRecord(
            id: idOverride ?? url.deletingPathExtension().lastPathComponent,
            fileName: fileNameOverride ?? url.lastPathComponent,
            displayName: displayName,
            familyNames: familyNames,
            postScriptNames: postScriptNames,
            byteCount: size
        )
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    private func fontFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ))?.filter {
            guard ["ttf", "otf", "ttc", "otc"].contains($0.pathExtension.lowercased()) else { return false }
            let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values?.isRegularFile == true && values?.isSymbolicLink != true
        } ?? []
    }

    private func validatedExtension(_ value: String) throws -> String {
        let ext = value.lowercased()
        guard ["ttf", "otf", "ttc", "otc"].contains(ext) else {
            throw DeviceFontError.unsupportedExtension
        }
        return ext
    }
}

private final class PublicFontRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, (try? PublicNetworkTargetPolicy.validate(url)) != nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private enum PublicFontDownloader {
    static func download(_ url: URL, maximumBytes: Int) async throws -> Data {
        try PublicNetworkTargetPolicy.validate(url)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 90
        let session = URLSession(
            configuration: configuration,
            delegate: PublicFontRedirectDelegate(),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw DeviceFontError.badResponse((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if response.expectedContentLength > Int64(maximumBytes) { throw DeviceFontError.tooLarge }
        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(min(maximumBytes, Int(response.expectedContentLength)))
        }
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw DeviceFontError.tooLarge }
            data.append(byte)
        }
        return data
    }
}

private enum FontToolOutput {
    static func make(_ text: String) -> ToolExecutionOutput {
        return ToolExecutionOutput(digesting: text, exitStatus: 0)
    }
}

struct FontListTool: AgentTool {
    struct Arguments: Decodable, Sendable {}
    static let name = "font.list"
    static let toolDescription = "List fonts installed once in Floe's global font library. These fonts are available to document and PDF work in every Floe workspace; check this before downloading a missing font again."
    static let parametersJSON = #"{"type":"object","additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = []
    static let isSideEffecting = false
    let store: DeviceFontStore
    func validate(_ args: Arguments) throws {}
    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        let records = await store.list()
        let payload = records.map {
            "\($0.id)\t\($0.displayName)\t\($0.familyNames.joined(separator: ", "))\t\($0.byteCount) bytes"
        }.joined(separator: "\n")
        return FontToolOutput.make(payload.isEmpty ? "No Floe-global fonts are installed." : payload)
    }
}

struct FontInstallTool: AgentTool {
    struct Arguments: Decodable, Sendable { let url: String?; let path: String? }
    static let name = "font.install"
    static let toolDescription = "Install one validated TTF/OTF/TTC/OTC font into Floe's global font library from either a direct public HTTPS URL or a workspace-relative path. Use when a document needs a missing font. One digest-addressed copy is reused by every Floe workspace. Private/LAN URLs, credentials, non-font files, and files over 32 MB are rejected."
    static let parametersJSON = #"{"type":"object","properties":{"url":{"type":"string","description":"Direct public HTTPS font URL"},"path":{"type":"string","description":"Workspace-relative font file"}},"additionalProperties":false,"oneOf":[{"required":["url"]},{"required":["path"]}]}"#
    static let riskLabels: Set<RiskLabel> = [.networkAccess, .readsFiles, .writesFiles]
    static let isSideEffecting = true
    let store: DeviceFontStore
    func validate(_ args: Arguments) throws {
        let hasURL = !(args.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasPath = !(args.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        guard hasURL != hasPath else {
            throw FloeError.validationFailed("Provide exactly one of url or path")
        }
    }
    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        let record: ManagedFontRecord
        if let raw = args.url?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let url = URL(string: raw) else { throw FloeError.validationFailed("Invalid font URL") }
            record = try await store.install(from: url)
        } else {
            guard let path = args.path?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let root = context.workspaceRootURL else {
                throw FloeError.invalidConfiguration("No task workspace is available")
            }
            try context.authorizeWorkspacePath(path)
            let source = try WorkspacePathGuard(rootURL: root).resolve(path)
            record = try await store.importFont(from: source)
        }
        return FontToolOutput.make("Installed Floe-global font \(record.displayName) (\(record.id)); available to every Floe workspace.")
    }
}

struct FontRemoveTool: AgentTool {
    struct Arguments: Decodable, Sendable { let id: String }
    static let name = "font.remove"
    static let toolDescription = "Permanently remove one digest-addressed font from Floe's global font library. This affects every Floe workspace and therefore remains approval-gated."
    static let parametersJSON = #"{"type":"object","properties":{"id":{"type":"string","pattern":"^[0-9a-fA-F]{64}$"}},"required":["id"],"additionalProperties":false}"#
    static let riskLabels: Set<RiskLabel> = [.deletesFiles]
    static let isSideEffecting = true
    let store: DeviceFontStore
    func validate(_ args: Arguments) throws {
        guard args.id.count == 64, args.id.allSatisfy({ $0.isHexDigit }) else {
            throw FloeError.validationFailed("id must be a SHA-256 font identifier")
        }
    }
    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        try await store.remove(id: args.id.lowercased())
        return FontToolOutput.make("Removed Floe-global font \(args.id.lowercased()).")
    }
}

func registerFontTools(store: DeviceFontStore, registry: ToolRunnerRegistry = .shared) {
    ToolCatalog.register(FontListTool.self)
    registry.register(FontListTool(store: store))
    ToolCatalog.register(FontInstallTool.self)
    registry.register(FontInstallTool(store: store))
    ToolCatalog.register(FontRemoveTool.self)
    registry.register(FontRemoveTool(store: store))
}
#endif
