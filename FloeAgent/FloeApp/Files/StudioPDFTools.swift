// SPDX-License-Identifier: MPL-2.0
//
// Studio PDF copy tools and shared copy service.
//
// `document.pdf.annotateCopy` and `document.pdf.fillFormCopy` create a new,
// reopen-verified PDF copy from either a workspace path or an authorized
// Space `.document` PDF. Originals and existing files are never overwritten.
// Form filling reuses the existing `document.pdf.fillForm` engine and then
// verifies the saved widget values through `PDFKitGate`.

#if canImport(UIKit)
import Foundation
import PDFKit
import FloeCore
import FloeExecution
import FloeTools
import FloeWorkspace

enum StudioPDFSource: Equatable, Sendable {
    case workspace(path: String)
    case library(projectID: UUID)
}

enum StudioPDFTools {
    static let annotateName = "document.pdf.annotateCopy"
    static let fillFormName = "document.pdf.fillFormCopy"
    static let names: Set<String> = [annotateName, fillFormName]
}

struct StudioPDFLoadedSource: Sendable {
    var data: Data
    var sha256: String
    var fileName: String
    var title: String
    var isSigned: Bool
}

enum StudioPDFCopyService {
    static func isSignedPDF(_ data: Data) -> Bool {
        guard let raw = try? FloePDFiumBridge.inspect(data),
              let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return false }
        return (object["signatureCount"] as? Int ?? 0) > 0
    }

    @MainActor
    static func read(source: StudioPDFSource, context: ToolContext,
                     environment: AppEnvironment?, editing: Bool) async throws -> StudioPDFLoadedSource {
        try Task.checkCancellation()
        try context.cancellation.throwIfCancelled()
        switch source {
        case .workspace(let path):
            try StudioPDFCopyPath.validateRelativePDFPath(path)
            let data = try PDFToolSupport.read(path, context: context)
            let name = (path as NSString).lastPathComponent
            return StudioPDFLoadedSource(data: data, sha256: FloeDigest.sha256Hex(data), fileName: name,
                                         title: (name as NSString).deletingPathExtension,
                                         isSigned: isSignedPDF(data))
        case .library(let id):
            guard let environment else { throw StudioPDFError.unauthorized }
            let conversationID = try await environment.studioCoordinator.conversation(
                context, allowedNames: StudioPDFTools.names)
            guard try await environment.studioCoordinator.access.get()
                .canAccess(conversationID: conversationID, projectID: id, editing: editing) else {
                throw StudioPDFError.unauthorized
            }
            try PersonalLibraryFileActions.requireAvailable(id)
            let location = try await PersonalContentService.shared.library().resolve(id)
            guard location.record.kind == .document else { throw StudioPDFError.unsupportedSource }
            let fileUse = try PersonalLibraryFileActions.acquireUse(id: id, directory: location.url)
            defer { fileUse.release() }
            let file = try await PersonalContentService.shared.originalFile(id)
            guard file.pathExtension.lowercased() == "pdf" else { throw StudioPDFError.unsupportedSource }
            let data = try await Task.detached(priority: .userInitiated) {
                try PersonalPreviewFile(root: location.url, url: file, maximumBytes: FileLimits.pdf).data()
            }.value
            try context.cancellation.throwIfCancelled()
            try PersonalLibraryFileActions.requireAvailable(id)
            return StudioPDFLoadedSource(data: data, sha256: FloeDigest.sha256Hex(data), fileName: file.lastPathComponent,
                                         title: location.record.title, isSigned: isSignedPDF(data))
        }
    }

    /// Resolves a non-existing workspace destination. Explicit paths must
    /// differ from the input and pass the task's path ceiling; omitted paths
    /// allocate `<stem>-<tag>.pdf` beside the source.
    static func workspaceDestination(inputPath: String, requested: String?, tag: String,
                                     root: URL, context: ToolContext) throws -> (path: String, url: URL) {
        let guarder = WorkspacePathGuard(rootURL: root)
        let outputPath: String
        if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
            try StudioPDFCopyPath.validateRelativePDFPath(requested)
            guard requested != inputPath else { throw StudioPDFError.samePath }
            outputPath = requested
        } else {
            outputPath = try StudioPDFCopyPath.siblingCopyPath(for: inputPath, tag: tag) { candidate in
                guard let url = try? guarder.resolve(candidate) else { return true }
                return FileManager.default.fileExists(atPath: url.path)
            }
        }
        try context.authorizeWorkspacePath(outputPath)
        let url = try guarder.resolve(outputPath)
        guard url.standardizedFileURL != (try guarder.resolve(inputPath)).standardizedFileURL else {
            throw StudioPDFError.samePath
        }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw StudioPDFError.outputExists }
        return (outputPath, url)
    }

    static func commitWorkspaceCopy(_ data: Data, to url: URL, path: String,
                                    context: ToolContext) throws -> StudioPDFCopyReceipt {
        let receipt = try AtomicFileCommitter.commit(
            data, to: url,
            policy: FileCommitPolicy(
                conflict: .failIfExists,
                maxBytes: FileLimits.pdf,
                checkCancellation: { try context.cancellation.throwIfCancelled() }
            ))
        NotificationCenter.default.post(name: .floePDFDocumentDidChange, object: url)
        return StudioPDFCopyReceipt(
            outputPath: path, projectID: nil, openURL: nil, sourceSHA256: "",
            sha256: receipt.sha256, byteCount: data.count, pageCount: 0,
            annotationCount: 0, applied: [], skipped: [], originalPreserved: true)
    }

    /// Publishes a Space `.document` copy through the same reserved-creation
    /// authority as `saveOfficeCopy`. A retry revalidates the existing copy's
    /// bytes and never overwrites later edits.
    @MainActor
    static func commitLibraryCopy(_ data: Data, fileName: String, title: String,
                                  sourceID: UUID, sourceSHA256: String,
                                  context: ToolContext, environment: AppEnvironment) async throws -> PersonalContentRecord {
        guard !context.temporaryReadOnly, !context.publicWebOnly,
              let conversationID = context.conversationID,
              let call = context.toolCallID, !call.isEmpty else { throw StudioPDFError.unauthorized }
        try environment.studioCoordinator.requireMutationGrant(context)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...160).contains(trimmed.count), !trimmed.contains("/"), !trimmed.contains("\\"),
              !trimmed.contains(":") else { throw PersonalContentError.invalidName }
        let safeName = (fileName as NSString).lastPathComponent
        guard safeName.lowercased().hasSuffix(".pdf") else { throw StudioPDFError.unsupportedSource }
        let digest = FloeDigest.sha256Hex(try StudioToolOutput.data([sourceID.uuidString, sourceSHA256, trimmed, FloeDigest.sha256Hex(data)]))
        let authority = try environment.studioCoordinator.access.get()
        let copyID = try await authority.reserveCreation(operationKey: "\(context.runID)/\(call)", digest: digest)
        let expectedSHA = FloeDigest.sha256Hex(data)
        let record = try await PersonalContentService.shared.library().create(kind: .document, title: trimmed, id: copyID) { directory, _ in
            try context.cancellation.throwIfCancelled()
            let folder = directory.appendingPathComponent("Original", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try data.write(to: folder.appendingPathComponent(safeName), options: .withoutOverwriting)
        }
        let location = try await PersonalContentService.shared.library().resolve(record.id)
        let saved = try await PersonalContentService.shared.originalFile(record.id)
        _ = try await Task.detached(priority: .userInitiated) {
            try PersonalPreviewFile(root: location.url, url: saved, maximumBytes: FileLimits.pdf)
                .data(expectedSHA256: expectedSHA) { try context.cancellation.throwIfCancelled() }
        }.value
        try await authority.finishCreation(conversationID: conversationID, projectID: record.id)
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
        return record
    }

    struct FormFillResult: Sendable {
        var data: Data
        var applied: [String]
        var skipped: [String]
        var pageCount: Int
        var fields: [StudioPDFFormField]
    }

    /// Reuses `document.pdf.fillForm` inside a guarded root, then reopens the
    /// produced PDF through `PDFKitGate` to verify every requested field. On
    /// verification failure, only the exact bytes just written are removed.
    static func runVerifiedFormFill(inputPath: String, outputPath: String, fillsJSON: String,
                                    root: URL, cancellation: CancellationToken,
                                    service: any ScriptExecutionService = JavaScriptExecutionService()) async throws -> FormFillResult {
        let expectedObject = try JSONSerialization.jsonObject(with: Data(fillsJSON.utf8))
        guard let expectedObject = expectedObject as? [String: Any], !expectedObject.isEmpty, expectedObject.count <= 100 else {
            throw StudioPDFError.invalidValue("fills")
        }
        var expected: [String: StudioPDFFormExpected] = [:]
        for (key, value) in expectedObject { expected[key] = try StudioPDFFormExpected.from(jsonValue: value).0 }
        let guarder = WorkspacePathGuard(rootURL: root)
        let inputURL = try guarder.resolve(inputPath)
        let outputURL = try guarder.resolve(outputPath)
        guard inputURL.standardizedFileURL != outputURL.standardizedFileURL else { throw StudioPDFError.samePath }
        let originalBefore = try Data(contentsOf: inputURL, options: [.mappedIfSafe])
        let originalDigest = FloeDigest.sha256Hex(originalBefore)
        let tool = PDFFillFormTool(service: service)
        let toolContext = ToolContext(runID: UUID(), workspaceRootURL: root, cancellation: cancellation)
        let output = try await tool.execute(
            .init(action: "fill", inputPath: inputPath, fills: fillsJSON, outputPath: outputPath),
            context: toolContext)
        guard output.exitStatus == 0, output.summary.hasPrefix("status=ok action=fill") else {
            throw FloeError.validationFailed(output.summary)
        }
        let parsed = StudioPDFFillVerifier.parseSummary(output.summary)
        guard parsed.outputPath == outputPath else { throw StudioPDFError.verificationFailed("outputPath") }
        let written = try Data(contentsOf: outputURL, options: [.mappedIfSafe])
        let writtenDigest = FloeDigest.sha256Hex(written)
        do {
            try cancellation.throwIfCancelled()
            let applied = expected.keys.filter { key in
                !parsed.skipped.contains(where: { $0.hasPrefix(key + ":") })
            }.sorted()
            guard parsed.applied == applied.count,
                  parsed.skipped.allSatisfy({ entry in
                      guard let name = entry.split(separator: ":").first else { return false }
                      return expected[String(name)] != nil
                  }) else {
                throw StudioPDFError.verificationFailed("appliedCount")
            }
            // An unchanged copy is never presented as a filled result.
            guard !applied.isEmpty else { throw StudioPDFError.noChanges }
            // Verify applied values through PDFKitGate, and prove skipped
            // fields (e.g. unencodable WinAnsi text) were left untouched.
            var appliedExpected: [String: StudioPDFFormExpected] = [:]
            var skippedExpected: [String: StudioPDFFormExpected] = [:]
            for (key, value) in expected {
                if applied.contains(key) { appliedExpected[key] = value } else { skippedExpected[key] = value }
            }
            let verified = try StudioPDFFillVerifier.verifyCopy(data: written, expected: appliedExpected)
            if !skippedExpected.isEmpty {
                let before = try StudioPDFFillVerifier.verifyCopy(data: originalBefore, expected: [:]).fields
                for name in skippedExpected.keys {
                    let oldValues = before.filter { $0.name == name }.map(\.value)
                    let newValues = verified.fields.filter { $0.name == name }.map(\.value)
                    // Missing fields must remain absent. Invalid values may be
                    // skipped only when the original widget survives unchanged.
                    let missing = parsed.skipped.contains(name + ":missing")
                    guard missing == oldValues.isEmpty, oldValues == newValues else {
                        throw StudioPDFError.verificationFailed("skippedFieldChanged:\(name)")
                    }
                }
            }
            guard FloeDigest.sha256Hex(try Data(contentsOf: inputURL, options: [.mappedIfSafe])) == originalDigest else {
                throw StudioPDFError.revisionChanged
            }
            return FormFillResult(data: written, applied: applied, skipped: parsed.skipped,
                                  pageCount: verified.pageCount, fields: verified.fields)
        } catch {
            // Never delete a replacement created by someone else after fill.
            if let current = try? Data(contentsOf: outputURL, options: [.mappedIfSafe]),
               FloeDigest.sha256Hex(current) == writtenDigest {
                try? FileManager.default.removeItem(at: outputURL)
            }
            throw error
        }
    }
}

