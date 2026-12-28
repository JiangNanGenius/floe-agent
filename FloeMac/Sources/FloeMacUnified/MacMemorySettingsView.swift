// SPDX-License-Identifier: MPL-2.0

import FloeAgentRuntime
import FloeMacSelfCore
import SwiftUI
import AppKit

struct MacMemorySettingsView: View {
    #if FLOE_MAC_HOST_SMOKE
    static var smokeAddFrame: CGRect?
    static var smokeSourcesReady = false
    static var smokeEditorMounted = false
    #endif

    @ObservedObject var workspace: HostAgentWorkspace
    @State private var scope: MemoryScope?
    @State private var entries: [MemoryEntry] = []
    @State private var cursor: String?
    @State private var pending: [DurableMemoryCandidate] = []
    @State private var profiles: [PersonalizationDocumentKind: PersonalizationRetention] = [:]
    @State private var editor: MacMemoryEditor.Draft?
    @State private var deleteEntry: MemoryEntry?
    @State private var request = UUID()
    @State private var busy = false
    @State private var problem: String?

    private var profileWorkspace: UUID? {
        if case .some(.workspace(let id)) = scope { return id }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Picker(t("范围", "Scope"), selection: $scope) {
                    Text(t("全部", "All")).tag(nil as MemoryScope?)
                    Text(t("个人", "Personal")).tag(Optional(MemoryScope.userProfile))
                    Text(t("跨任务", "Across Tasks")).tag(Optional(MemoryScope.agentGlobal))
                    ForEach(workspace.workspaces.filter { $0.kind == .project }) { project in
                        Text(project.name).tag(Optional(MemoryScope.workspace(project.id)))
                    }
                    if let id = workspace.selectedID {
                        Text(t("当前任务", "Current Task")).tag(Optional(MemoryScope.task(id)))
                    }
                }
                Button(t("添加记忆…", "Add Memory…"), systemImage: "plus") {
                    let target = scope ?? .userProfile
                    editor = .init(subject: .entry(original: nil, scope: target), text: "")
                }
                .accessibilityIdentifier("settings.memory.add")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.smokeAddFrame = $0 })
                #endif
            }
            if let library = workspace.sourceLibrary {
                MacSourceSettings(workspace:workspace,library:library,scope:scope).id(scope)
            }
            Section(t("已保存", "Saved")) {
                if entries.isEmpty { Text(t("此范围暂无记忆。", "No saved memories in this scope.")).foregroundStyle(.secondary) }
                ForEach(entries) { entry in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.content).lineLimit(4).textSelection(.enabled)
                            Label(scopeName(entry.scope), systemImage: entry.isPinned ? "pin.fill" : "bookmark")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu {
                            Button(t("编辑…", "Edit…")) {
                                editor = .init(subject: .entry(original: entry, scope: entry.scope), text: entry.content,
                                               pinned: entry.isPinned)
                            }
                            Button(t("删除…", "Delete…"), role: .destructive) { deleteEntry = entry }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel(t("记忆操作", "Memory Actions"))
                        .fixedSize()
                    }
                }
                if cursor != nil { Button(t("显示更多", "Show More")) { Task { await load(append: true) } } }
            }
            Section(t("待审核", "For Review")) {
                if pending.isEmpty { Text(t("暂无待审记忆。", "No memories to review.")).foregroundStyle(.secondary) }
                ForEach(pending) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.candidate.content).textSelection(.enabled)
                        Text(scopeName(item.candidate.scope)).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button(t("保留", "Keep")) { resolve(item.id, keep: true) }
                            Button(t("舍弃", "Discard")) { resolve(item.id, keep: false) }
                        }
                    }
                }
            }
            Section {
                ForEach(PersonalizationDocumentKind.allCases, id: \.self) { kind in
                    let current = profiles[kind]?.current
                    LabeledContent(profileName(kind)) {
                        Button(t("编辑…", "Edit…")) {
                            editor = .init(subject: .profile(kind, profileWorkspace, current?.revision ?? 0),
                                           text: current?.content ?? "")
                        }
                        if profiles[kind]?.previous != nil {
                            Button(t("恢复上一版", "Restore Previous")) {
                                let owner = profileWorkspace
                                update { try await $0.restoreProfile(kind: kind, workspaceID: owner) }
                            }
                        }
                    }
                }
            } header: {
                Text(t("个性化", "Personalization"))
            } footer: {
                Text(profileWorkspace == nil
                     ? t("这些内容用于普通任务的对话。", "These details are used in ordinary task conversations.")
                     : t("这些内容只应用到所选项目。", "These details apply to the selected project."))
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .disabled(busy || !workspace.isReady)
        .task(id: scope) { await load() }
        .task(id: workspace.isReady) { if workspace.isReady { await load() } }
        .sheet(item: $editor) { draft in
            MacMemoryEditor(draft: draft) { edited, review in
                try await workspace.withMemoryLibrary { library in
                    switch edited.subject {
                    case .entry(.some(let original), _):
                        try await library.edit(original, content: edited.text, pinned: edited.pinned)
                    case .entry(nil, let target):
                        try await library.save(content: edited.text, scope: target, pinned: edited.pinned, forReview: review)
                    case .profile(let kind, let owner, let revision):
                        try await library.saveProfile(kind: kind, workspaceID: owner, content: edited.text,
                                                      expectedRevision: revision)
                    }
                }
                await load()
            }
            #if FLOE_MAC_HOST_SMOKE
            .onAppear { Self.smokeEditorMounted = true }
            .onDisappear { Self.smokeEditorMounted = false }
            #endif
        }
        .confirmationDialog(t("删除这条记忆？", "Delete This Memory?"), isPresented: Binding(
            get: { deleteEntry != nil }, set: { if !$0 { deleteEntry = nil } }
        ), titleVisibility: .visible, presenting: deleteEntry) { entry in
            Button(t("删除", "Delete"), role: .destructive) { update { try await $0.forget(id: entry.id) } }
        }
    }

    private func load(append: Bool = false) async {
        guard workspace.isReady else { return }
        let current = UUID()
        request = current
        let selected = scope
        let owner = profileWorkspace
        let next = append ? cursor : nil
        do {
            let state = try await workspace.withMemoryLibrary { library in
                let page = try await library.list(scope: selected, cursor: next)
                let review = try await library.pendingReview()
                let soul = try await library.profile(kind: .soul, workspaceID: owner)
                let profile = try await library.profile(kind: .userProfile, workspaceID: owner)
                return (page, review, soul, profile)
            }
            guard request == current, !Task.isCancelled else { return }
            entries = append ? entries + state.0.entries : state.0.entries
            cursor = state.0.nextCursor
            pending = state.1.candidates.filter { selected == nil || $0.candidate.scope == selected }
            profiles = [.soul: state.2, .userProfile: state.3]
            problem = nil
        } catch {
            guard request == current, !Task.isCancelled else { return }
            problem = t("无法读取记忆。", "Couldn’t read memories.")
        }
    }

    private func resolve(_ id: UUID, keep: Bool) {
        update { try await $0.resolveReview(id: id, keep: keep) }
    }

    private func update(_ action: @escaping @MainActor (FloeMacMemoryLibrary) async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await workspace.withMemoryLibrary(action)
                await load()
            } catch {
                problem = t("无法保存更改。请刷新后重试。", "Couldn’t save changes. Refresh and try again.")
            }
        }
    }

    private func scopeName(_ scope: MemoryScope) -> String {
        switch scope {
        case .userProfile: t("个人", "Personal")
        case .agentGlobal: t("跨任务", "Across Tasks")
        case .workspace(let id): workspace.workspaces.first { $0.id == id }?.name ?? t("项目", "Project")
        case .task(let id): workspace.conversations.first { $0.id == id }?.title ?? t("任务", "Task")
        }
    }

    private func profileName(_ kind: PersonalizationDocumentKind) -> String {
        kind == .soul ? t("回复偏好", "Response Preferences") : t("关于我", "About Me")
    }

    private func t(_ chinese: String, _ english: String) -> String { MacPermissionsText.t(chinese, english) }
}

