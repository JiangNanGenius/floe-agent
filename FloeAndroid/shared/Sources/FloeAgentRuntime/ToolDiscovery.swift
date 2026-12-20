import Foundation
import FloeTools
import FloeCore

/// Provider-independent deferred schemas. Search uses only executable tools
/// already inside this run's permission/skill ceiling.
enum ToolDiscovery {
    static let coreNames: Set<String> = ["skill.search", "skill.read", "skill.list", "checklist.readPlan", "checklist.updatePlan", "exec.shell"]

    /// Canonical durable-memory names the runtime can serve. The G02 ordinary
    /// composition registers only the currently authorized subset
    /// (`memory.remember` + `memory.recall`) under the accepted generation;
    /// this presentation list creates nothing by itself, and an unregistered,
    /// unavailable or retired tool is never offered. The Agent base offers the
    /// full candidate set, while Plan's base covers the read-only lookups plus
    /// the exact policy-approved writes; the live-catalog intersection is what
    /// removes every tool the composition did not register.
    static let memoryToolNames: Set<String> = [
        "memory.search", "memory.recall", "memory.list",
        "memory.remember", "memory.update", "memory.forget",
    ]

    /// Presentation base for an ordinary cloud Agent run: the capabilities
    /// the person expects to be reachable without a discovery round-trip
    /// (durable memory, workspace files, task history/siblings, background
    /// jobs, `user.ask`, the checklist and skills). Every entry is only a
    /// preference: the runtime intersects this set with the run's live,
    /// availability-filtered catalog, so an unregistered, disabled,
    /// unconfigured, retired, ceiling-filtered or permission-limited tool is
    /// never offered by this list. Presence here grants no permission and
    /// never bypasses PlanToolPolicy, approvals or the task ceiling.
    static let cloudAgentCoreNames: Set<String> = coreNames
        .union(memoryToolNames)
        .union([
            "user.ask", "checklist.resetPlan",
            "conversation.list", "conversation.search", "conversation.read", "conversation.spawn",
            "delegate",
            "workspace.listDirectory", "workspace.searchFiles", "workspace.readFile",
            "workspace.inspectFileMetadata", "workspace.createFile", "workspace.appendFile",
            "workspace.replaceText", "workspace.writeFile", "workspace.applyPatch",
            "workspace.createDirectory", "workspace.copyFile", "workspace.moveFile",
            "workspace.deleteFile", "workspace.importOutput", "workspace.publishOutput",
            "jobs.submit", "jobs.status", "jobs.result", "jobs.cancel",
            "task.schedule",
        ])

    /// Plan mode's read-only investigation base plus the tools
    /// `PlanToolPolicy` explicitly permits: the two narrow main-run internal
    /// tools (`user.ask`, `checklist.resetPlan`) and the three exact
    /// durable-memory writes (matching the latest iOS plan/chat memory
    /// inheritance). The live catalog is still projected through
    /// PlanToolPolicy, and a name whose descriptor/store is not registered
    /// simply never appears.
    static let planCoreNames: Set<String> = [
        "skill.list", "skill.search", "skill.read",
        "checklist.readPlan", "checklist.resetPlan",
        "user.ask",
        "web.search", "web.fetch",
        "workspace.listDirectory", "workspace.searchFiles", "workspace.readFile",
        "workspace.inspectFileMetadata",
        "conversation.list", "conversation.search", "conversation.read",
        "git.status", "git.diff", "git.log",
        "memory.search", "memory.recall", "memory.list",
        "memory.remember", "memory.update", "memory.forget",
    ]

    /// The presentation base for one run. It never widens anything: the
    /// runtime has already removed unavailable descriptors and, for Plan,
    /// projected the catalog through `PlanToolPolicy`. On-device providers
    /// keep their existing curated seed instead of the cloud base.
    static func baseNames(mode: ConversationMode, isLocalProvider: Bool) -> Set<String> {
        guard !isLocalProvider else { return coreNames }
        switch mode {
        case .plan: return planCoreNames
        case .chat, .goal: return cloudAgentCoreNames
        }
    }