// MARK: - document.pdf.annotateCopy

struct StudioPDFAnnotateCopyTool: AgentTool {
    struct AnnotationInput: Decodable, Sendable {
        var kind: String
        var page: Int
        var bounds: [Double]
        var text: String?
        var color: [Double]?
        var fontSize: Double?
        var points: [[Double]]?
    }

    struct Arguments: Decodable, Sendable {
        var inputPath: String?
        var projectID: String?
        var outputPath: String?
        var title: String?
        var expectedSHA256: String?
        var annotations: [AnnotationInput]
    }

    static let name = StudioPDFTools.annotateName
    static let toolDescription = "Add native PDF annotations (note, freeText, highlight, underline, strikeOut, square, circle, ink, line) to a NEW verified copy of a workspace PDF (inputPath) or an authorized Space PDF file (projectID). Bounds are [x,y,width,height] in unrotated PDF points relative to the media box origin (1-based pages). Never overwrites the source or an existing file. Signed or locked PDFs are refused. Returns outputPath or openURL for reopening the copy."
    static let parametersJSON = #"""
    {"type":"object","properties":{
      "inputPath":{"type":"string","description":"Workspace-relative source PDF (mutually exclusive with projectID)"},
      "projectID":{"type":"string","description":"Space PDF .document UUID (mutually exclusive with inputPath)"},
      "outputPath":{"type":"string","description":"New workspace-relative PDF path; defaults to <name>-annotated.pdf and never overwrites"},
      "title":{"type":"string","description":"Title for the new Space file copy (projectID source only)"},
      "expectedSHA256":{"type":"string","pattern":"^[0-9a-fA-F]{64}$"},
      "annotations":{"type":"array","minItems":1,"maxItems":30,"items":{"type":"object","properties":{
        "kind":{"type":"string","enum":["note","freeText","highlight","underline","strikeOut","square","circle","ink","line"]},
        "page":{"type":"integer","minimum":1},
        "bounds":{"type":"array","minItems":4,"maxItems":4,"items":{"type":"number"}},
        "text":{"type":"string","maxLength":16000},
        "color":{"type":"array","minItems":3,"maxItems":4,"items":{"type":"number","minimum":0,"maximum":1}},
        "fontSize":{"type":"number","minimum":6,"maximum":96},
        "points":{"type":"array","minItems":2,"maxItems":500,"items":{"type":"array","minItems":2,"maxItems":2,"items":{"type":"number"}}}
      },"required":["kind","page","bounds"],"additionalProperties":false}}
    },"required":["annotations"],"additionalProperties":false}
    """#
    static let riskLabels: Set<RiskLabel> = [.readsFiles, .writesFiles]
    static let isSideEffecting = true
    static let toolEffect: ToolEffect = .mutating

    private let environment: AppEnvironment?
    init(environment: AppEnvironment? = nil) { self.environment = environment }

    func validate(_ args: Arguments) throws {
        guard (args.inputPath == nil) != (args.projectID == nil) else { throw StudioPDFError.unsupportedSource }
        if let path = args.inputPath { try StudioPDFCopyPath.validateRelativePDFPath(path) }
        if let output = args.outputPath, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try StudioPDFCopyPath.validateRelativePDFPath(output)
            if let input = args.inputPath, output == input { throw StudioPDFError.samePath }
        }
        if let project = args.projectID { guard UUID(uuidString: project) != nil else { throw StudioPDFError.unsupportedSource } }
        guard (1...30).contains(args.annotations.count) else { throw StudioPDFError.invalidValue("annotations") }
        for item in args.annotations {
            guard StudioPDFAnnotationKind(rawValue: item.kind) != nil, item.page >= 1 else { throw StudioPDFError.invalidValue("kind") }
            _ = try StudioPDFGeometry.color(item.color ?? [0, 0, 0, 1])
        }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        guard !context.temporaryReadOnly, !context.publicWebOnly else { throw FloeError.unauthorized }
        let source: StudioPDFSource
        if let path = args.inputPath { source = .workspace(path: path) }
        else { source = .library(projectID: UUID(uuidString: args.projectID!)!) }
        let loaded = try await StudioPDFCopyService.read(source: source, context: context, environment: environment, editing: true)
        let drafts = try args.annotations.map { item -> StudioPDFAnnotationDraft in
            guard let kind = StudioPDFAnnotationKind(rawValue: item.kind) else { throw StudioPDFError.invalidValue("kind") }
            return StudioPDFAnnotationDraft(kind: kind, page: item.page, bounds: item.bounds,
                text: item.text ?? "", color: item.color, fontSize: item.fontSize ?? 12, points: item.points)
        }
        let built = try await StudioPDFAnnotationCopy.build(
            input: loaded.data, expectedSHA256: args.expectedSHA256, annotations: drafts,
            isSigned: loaded.isSigned, checkCancellation: { try context.cancellation.throwIfCancelled() })
        var receipt = StudioPDFCopyReceipt(
            outputPath: nil, projectID: nil, openURL: nil, sourceSHA256: loaded.sha256,
            sha256: built.sha256, byteCount: built.data.count, pageCount: built.pageCount,
            annotationCount: built.addedAnnotations, applied: drafts.map { "\($0.kind.rawValue)@\($0.page)" },
            skipped: [], originalPreserved: true)
        switch source {
        case .workspace(let inputPath):
            guard let root = context.workspaceRootURL else { throw FloeError.invalidConfiguration("No task workspace") }
            let destination = try StudioPDFCopyService.workspaceDestination(
                inputPath: inputPath, requested: args.outputPath, tag: "annotated", root: root, context: context)
            let committed = try StudioPDFCopyService.commitWorkspaceCopy(built.data, to: destination.url, path: destination.path, context: context)
            receipt.outputPath = committed.outputPath
            receipt.sha256 = committed.sha256
        case .library(let sourceID):
            guard let environment else { throw StudioPDFError.unauthorized }
            let title = args.title ?? (loaded.title + " · " + StudioPDFText.t("批注副本", "Annotated copy"))
            let record = try await StudioPDFCopyService.commitLibraryCopy(
                built.data, fileName: loaded.fileName, title: title, sourceID: sourceID,
                sourceSHA256: loaded.sha256, context: context, environment: environment)
            receipt.projectID = record.id
            receipt.openURL = "floe://work/" + record.id.uuidString.lowercased()
        }
        return try StudioToolOutput.make(receipt)
    }
}

// MARK: - document.pdf.fillFormCopy

struct StudioPDFFillFormCopyTool: AgentTool {
    struct Arguments: Decodable, Sendable {
        var inputPath: String?
        var projectID: String?
        var fills: String
        var outputPath: String?
        var title: String?
        var expectedSHA256: String?
    }

    static let name = StudioPDFTools.fillFormName
    static let toolDescription = "Fill AcroForm fields on a NEW verified copy of a workspace PDF (inputPath) or an authorized Space PDF file (projectID) by reusing document.pdf.fillForm. fills is a JSON object (up to 100 fields; strings for text/dropdown/radio, booleans for checkboxes). Reopens the copy through PDFKitGate to verify field values. Never overwrites the source or an existing file; skipped fields are reported honestly. Returns outputPath or openURL for reopening the copy."
    static let parametersJSON = #"""
    {"type":"object","properties":{
      "inputPath":{"type":"string","description":"Workspace-relative source PDF (mutually exclusive with projectID)"},
      "projectID":{"type":"string","description":"Space PDF .document UUID (mutually exclusive with inputPath)"},
      "fills":{"type":"string","description":"JSON object of field name to string or boolean value"},
      "outputPath":{"type":"string","description":"New workspace-relative PDF path; defaults to <name>-filled.pdf and never overwrites"},
      "title":{"type":"string","description":"Title for the new Space file copy (projectID source only)"},
      "expectedSHA256":{"type":"string","pattern":"^[0-9a-fA-F]{64}$"}
    },"required":["fills"],"additionalProperties":false}
    """#
    static let riskLabels: Set<RiskLabel> = [.readsFiles, .writesFiles]
    static let isSideEffecting = true
    static let toolEffect: ToolEffect = .mutating

    private let environment: AppEnvironment?
    private let service: any ScriptExecutionService
    init(environment: AppEnvironment? = nil, service: any ScriptExecutionService = JavaScriptExecutionService()) {
        self.environment = environment
        self.service = service
    }

    func validate(_ args: Arguments) throws {
        guard (args.inputPath == nil) != (args.projectID == nil) else { throw StudioPDFError.unsupportedSource }
        if let path = args.inputPath { try StudioPDFCopyPath.validateRelativePDFPath(path) }
        if let output = args.outputPath, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try StudioPDFCopyPath.validateRelativePDFPath(output)
            if let input = args.inputPath, output == input { throw StudioPDFError.samePath }
        }
        if let project = args.projectID { guard UUID(uuidString: project) != nil else { throw StudioPDFError.unsupportedSource } }
        guard let object = try? JSONSerialization.jsonObject(with: Data(args.fills.utf8)) as? [String: Any],
              !object.isEmpty, object.count <= 100 else { throw StudioPDFError.invalidValue("fills") }
    }

    func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try validate(args)
        guard !context.temporaryReadOnly, !context.publicWebOnly else { throw FloeError.unauthorized }
        let source: StudioPDFSource
        if let path = args.inputPath { source = .workspace(path: path) }
        else { source = .library(projectID: UUID(uuidString: args.projectID!)!) }
        let loaded = try await StudioPDFCopyService.read(source: source, context: context, environment: environment, editing: true)
        if let expected = args.expectedSHA256, expected.lowercased() != loaded.sha256 { throw StudioPDFError.revisionChanged }
        guard !loaded.isSigned else { throw StudioPDFError.signedDocument }
        var receipt = StudioPDFCopyReceipt(
            outputPath: nil, projectID: nil, openURL: nil, sourceSHA256: loaded.sha256,
            sha256: "", byteCount: 0, pageCount: 0, annotationCount: 0,
            applied: [], skipped: [], originalPreserved: true)
        switch source {
        case .workspace(let inputPath):
            guard let root = context.workspaceRootURL else { throw FloeError.invalidConfiguration("No task workspace") }
            let destination = try StudioPDFCopyService.workspaceDestination(
                inputPath: inputPath, requested: args.outputPath, tag: "filled", root: root, context: context)
            let result = try await StudioPDFCopyService.runVerifiedFormFill(
                inputPath: inputPath, outputPath: destination.path, fillsJSON: args.fills,
                root: root, cancellation: context.cancellation, service: service)
            NotificationCenter.default.post(name: .floePDFDocumentDidChange, object: destination.url)
            receipt.outputPath = destination.path
            receipt.sha256 = FloeDigest.sha256Hex(result.data)
            receipt.byteCount = result.data.count
            receipt.pageCount = result.pageCount
            receipt.applied = result.applied
            receipt.skipped = result.skipped
        case .library(let sourceID):
            guard let environment else { throw StudioPDFError.unauthorized }
            let stage = try PortableWorkArchive.staging()
            defer { try? FileManager.default.removeItem(at: stage) }
            try loaded.data.write(to: stage.appendingPathComponent("Source.pdf"), options: .withoutOverwriting)
            let result = try await StudioPDFCopyService.runVerifiedFormFill(
                inputPath: "Source.pdf", outputPath: "Filled.pdf", fillsJSON: args.fills,
                root: stage, cancellation: context.cancellation, service: service)
            let title = args.title ?? (loaded.title + " · " + StudioPDFText.t("已填副本", "Filled copy"))
            let record = try await StudioPDFCopyService.commitLibraryCopy(
                result.data, fileName: loaded.fileName, title: title, sourceID: sourceID,
                sourceSHA256: loaded.sha256, context: context, environment: environment)
            receipt.projectID = record.id
            receipt.openURL = "floe://work/" + record.id.uuidString.lowercased()
            receipt.sha256 = FloeDigest.sha256Hex(result.data)
            receipt.byteCount = result.data.count
            receipt.pageCount = result.pageCount
            receipt.applied = result.applied
            receipt.skipped = result.skipped
        }
        return try StudioToolOutput.make(receipt)
    }
}

@MainActor func registerStudioPDFTools(environment: AppEnvironment, registry: ToolRunnerRegistry = .shared) {
    ToolCatalog.register(StudioPDFAnnotateCopyTool.self)
    registry.register(StudioPDFAnnotateCopyTool(environment: environment))
    ToolCatalog.register(StudioPDFFillFormCopyTool.self)
    registry.register(StudioPDFFillFormCopyTool(environment: environment))
}
#endif