private struct MacMemoryEditor: View {
    enum Subject {
        case entry(original: MemoryEntry?, scope: MemoryScope)
        case profile(PersonalizationDocumentKind, UUID?, Int)
    }

    struct Draft: Identifiable {
        let id = UUID()
        let subject: Subject
        var text: String
        var pinned = false
    }

    @Environment(\.dismiss) private var dismiss
    @State var draft: Draft
    @State private var busy = false
    @State private var error = false
    let save: (Draft, Bool) async throws -> Void

    init(draft: Draft, save: @escaping (Draft, Bool) async throws -> Void) {
        _draft = State(initialValue: draft)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("编辑内容", "Edit Content")).font(.headline)
            TextEditor(text: $draft.text).frame(minHeight: 160).font(.body)
                .accessibilityLabel(t("内容", "Content"))
            if case .entry = draft.subject { Toggle(t("置顶", "Pin"), isOn: $draft.pinned) }
            if error {
                Text(t("无法保存。请检查内容长度，移除凭据，或重新打开编辑。",
                       "Couldn’t save. Check the length, remove credentials, or reopen the editor."))
                    .foregroundStyle(.red)
            }
            HStack {
                Button(t("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if case .entry(nil, _) = draft.subject, !draft.pinned {
                    Button(t("加入待审", "Add for Review")) { commit(review: true) }
                        .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button(t("保存", "Save")) { commit(review: false) }.keyboardShortcut(.defaultAction)
                    .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 440, idealWidth: 540)
        .disabled(busy)
    }

    private func commit(review: Bool) {
        let edited = draft
        busy = true
        error = false
        Task {
            defer { busy = false }
            do { try await save(edited, review); dismiss() }
            catch { self.error = true }
        }
    }

    private func t(_ chinese: String, _ english: String) -> String { MacPermissionsText.t(chinese, english) }
}

private struct MacSourceSettings: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let library: MacSourceLibrary
    let scope: MemoryScope?
    @State private var opening: Task<Void, Never>?
    @State private var needsRefresh = false
    @State private var searchID = UUID()
    @State private var status: MacSourceState?
    @State private var configuring = false
    @State private var query = ""
    @State private var hits: [MacSourceResult] = []
    @State private var error = false
    @State private var busy = false
    @State private var consent: UUID?
    @State private var confirmClear = false
    @State private var revision = UUID()
    @Environment(\.dismiss) private var dismiss

