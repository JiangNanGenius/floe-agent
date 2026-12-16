// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLaTeXCore
import FloeLaTeXParsing

public struct LaTeXPreflightItem: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case engine, bibliographyBackend, projectFile, texPackage, font, program, reference }
    public enum Status: String, Codable, Sendable { case ready, needsDownload, missingLocal, unsupported, blockedOffline, dynamic }
    public var kind: Kind
    public var status: Status
    public var value: String
    public var path: String?
    public var line: Int?
    public var detail: String

    public var id: String { "\(kind.rawValue):\(value):\(path ?? ""):\(line ?? 0)" }

    public init(kind: Kind, status: Status, value: String, path: String? = nil, line: Int? = nil, detail: String = "") {
        self.kind = kind; self.status = status; self.value = value
        self.path = path; self.line = line; self.detail = detail
    }

    public var isBlocking: Bool {
        switch status { case .missingLocal, .unsupported, .blockedOffline: return true; default: return false }
    }

    public func title(chinese: Bool) -> String {
        switch status {
        case .ready: return chinese ? "已就绪" : "Ready"
        case .needsDownload: return chinese ? "排版时按需下载" : "Downloads on demand"
        case .missingLocal: return chinese ? "缺少本地文件" : "Missing project file"
        case .unsupported: return chinese ? "当前原生链路不支持" : "Unsupported by native engine"
        case .blockedOffline: return chinese ? "离线模式下不可用" : "Unavailable offline"
        case .dynamic: return chinese ? "动态引用，需编译器确认" : "Dynamic reference"
        }
    }
}

public struct LaTeXPreflightReport: Codable, Equatable, Sendable {
    public var projectID: UUID
    public var revision: Int64
    public var inputDigest: String
    public var engine: LaTeXEngine
    public var offline: Bool
    public var items: [LaTeXPreflightItem]

    public var blockingItems: [LaTeXPreflightItem] { items.filter(\.isBlocking) }
    public var downloadableItems: [LaTeXPreflightItem] { items.filter { $0.status == .needsDownload } }
    public var canCompileNow: Bool { blockingItems.isEmpty }

    public func summary(chinese: Bool) -> String {
        if !canCompileNow {
            let count = blockingItems.count
            return chinese ? "预检发现 \(count) 项阻塞问题，请先处理后再排版" : "\(count) blocking issue(s) found before typesetting"
        }
        if !downloadableItems.isEmpty {
            let count = downloadableItems.count
            return chinese ? "工程文件齐全，排版时将按需准备 \(count) 项资源" : "Project files are ready; \(count) resource(s) will be prepared on demand"
        }
        return chinese ? "依赖预检通过，可离线排版" : "Preflight passed; ready to typeset offline"
    }

    /// Actionable first blocking error, or nil when compilation may proceed.
    public func validationError() -> LaTeXError? {
        guard let first = blockingItems.first else { return nil }
        let location = first.path.map { "\($0)" + (first.line.map { ":\($0)" } ?? "") } ?? first.value
        let zh: String, en: String
        switch first.status {
        case .missingLocal:
            zh = "缺少工程文件“\(first.value)”（\(location)）。请将文件导入工程或修正引用后再排版。"
            en = "Missing project file “\(first.value)” (\(location)). Import the file or fix the reference before typesetting."
        case .unsupported:
            zh = "不支持的排版依赖“\(first.value)”：\(first.detail)"
            en = "Unsupported typesetting requirement “\(first.value)”: \(first.detail)"
        case .blockedOffline:
            zh = "离线模式下缺少“\(first.value)”。请联网准备该资源，或将文件导入工程。"
            en = "“\(first.value)” is unavailable offline. Prepare it online or import it into the project."
        case .ready, .needsDownload, .dynamic:
            return nil
        }
        return .invalidOperation(zh + " / " + en)
    }
}