    static let name = "tools.search"
    static let listName = "tools.list"
    /// A discovery result may carry complete exact schemas. Keep that
    /// bounded result intact through the pending-result channel instead of
    /// applying the ordinary 2-KB history compaction, which would slice the
    /// schema the model was explicitly shown. Anything above this byte cap
    /// still falls back to the normal bounded summary.
    static let maximumDiscoveryResultBytes = 96 * 1024
    static var listDescriptor: ToolCatalog.Descriptor {
        .init(name: listName,
              toolDescription: "List the complete executable tool directory within this task's permission ceiling without loading schemas or executing tools. Follow nextAfterName until absent. Filter by group if desired. schemaLoaded reports complete definitions in the latest dispatched inference request (for a delegated child, its currently prepared next-request set), not historical activation or permission; false means discoverable, not missing. Use tools.search with an exact name or queries array to activate definitions; final request admission depends on the actual model window.",
              parametersJSON: #"{"type":"object","properties":{"afterName":{"type":"string"},"group":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":100}},"additionalProperties":false}"#,
              riskLabels: [], isSideEffecting: false)
    }

    struct ListArguments: Decodable {
        var afterName: String?
        var group: String?
        var limit: Int?
    }

    /// Maps a model-spelled name to the canonical ceiling name via the shared
    /// spelling utility. Compat-mode providers see dots as underscores on the
    /// wire, so cursors and exact queries may arrive underscored.
    static func canonicalSpelling(_ spelling: String, among descriptors: [ToolCatalog.Descriptor]) -> String {
        ToolNameSpelling.canonical(ToolAliasTable.canonical(spelling),
                                   among: descriptors.map(\.name)) ?? spelling
    }

    static func wireSpelling(_ canonical: String, wireSafe: Bool) -> String {
        ToolNameSpelling.wire(canonical, safe: wireSafe)
    }

    static func list(arguments: Data, descriptors: [ToolCatalog.Descriptor], loaded: Set<String>, relatedSkills: [String: [String]] = [:], wireSafeNames: Bool = false) throws -> String {
        let descriptors = descriptors.filter { !RetiredExecutionTools.contains($0.name) }
        var args = try JSONDecoder().decode(ListArguments.self, from: arguments)
        if let cursor = args.afterName {
            let normalized = canonicalSpelling(cursor, among: descriptors)
            if normalized != cursor { args.afterName = normalized }
        }
        guard (1...100).contains(args.limit ?? 30) else {
            throw FloeError.validationFailed("Tool list limit must be 1–100")
        }
        let rows = descriptors.filter {
            args.group == nil || group($0.name) == args.group
                || (args.group == "phone"
                    && ToolAliasTable.deviceInteractionRenames.values.contains($0.name))
        }
            .sorted { $0.name < $1.name }
        let remaining = rows.filter { args.afterName == nil || $0.name > args.afterName! }
        let page = Array(remaining.prefix(args.limit ?? 30))
        struct Entry: Encodable {
            let name: String
            let description: String
            let group: String
            let schemaLoaded: Bool
            let relatedSkillIDs: [String]
            let aliases: [String]
        }
        struct Response: Encodable {
            let tools: [Entry]
            let total: Int
            let nextAfterName: String?
        }
        let response = Response(tools: page.map {
            Entry(name: wireSafeNames ? wireSpelling($0.name, wireSafe: true) : $0.name,
                  description: String($0.toolDescription.prefix(240)),
                  group: group($0.name), schemaLoaded: loaded.contains($0.name),
                  relatedSkillIDs: relatedSkills[$0.name, default: []],
                  aliases: ToolAliasTable.discoveryAliases(of: $0.name))
        }, total: rows.count, nextAfterName: remaining.count > page.count
            ? page.last.map { wireSafeNames ? wireSpelling($0.name, wireSafe: true) : $0.name }
            : nil)
        return String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
    }
    static var descriptor: ToolCatalog.Descriptor {
        .init(name: name,
              toolDescription: "Activate executable tool definitions by exact tool name or capability. Use skill.search/skill.read when workflow guidance is needed; exact tool calls do not require reading a guide. Final provider admission depends on the actual model window. This search never executes tools or grants permissions. Prefer an exact name when a group is too large.",
              parametersJSON: DiscoveryQueries.parametersJSON,
              riskLabels: [], isSideEffecting: false)
    }