    private func t(_ zh:String,_ en:String) -> String { MacPermissionsText.t(zh,en) }
    private var helper: HostAgentProvider? { workspace.selectedAuxiliary(.text) }
    private var helperName: String {
        guard let helper else { return t("未配置辅助文本模型","No auxiliary text model configured") }
        return helper.displayTitle + " · " + helper.model.displayName
    }

    var body: some View {
        Section(t("后台资料与记忆","Background sources and memory")) {
            if let status {
                controls(status)
                if !status.projects.isEmpty || !status.conversations.isEmpty {
                    search
                }
            } else if !error { ProgressView().controlSize(.small) }
            if error || status?.failed == true {
                Text(t("部分资料无法整理或已变化，请检查授权并重试。","Some sources changed or could not be indexed. Check access and retry."))
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(busy)
        .task {
            while !Task.isCancelled {
                await reload()
                do { try await Task.sleep(for:.seconds(status?.running == true ? 1 : 5)) } catch { return }
            }
        }
        .onDisappear { invalidateSearch() }
        .onChange(of: workspace.draftSelectionID) { _, _ in invalidateSearch(stale: true) }
        .confirmationDialog(t("允许后台模型摘要？","Allow model summaries?"),isPresented:Binding(
            get:{consent != nil},set:{if !$0 {consent = nil}}),titleVisibility:.visible,presenting:consent) { id in
            Button(t("启用摘要","Enable Summaries")) {
                guard helper?.model.id == id else { self.error = true; return }
                perform { try await library.setSummary(model:id) }
            }
            Button(t("取消","Cancel"),role:.cancel) {}
        } message: { _ in
            Text(helperName + "\n" + t("已勾选来源的正文片段将发送给此模型，可能产生费用。候选记忆需审核后保存。","Excerpts from selected sources will be sent to this model and may incur charges. Review candidates before saving."))
        }
        .confirmationDialog(t("清除本机索引并暂停整理？原文件和会话将保留。","Clear the local index and pause updates? Original files and chats are kept."),isPresented:$confirmClear,titleVisibility:.visible) {
            Button(t("清除索引","Clear Index"), role:.destructive) { perform { try await library.clear(rebuild:false) } }
        }
    }

    @ViewBuilder private func controls(_ s: MacSourceState) -> some View {
        DisclosureGroup(isExpanded:$configuring) {
            owners(s)
        } label: {
            LabeledContent(t("管理资料来源","Manage Sources"),value:t("\(s.projects.count) 个项目 · \(s.conversations.count) 个会话","\(s.projects.count) projects · \(s.conversations.count) chats"))
        }
        Text(t("仅整理已勾选的来源。索引保留在本机。Agent 按任务权限检索时，片段可能发给当前模型。","Only selected sources are indexed locally. Agent retrieval follows task permissions and may send excerpts to the current model."))
            .font(.caption).foregroundStyle(.secondary)
        if !s.projects.isEmpty || !s.conversations.isEmpty || s.indexed > 0 {
            Toggle(t("自动整理","Automatic updates"),isOn:Binding(get:{!s.paused},set:{ v in perform { try await library.pause(!v) } }))
            Toggle(t("使用辅助模型生成摘要","Summarize with auxiliary model"),isOn:Binding(get:{s.model != nil},set:{ v in
                if v { consent = helper?.model.id }
                else { perform { try await library.setSummary(model:nil) } }
            })).disabled(helper == nil && s.model == nil)
            Text(s.model != nil && s.model != helper?.model.id ? t("等待已授权的模型。更换模型请重新开启摘要。","Waiting for the approved model. Re-enable summaries to change models.") : helperName)
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent(t("已整理资料","Indexed sources"),value:s.indexed.formatted())
            if s.model != nil { LabeledContent(t("等待摘要","Pending summaries"),value:s.pending.formatted()) }
            if s.unavailable > 0 { LabeledContent(t("暂不可用","Unavailable"),value:s.unavailable.formatted()) }
            if let last = s.last { LabeledContent(t("最近整理","Last update"),value:last.formatted()) }
            Text(s.semanticModel == nil ? t("使用本机文字和文件名检索","Local text and filename search") :
                    s.semanticChinese ? t("本机语义检索已就绪","Local semantic search ready") : t("中文查询保留文字检索","Text fallback for Chinese queries"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if s.running { ProgressView().controlSize(.small) }
                Button(t("立即整理","Update Now")) { perform { await library.refresh() } }.disabled(s.running || s.paused)
                Button(t("重建并继续","Rebuild and Resume")) { perform { try await library.clear(rebuild:true) } }
                Button(t("清除索引","Clear Index")) { confirmClear = true }
            }
        }
    }
    private func owners(_ s: MacSourceState) -> some View {
        let projects = workspace.workspaces.filter { $0.kind == .project }
        let chats = workspace.conversations.filter { $0.isVisibleInOrdinaryList }
        return ScrollView {
            LazyVStack(alignment:.leading) {
                Text(t("项目文件","Project files")).font(.headline)
                ForEach(projects) { item in owner(item.name,item.id,.project,s.projects.contains(item.id)) }
                ForEach(Array(s.projects.subtracting(projects.map(\.id))),id:\.self) { owner(t("已失效项目","Unavailable project"),$0,.project,true) }
                Divider()
                Text(t("普通会话","Ordinary conversations")).font(.headline)
                ForEach(chats) { item in owner(item.title,item.id,.conversation,s.conversations.contains(item.id)) }
                ForEach(Array(s.conversations.subtracting(chats.map(\.id))),id:\.self) { owner(t("已隐藏或已移除的会话","Hidden or removed chat"),$0,.conversation,true) }
            }.padding(4)
        }.frame(height:190)
    }
    private func owner(_ title:String,_ id:UUID,_ kind:MacSourceOwner,_ selected:Bool) -> some View {
        Toggle(title,isOn:Binding(get:{selected},set:{ value in perform { try await library.setOwner(id,kind:kind,enabled:value) } }))
            .toggleStyle(.checkbox).lineLimit(1).help(title)
    }
    private func invalidateSearch(stale: Bool = false) {
        revision = UUID()
        opening?.cancel()
        opening = nil
        hits = []
        needsRefresh = stale && !query.isEmpty
    }

    private func visible(_ hit: MacSourceResult) -> Bool {
        guard let status, library.isCurrent(hit), workspace.sourceLibrary === library else { return false }
        if let task = hit.conversationID {
            guard status.conversations.contains(task), hit.messageID != nil,
                  workspace.conversations.contains(where: { $0.id == task && $0.isVisibleInOrdinaryList })
            else { return false }
            if case .task(let id) = scope { return id == task && workspace.selectedID == id }
            if case .workspace = scope { return false }
            return true
        }
        guard let id = hit.workspaceID, status.projects.contains(id),
              workspace.workspaces.contains(where: { $0.kind == .project && $0.id == id }) else { return false }
        if case .workspace(let selected) = scope { return selected == id }
        if case .task = scope { return false }
        return true
    }

    private struct Lookup: Equatable {
        let query: String
        let refresh: UUID
    }

    private var search: some View {
        let rows = hits.filter(visible)
        let projects = workspace.workspaces.filter { $0.kind == .project && status?.projects.contains($0.id) == true }
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { _, _ in "" })
        let captions = MacSourceResult.captions(rows, projects: names)
        return VStack(alignment:.leading) {
            TextField(t("搜索本机资料","Search local sources"),text:$query)
                .textFieldStyle(.roundedBorder)
                .task(id: Lookup(query: query, refresh: searchID)) {
                    guard !Task.isCancelled else { return }
                    invalidateSearch()
                    let token = revision, text = query
                    guard !text.isEmpty else { return }
                    do {
                        try await Task.sleep(for:.milliseconds(250))
                        let result: [MacSourceResult]
                        switch scope {
                        case .workspace(let id):
                            result = try await library.search(text, owner: id, kind: .project)
                        case .task(let id):
                            guard id == workspace.selectedID else { return }
                            result = try await library.search(text, owner: id, kind: .conversation)
                        default:
                            result = try await library.search(text)
                        }
                        guard !Task.isCancelled, token == revision, query == text else { return }
                        hits = result.filter(visible)
                    } catch { if !Task.isCancelled && token == revision { invalidateSearch(stale: true) } }
                }
            if needsRefresh {
                HStack {
                    Text(t("来源已变化或不可用。","The source changed or is unavailable."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(t("刷新","Refresh")) { searchID = UUID() }
                }
            }
            ForEach(rows) { hit in
                Button { reveal(hit) } label: {
                    VStack(alignment:.leading) {
                        Label(hit.title,systemImage:hit.conversationID == nil ? "doc" : "bubble.left").lineLimit(1)
                        if let caption = captions[hit.sourceID] {
                            Text(verbatim: caption).font(.caption).lineLimit(1).truncationMode(.middle)
                        }
                        Text(hit.excerpt).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private func reveal(_ hit: MacSourceResult) {
        guard !busy, visible(hit), hits.contains(where: { $0.id == hit.id && $0.revision == hit.revision }) else { return }
        opening?.cancel()
        revision = UUID()
        let request = MacSourceVisit(ticket: revision, owner: workspace.draftSelectionID, query: query)
        opening = Task { @MainActor in
            defer { if request.ticket == revision { opening = nil } }
            do {
                if let task = hit.conversationID {
                    _ = try await library.validate(hit)
                    guard request.matches(revision, workspace.draftSelectionID, query, cancelled: Task.isCancelled),
                          visible(hit), workspace.isReady,
                          !workspace.isTerminating, !workspace.isAcceptingPlan else { throw CancellationError() }
                    workspace.sourceReveal = hit
                    dismiss()
                } else {
                    try await library.revealFile(hit) { url in
                        guard request.matches(revision, workspace.draftSelectionID, query, cancelled: Task.isCancelled),
                              visible(hit) else { throw CancellationError() }
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            } catch {
                if !Task.isCancelled, request.ticket == revision { invalidateSearch(stale: true) }
            }
        }
    }
    private func reload() async {
        do {
            let updated = try await library.state()
            guard !Task.isCancelled else { return }
            status = updated
            if hits.contains(where: { !visible($0) }) { invalidateSearch(stale: true) }
            #if FLOE_MAC_HOST_SMOKE
            MacMemorySettingsView.smokeSourcesReady = true
            #endif
        }
        catch {
            if !Task.isCancelled { self.error = true; invalidateSearch(stale: true) }
        }
    }
    private func perform(_ action:@escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; error = false; invalidateSearch(); query = ""
        Task {
            do { try await action() } catch { self.error = true }
            await reload(); busy = false
        }
    }
}

struct MacSourceVisit: Equatable {
    let ticket: UUID
    let owner: UUID
    let query: String

    func matches(_ current: UUID, _ selection: UUID, _ text: String, cancelled: Bool) -> Bool {
        !cancelled && ticket == current && owner == selection && query == text
    }
}