public enum LaTeXDependencyPreflight {
    /// Evaluates static project references, native engine compatibility,
    /// capability facts and offline/cache constraints without running TeX or
    /// touching the network.
    public static func evaluate(manifest: LaTeXProjectManifest, textFiles: [String: String],
                                capabilities: [LaTeXEngineCapability], offline: Bool,
                                networkAllowed: Bool = true, cachedFiles: Set<String> = []) -> LaTeXPreflightReport {
        var items: [LaTeXPreflightItem] = []
        let nativeEngineAvailable = capabilities.contains { $0.engine == manifest.engine && $0.environmentID == nil }
        if manifest.engine != .xeLaTeX {
            items.append(.init(kind: .engine, status: .unsupported, value: manifest.engine.title,
                               detail: "Native typesetting currently supports XeLaTeX only. / 当前原生排版仅支持 XeLaTeX。"))
        } else if !nativeEngineAvailable {
            items.append(.init(kind: .engine, status: .unsupported, value: manifest.engine.title,
                               detail: "The native XeLaTeX engine is unavailable in this build. / 当前构建未包含原生 XeLaTeX 引擎。"))
        } else {
            items.append(.init(kind: .engine, status: .ready, value: manifest.engine.title))
        }

        guard let plan = try? LaTeXDependencyPlanner.plan(manifest: manifest, textFiles: textFiles) else {
            items.append(.init(kind: .projectFile, status: .missingLocal, value: manifest.mainFile,
                               detail: "Project manifest or file digests do not match. / 工程清单或文件校验不一致。"))
            return .init(projectID: manifest.id, revision: manifest.revision,
                         inputDigest: LaTeXDigest.hash((try? LaTeXDigest.encode(manifest)) ?? Data()),
                         engine: manifest.engine, offline: offline, items: items)
        }
        let projectPaths = Set(manifest.files.map(\.path))
        let projectFonts = Set(manifest.files.filter { $0.kind == .font }.map { ($0.path as NSString).lastPathComponent.lowercased() })
        let canFetch = !offline && networkAllowed

        // \PassOptionsToPackage{backend=biber}{biblatex} overrides biblatex's
        // default backend even when \usepackage itself carries no option.
        for (filePath, text) in textFiles {
            for command in LaTeXParser.parse(text).commands where command.name == "PassOptionsToPackage" {
                let args = command.arguments.filter { !$0.optional }.map(\.value)
                guard args.count >= 2, args[1].split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "biblatex" }) else { continue }
                let backend = args[0].split(separator: ",")
                    .map { $0.filter { !$0.isWhitespace }.lowercased() }.first { $0.hasPrefix("backend=") }
                if let backend, backend != "backend=bibtex" {
                    let name = String(backend.dropFirst("backend=".count))
                    let utf16Offset = (text as NSString).range(of: "\\PassOptionsToPackage").location
                    let utf8Offset = utf16Offset == NSNotFound ? 0 : (text as NSString).substring(to: utf16Offset).utf8.count
                    items.append(.init(kind: .program, status: .unsupported, value: name,
                                       path: filePath, line: lineNumber(in: text, offset: utf8Offset),
                                       detail: "Native bibliography processing supports BibTeX only. / 原生文献处理仅支持 BibTeX。"))
                }
            }
        }

        // Biber / external helpers unsupported by the native XeTeX+BibTeX route.
        for requirement in plan.requirements where requirement.kind == .program {
            let origin = requirement.origins.first
            let line = origin?.range.flatMap { lineNumber(in: textFiles[origin?.path ?? ""], offset: $0.start) }
            if requirement.value == "biber" || !["xelatex", "bibtex", "makeindex"].contains(requirement.value) {
                if requirement.value != "xelatex" || !nativeEngineAvailable {
                    let supported = requirement.value == "xelatex" && nativeEngineAvailable
                    items.append(.init(kind: .program, status: supported ? .ready : .unsupported,
                                       value: requirement.value, path: origin?.path, line: line,
                                       detail: supported ? "" : "Native typesetting supports XeLaTeX, BibTeX and makeindex only. / 原生链路仅支持 XeLaTeX、BibTeX 与 makeindex。"))
                } else if !nativeEngineAvailable {
                    items.append(.init(kind: .program, status: .unsupported, value: requirement.value,
                                       path: origin?.path, line: line,
                                       detail: "Native XeLaTeX engine is unavailable. / 原生 XeLaTeX 引擎不可用。"))
                } else {
                    items.append(.init(kind: .program, status: .ready, value: requirement.value, path: origin?.path, line: line))
                }
            } else if canFetch {
                items.append(.init(kind: .program, status: .needsDownload, value: requirement.value, path: origin?.path, line: line))
            } else {
                items.append(.init(kind: .program, status: .blockedOffline, value: requirement.value, path: origin?.path, line: line))
            }
        }
        for reference in plan.projectReferences {
            let origin = reference.origin
            let line = origin.range.flatMap { lineNumber(in: textFiles[origin.path ?? ""], offset: $0.start) }
            if reference.resolvedPaths.count == 1, projectPaths.contains(reference.resolvedPaths[0]) {
                items.append(.init(kind: .projectFile, status: .ready, value: reference.requested,
                                   path: origin.path, line: line, detail: reference.resolvedPaths[0]))
            }
        }
        for issue in plan.issues {
            let origin = issue.origin
            let line = origin.range.flatMap { lineNumber(in: textFiles[origin.path ?? ""], offset: $0.start) }
            switch issue.kind {
            case .missingProjectResource, .ambiguousProjectResource:
                items.append(.init(kind: .projectFile, status: .missingLocal, value: issue.value, path: origin.path, line: line))
            case .externalReference:
                items.append(.init(kind: .reference, status: .unsupported, value: issue.value, path: origin.path, line: line,
                                   detail: "External absolute paths are not allowed. / 不允许引用工程外的绝对路径。"))
            case .dynamicReference:
                items.append(.init(kind: .reference, status: .dynamic, value: issue.value, path: origin.path, line: line))
            }
        }
        for requirement in plan.requirements {
            let origin = requirement.origins.first
            let line = origin?.range.flatMap { lineNumber(in: textFiles[origin?.path ?? ""], offset: $0.start) }
            switch requirement.kind {
            case .texFile:
                if projectPaths.contains(requirement.value) || cachedFiles.contains(requirement.value) {
                    items.append(.init(kind: .texPackage, status: .ready, value: requirement.value, path: origin?.path, line: line))
                } else if canFetch {
                    items.append(.init(kind: .texPackage, status: .needsDownload, value: requirement.value, path: origin?.path, line: line))
                } else {
                    items.append(.init(kind: .texPackage, status: .blockedOffline, value: requirement.value, path: origin?.path, line: line))
                }
            case .fontFamily:
                if projectFonts.contains(requirement.value.lowercased()) || cachedFiles.contains(requirement.value) {
                    items.append(.init(kind: .font, status: .ready, value: requirement.value, path: origin?.path, line: line))
                } else if canFetch {
                    items.append(.init(kind: .font, status: .needsDownload, value: requirement.value, path: origin?.path, line: line))
                } else {
                    items.append(.init(kind: .font, status: .blockedOffline, value: requirement.value, path: origin?.path, line: line))
                }
            case .program:
                break // handled above
            }
        }
        return .init(projectID: manifest.id, revision: manifest.revision, inputDigest: plan.inputDigest,
                     engine: manifest.engine, offline: offline,
                     items: items.sorted { lhs, rhs in
                         if lhs.isBlocking != rhs.isBlocking { return lhs.isBlocking }
                         return lhs.id < rhs.id
                     })
    }

    private static func lineNumber(in text: String?, offset: Int) -> Int? {
        guard let text, offset >= 0 else { return nil }
        let bytes = Array(text.utf8)
        guard offset <= bytes.count else { return nil }
        return 1 + bytes[..<offset].filter { $0 == 10 }.count
    }
}