    static func group(_ name: String) -> String { ToolCapabilityGroups.group(name) }

    /// An operation is more specific than the whole workspace namespace.
    /// Bare Chinese terms are common in discovery requests; inside a longer
    /// phrase require file context so e.g. “搜索网页” keeps its web meaning.
    private static let workspaceOperations: [(name: String, terms: [String])] = [
        ("workspace.archive", ["压缩", "解压", "压缩包", "解压缩", "打包", "unzip"]),
        ("workspace.copyFile", ["复制"]),
        ("workspace.moveFile", ["重命名"]),
        ("workspace.appendFile", ["追加"]),
        ("workspace.searchFiles", ["搜索"]),
        ("workspace.replaceText", ["替换"])
    ]

    /// Canonical names of the workspace operations a Chinese/English file
    /// request names explicitly. Only names the caller's live descriptors
    /// actually contain are returned by `matches`; this helper itself never
    /// invents a tool.
    static func workspaceOperationNames(in query: String) -> Set<String> {
        var names = Set<String>()
        for line in query.lowercased().split(whereSeparator: \.isNewline) {
            let phrase = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileContext = ["文件", "目录", "工作区", "压缩包"].contains(where: phrase.contains)
            let unzip = phrase.split { !$0.isLetter && !$0.isNumber }.contains("unzip")
            for operation in workspaceOperations where operation.terms.contains(where: { term in
                phrase == term || (term == "unzip" ? unzip : fileContext && phrase.contains(term))
            }) {
                names.insert(operation.name)
            }
        }
        return names
    }

    static func matches(queries: [String], descriptors: [ToolCatalog.Descriptor]) -> [ToolCatalog.Descriptor] {
        var seen = Set<String>()
        return queries.flatMap { matches(query: $0, descriptors: descriptors) }.filter { seen.insert($0.name).inserted }
    }

    static func matches(query: String, descriptors: [ToolCatalog.Descriptor]) -> [ToolCatalog.Descriptor] {
        let descriptors = descriptors.filter { !RetiredExecutionTools.contains($0.name) }
        guard !RetiredExecutionTools.contains(query.trimmingCharacters(in: .whitespacesAndNewlines)) else { return [] }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        // Native-first arbitration over the tools this run actually offers.
        // Media intent selects native media tools; it never expands into the
        // Linux interpreter unless the user asked for a script or no native
        // capability covers the task.
        let routing = ToolRoutingPolicy.decision(forTask: query, offeredToolNames: descriptors.map(\.name))
        let synonyms = ToolAliasTable.synonyms
        var groups = Set(synonyms.compactMap { group, terms in
            terms.contains(where: query.contains) ? group : nil
        })
        let tokens = query.split(whereSeparator: { $0.isWhitespace || "，,;；/".contains($0) }).map(String.init)
        let exact = descriptors.filter { descriptor in
            let aliases = ToolAliasTable.aliases(of: descriptor.name)
            return tokens.contains(descriptor.name.lowercased())
                || aliases.contains(where: { tokens.contains($0.lowercased()) })
                || tokens.contains(where: {
                    let canonical = ToolAliasTable.canonical($0)
                    return canonical.lowercased() == descriptor.name.lowercased()
                        || canonicalSpelling($0, among: descriptors).lowercased() == descriptor.name.lowercased()
                })
        }
        if !exact.isEmpty { return exact }
        // A named file operation is more specific than its whole namespace.
        // It leads the matched set, but the namespace and every other
        // genuinely matched capability stay discoverable: this is ordering,
        // never a permission or availability change.
        let operationNames = workspaceOperationNames(in: query)
        let fileOperations = descriptors
            .filter { operationNames.contains($0.name) }
            .sorted { $0.name < $1.name }
        // Guest topology is controlled by the host-side environment tools,
        // not by commands inside the guest. A query such as "Linux 虚拟机多核"
        // also matches the generic shell synonym, so put the three relevant
        // lifecycle schemas in front before the first shell call auto-boots
        // the saved shape (or new-environment default). Only offer tools in this run's ceiling.
        let guestTerms = ["linux", "guest", "tinyemu", "virtual machine", "虚拟机"]
        let shapeTerms = ["多核", "双核", "多线程", "核心", "cpu", "vcpu", "smp", "multi-core", "multicore", "cores"]
        let parallelTerms = ["multiprocessing", "worker_threads", "parallel compilation", "parallel build", "并行编译", "多进程", "并行计算"]
        if (guestTerms.contains(where: query.contains) && shapeTerms.contains(where: query.contains))
            || parallelTerms.contains(where: query.contains) {
            let lifecycleNames = ["environment.linuxStatus", "environment.startLinux", "environment.hardRestartLinux"]
            let lifecycle = lifecycleNames.compactMap { name in descriptors.first { $0.name == name } }
            let shell = descriptors.filter { $0.name == "exec.shell" }
            return lifecycle + shell
        }
        if operationNames.isEmpty,
           ["port", "forward", FloeL10n.l("runtime.tool_discovery.port"), FloeL10n.l("runtime.tool_discovery.forward")].contains(where: query.contains),
           let ports = descriptors.first(where: { $0.name == "linux.port" }) {
            return [ports] + descriptors.filter { $0.name == "environment.linuxStatus" || $0.name == "exec.localService" }
        }
        for descriptor in descriptors {
            if tokens.contains(where: { descriptor.name.lowercased().contains($0) }) {
                groups.insert(group(descriptor.name))
            }
        }
        // A remote desktop chain needs its connection/configuration tools too.
        if groups.contains("vnc") { groups.formUnion(["executor", "hosts"]) }
        if groups.contains("executor") || groups.contains("terminal") { groups.insert("hosts") }
        // A matched native capability keeps the emulated interpreter out of the
        // automatic expansion; this suppresses only this expansion, so explicit
        // names, loaded schemas and tools.search by exact name are unchanged.
        // The gate is operation-aware: an offered native tool that does not
        // match the requested operation never triggers it.
        if routing.prefersNativeTools {
            groups.subtract(ToolRoutingPolicy.interpreterGroups(among: descriptors.map(\.name)))
        }
        if groups.isEmpty {
            // A word in one description does not justify loading every tool
            // in that namespace. Rank individual matches, deterministically.
            var ranked: [(descriptor: ToolCatalog.Descriptor, score: Int)] = []
            for descriptor in descriptors {
                let description = descriptor.toolDescription.lowercased()
                let score = tokens.filter { $0.count > 2 && description.contains($0) }.count
                if score > 0 { ranked.append((descriptor, score)) }
            }
            ranked.sort { left, right in
                // For a media task the native tools lead the ranked matches;
                // score and name keep the order deterministic.
                if routing.intent == .nativeMedia {
                    let leftNative = ToolRoutingPolicy.isNativeMediaTool(left.descriptor.name)
                    let rightNative = ToolRoutingPolicy.isNativeMediaTool(right.descriptor.name)
                    if leftNative != rightNative { return leftNative }
                }
                return left.score == right.score
                    ? left.descriptor.name < right.descriptor.name
                    : left.score > right.score
            }
            return capabilityGapFallback(
                fileOperations + ranked.prefix(8).map { $0.descriptor }
                    .filter { !operationNames.contains($0.name) },
                routing: routing,
                descriptors: descriptors
            )
        }
        let selected = descriptors.filter { groups.contains(group($0.name)) }
        let ordered = fileOperations + selected.filter { !operationNames.contains($0.name) }
        guard routing.prefersNativeTools else {
            return capabilityGapFallback(ordered, routing: routing, descriptors: descriptors)
        }
        // Native media tools lead the curated set for a media task; other
        // matched groups (office, workspace, http, …) stay available.
        return ordered.filter { ToolRoutingPolicy.isNativeMediaTool($0.name) }
            + ordered.filter { !ToolRoutingPolicy.isNativeMediaTool($0.name) }
    }

    /// Primary guest entry points, used only for a media task no offered native
    /// tool matches. The fallback is appended after any native candidates, is
    /// derived strictly from the offered descriptors, and never invents a
    /// disabled tool. When a native capability does match the operation this
    /// returns `base` unchanged: the guest is then not part of the automatic
    /// expansion at all.
    private static func capabilityGapFallback(
        _ base: [ToolCatalog.Descriptor],
        routing: ToolRoutingPolicy.Decision,
        descriptors: [ToolCatalog.Descriptor]
    ) -> [ToolCatalog.Descriptor] {
        guard routing.intent == .nativeMedia, !routing.prefersNativeTools else { return base }
        let fallbackNames: Set<String> = ["exec.shell", "shell.open", "exec.localService"]
        let existing = Set(base.map(\.name))
        let fallback = descriptors.filter { fallbackNames.contains($0.name) && !existing.contains($0.name) }
        return base + fallback
    }

    /// Tools whose canonical name (or a known alias) is an EXACT token of one
    /// query. An exact-name search returns the complete callable definition
    /// in this result when it fits the bounded display envelope, never a
    /// 160-character teaser or a sliced schema, so the model can act on the
    /// schema immediately. Future provider admission remains budgeted.
    static func exactNameMatches(
        _ queries: [String],
        descriptors: [ToolCatalog.Descriptor]
    ) -> [ToolCatalog.Descriptor] {
        let descriptors = descriptors.filter { !RetiredExecutionTools.contains($0.name) }
        var result: [ToolCatalog.Descriptor] = []
        var seen = Set<String>()
        for query in queries {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmed.isEmpty else { continue }
            let tokens = trimmed
                .split(whereSeparator: { $0.isWhitespace || "，,;；/".contains($0) })
                .map(String.init)
            for descriptor in descriptors where !seen.contains(descriptor.name) {
                let aliases = ToolAliasTable.aliases(of: descriptor.name)
                let exact = tokens.contains(descriptor.name.lowercased())
                    || aliases.contains(where: { tokens.contains($0.lowercased()) })
                    || tokens.contains(where: { token in
                        let canonical = ToolAliasTable.canonical(token)
                        return canonical.lowercased() == descriptor.name.lowercased()
                            || canonicalSpelling(token, among: descriptors).lowercased()
                                == descriptor.name.lowercased()
                    })
                if exact {
                    seen.insert(descriptor.name)
                    result.append(descriptor)
                }
            }
        }
        return result
    }

    /// Complete callable schema text for exact-name matches. Bounded per tool
    /// and in total; an oversized definition says so instead of being
    /// silently cut into an invalid schema.
    static func exactSchemaSection(
        _ descriptors: [ToolCatalog.Descriptor],
        wireSafeNames: Bool,
        perToolBytes: Int = 24 * 1024,
        totalBytes: Int = 48 * 1024
    ) -> String {
        guard !descriptors.isEmpty else { return "" }
        var sections: [String] = []
        var used = 0
        for descriptor in descriptors {
            let name = wireSpelling(descriptor.name, wireSafe: wireSafeNames)
            let section = "Complete schema for \(name) (complete arguments below; activation is budgeted):\n"
                + descriptor.toolDescription + "\nparametersJSON: " + descriptor.parametersJSON
            // A JSON Schema cut to fit is not a smaller schema: required
            // fields, nested objects and enums can be lost and the model then
            // emits arguments the executor must reject. Report an oversized
            // definition instead of slicing it; a later provider request can
            // still carry the complete definition if the window permits.
            if section.utf8.count > perToolBytes {
                sections.append("The complete schema for \(name) is \(section.utf8.count) bytes, above this result's per-tool display envelope (\(perToolBytes) bytes). It was not sliced. It is a candidate for complete provider admission when the final request window permits. Do not guess absent arguments; a search result does not guarantee the next request can carry it.")
                continue
            }
            if used + section.utf8.count > totalBytes {
                if sections.isEmpty {
                    sections.append("The complete schema for \(name) is \(section.utf8.count) bytes, above this discovery result's total display envelope (\(totalBytes) bytes) for the current model window. It was not sliced; request it again with a larger-context model or use the exact definition only when the provider request can carry it.")
                } else {
                    sections.append("More exact schemas were requested than this result can carry; search the remaining names one at a time. No schema below was cut.")
                }
                break
            }
            used += section.utf8.count
            sections.append(section)
        }
        return sections.joined(separator: "\n\n")
    }

    /// Total display envelope for exact schemas in a discovery result.
    /// Scaled to the real model window instead of a fixed value: an exact
    /// schema result that cannot fit the next request would otherwise turn
    /// discovery into an overflow. The 48 KiB ceiling bounds the exact-schema
    /// section; smaller windows get a proportionally smaller envelope.
    static func exactSchemaResultAllowance(
        contextTokens: Int,
        reservedOutputTokens: Int
    ) -> Int {
        let usableTokens = max(512, contextTokens - max(0, reservedOutputTokens))
        // Bytes are not tokens; one byte per remaining token is deliberately
        // conservative for mixed JSON/ASCII, so a discovery result never
        // consumes the whole window by itself.
        return min(48 * 1024, max(4 * 1024, usableTokens))
    }

    static func index(_ descriptors: [ToolCatalog.Descriptor], wireSafeNames: Bool = false) -> String {
        let descriptors = descriptors.filter { !RetiredExecutionTools.contains($0.name) }
        let groups = Dictionary(grouping: descriptors, by: { group($0.name) })
        let names = Set(descriptors.map(\.name))
        func n(_ name: String) -> String { wireSpelling(name, wireSafe: wireSafeNames) }
        var lines: [String] = []
        if names.isSuperset(of: ["checklist.readPlan", "checklist.updatePlan"]) {
            lines.append("At task start, judge whether the request requires substantial multi-step work. If so, use \(n("checklist.readPlan")) and \(n("checklist.updatePlan")) to maintain a durable checklist while executing; simple questions need none. Revise the same checklist when new evidence or user steering changes the work: preserve step IDs, update the revision, and retain completed evidence. A checklist never enables Goal mode.")
        }
        lines.append("Use \(n("tools.list")) to enumerate tool metadata available in this run; schemaLoaded there reflects the latest dispatched request, not permission. Use \(n("tools.search")) to activate definitions by exact name or capability, batching independent queries. Available groups: "
            + (groups.isEmpty ? "none" : groups.keys.sorted().map { "\($0) (\(groups[$0]!.count))" }.joined(separator: ", "))
            + ". Discoverable definitions are not missing capabilities; complete request admission depends on the actual model window, and runtime permissions and prerequisites still apply.")
        if names.contains("cad.document") {
            lines.append("Use \(n("cad.document")) for 2D DWG/DXF and native .floecad work. read/query/locate/measure/check are read-only; propose binds the exact revision and SHA and returns a new/changed/deleted preview without changing the original; apply commits ONE atomic undoable transaction for that exact proposal — with a grant_id the user issued in the CAD UI, or WITHOUT one under the runtime-approved call authority for that exact call — after the proposal's revision/SHA is re-verified against the live document. Never claim a drawing or model edit was applied or saved without an apply/save receipt, and never invent a grant id. For an already authorized editing task, continue from propose to apply without grant_id, then read/save/export and verify the real result. Wait for adoption only when the user asked to review first or the runtime requires approval. Native workbench services (drawing/assembly/script/mesh) need one named operation: payload.action or the legacy payload.op \"<kind>.<action>\" (for example \"drawing.addPage\"); an action-less payload is refused, never defaulted. Mutating ones run via propose then apply; drawing PDF/SVG/DXF export also needs page_id from query kind=drawings. Call capabilities with kind=drawing|assembly|script|mesh for exact arguments and examples.")
        }
        if names.contains("task.schedule") {
            lines.append("Scheduled tasks use \(n("task.schedule")) (list/create/update/enable/disable/delete/runNow/history). The model, project, environment and permission binding are frozen from THIS task at creation and revalidated when the task runs; the tool never grants permissions and never widens this task's ceiling. `interval` is an absolute duration, `afterSuccess` is bound to one concrete upstream run and fires at most once after it succeeds, and daily/weekly times stay anchored to the device calendar timezone (missed times coalesce to the most recent one). A due task may run late or be reported as pending — never claim it ran without the real run/occurrence state.")
        }
        if names.contains("skill.list") { lines.append("Use \(n("skill.list")) for the complete installed guide inventory.") }
        if names.isSuperset(of: ["skill.search", "skill.read"]) {
            lines.append("Guides provide optional workflow help via \(n("skill.search"))/\(n("skill.read")). Known tool calls do not require a guide; reuse a guide already read at the current revision.")
        }
        if names.contains("network.http") {
            lines.append("For web tasks, prefer direct HTTP when sufficient: use \(n("network.http")) for raw HTML, documented or observed API endpoints, JSON, forms and pagination. Do not invent endpoints or claim a successful action without checking its HTTP result. \(n("web.fetch")) extracts readable content; use raw HTTP to inspect links, forms or script references that extraction omits. For multi-request state, parsing or batch work, use authorized shell curl/Python/Node with session files scoped to the current workspace. Use the browser when JavaScript rendering, browser login or a user interaction is actually required; do not bypass access controls or a challenge. A short response alone is not a reason to launch the browser.")
        }
        if names.contains("browser.panel") {
            lines.append("Browser tools and local previews do not open the user interface. Only when a concrete interaction needs the user's help, use \(n("browser.panel")) action=requestUser with a clear reason. Routine navigation and progress reporting should remain in the background.")
        }
        if names.contains("exec.shell") {
            lines.append("\(n("exec.shell")) is the general local execution entry point, with its complete schema admitted when the request window permits. Use POSIX shell commands and scripts for file/text processing, loops, pipelines and combining Python or Node operations in the current workspace. Choose shell when it expresses the task naturally; there is no requirement to split a command workflow into many specialized tools. Inspect available commands with command -v before relying on an unfamiliar utility. \(n("shell.open"))/\(n("shell.exchange")) provide persistent sessions when available. Shell calls retain the same permissions and result checks as other tools.")
        }

        // Native-first routing guidance is emitted only for capabilities this
        // run actually offers. It never names a disabled or unconfigured tool.
        let descriptorNames = descriptors.map(\.name)
        let nativeMediaNames = descriptorNames.filter(ToolRoutingPolicy.isNativeMediaTool).sorted()
        let interpreterNames = descriptorNames
            .filter {
                ToolRoutingPolicy.isInterpreterTool($0) && !$0.hasPrefix("environment.")
            }
            .sorted()
        if !nativeMediaNames.isEmpty {
            let examples = nativeMediaNames.prefix(6).map(n).joined(separator: ", ")
            // Name only the interpreter entries that are actually offered.
            let explicitInterpreters = ["exec.shell", "shell.open"]
                .filter { names.contains($0) }
                .map(n)
            let interpreterMentions = explicitInterpreters.isEmpty
                ? interpreterNames.prefix(2).map(n)
                : explicitInterpreters
            let avoid = interpreterMentions.isEmpty
                ? "a general-purpose script"
                : interpreterMentions.joined(separator: " or ")
            var line = "Native-first routing: \(examples) are app-native tools. They run on-device through Apple frameworks or through the app's configured model route — never through the emulated guest — and the guest has no GPU passthrough. Prefer them over re-implementing the operation with \(avoid); a video/image/audio/PDF task is not owned by the Linux interpreter just because it is installed. Use the guest interpreter for media only when no offered native tool covers the requested operation or the user explicitly asked for a script or command-line tool."
            if names.contains("media.capabilities") {
                line += " Before promising a media operation, read \(n("media.capabilities")) to confirm the offered tool's operation is actually configured: a native tool name alone does not prove the requested operation is available."
            }
            lines.append(line)
        } else if !interpreterNames.isEmpty {
            let offered = interpreterNames.prefix(3).map(n).joined(separator: ", ")
            lines.append("Media rule: no native image/video/audio/PDF/OCR tool is offered, so media work uses the guest interpreter (\(offered)) only within its real capability and must be reported as not configured when the user expects a native one.")
        }
        if names.contains("video.generate") {
            lines.append("Video generation can use any configured cloud video route: call \(n("video.models")) first to read the public candidate names (`model`/`modelName`) and their parameter limits, choose the candidate that fits the request yourself, then pass its public `model` value to \(n("video.generate")). Never ask the user for an internal UUID, and never resubmit a running job.")
        }
        if names.contains("image.generate") {
            lines.append("Image generation can use any configured image route: call \(n("image.models")) first to read the public candidate names (`model`/`modelName`) and their parameter limits, choose the candidate that fits the request yourself, then pass its public `model` value to \(n("image.generate")). `model` and `modelID` are a mutually exclusive one-of; never ask the user for an internal UUID, and never resubmit a running or outcome-unknown generation.")
        }
        return lines.joined(separator: "\n")
    }
}
