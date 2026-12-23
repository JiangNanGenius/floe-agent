// FloeApp — Agent preference change card (model default / auxiliary / whitelisted settings).
//
// SPDX-License-Identifier: MPL-2.0
//
// Host-provided sheet content for one Agent-initiated preference change.
// The host owns presentation and session permission; this card owns staging,
// the single confirmation, and the save. All copy is bilingual (Chinese /
// English) via the runtime bilingual helper, matching Settings' newer
// strings. Nothing writes until the user confirms; every failure path keeps
// the staged draft and never calls finish(true).

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import SwiftUI
import FloeCore
import FloeProviders

// MARK: - View

/// Card for one preference change the Agent requested.
///
/// - `center` drives the real enabled-model list and the actual
///   default / auxiliary preference persistence.
/// - `action` is one of `setDefault`, `setAuxiliary`, `setPreference`.
/// - `modelID` selects the model for the two model actions (`setAuxiliary`
///   may pass nil to follow the default agent model).
/// - `setting` is a whitelist name for `setPreference`; arbitrary keys never
///   reach UserDefaults.
/// - `isCurrent` reports whether the surrounding row is still current; the
///   card snapshots it at open and re-checks before and after saving.
/// - `finish` is invoked at most once: true after a confirmed, verified
///   save; false when the user cancels.
@MainActor
struct AgentPreferenceChangeView: View {
    @StateObject private var viewModel: AgentPreferenceChangeViewModel

    init(
        center: ConversationCenter,
        action: String,
        modelID: UUID?,
        setting: String?,
        enabled: Bool?,
        isCurrent: @escaping @MainActor () -> Bool,
        finish: @escaping @MainActor (Bool) -> Void
    ) {
        _viewModel = StateObject(wrappedValue: AgentPreferenceChangeViewModel(
            center: center,
            action: action,
            modelID: modelID,
            setting: setting,
            enabled: enabled,
            isCurrent: isCurrent,
            finish: finish
        ))
    }

    var body: some View {
        Form {
            titleSection
            targetSection
            effectSection
            controlSection
            if case .unavailable(let message) = viewModel.phase {
                Section { Text(message) } header: { Text(t("不可用", "Unavailable")) }
            }
            if case .obsolete = viewModel.phase {
                Section {
                    Text(t("该设置已被其它操作更改，请重新载入后再确认。",
                           "This setting changed elsewhere. Reload it before confirming."))
                    Button(t("重新载入", "Reload")) { viewModel.reload() }
                }
            }
            if case .failed(let message) = viewModel.phase {
                Section {
                    Text(t("保存失败：\(message)", "Save failed: \(message)"))
                    Button(t("重试", "Retry")) { viewModel.retry() }
                }
            }
            buttonsSection
        }
        .task { await viewModel.load() }
    }

    private var titleSection: some View {
        Section {
            Text(viewModel.title)
                .font(.headline)
        }
    }

    private var targetSection: some View {
        Section {
            LabeledContent(
                t("目标", "Target"),
                value: viewModel.targetSummary
            )
            LabeledContent(
                t("当前", "Current"),
                value: viewModel.currentSummary
            )
        } header: {
            Text(t("变更内容", "Change"))
        }
    }

    private var effectSection: some View {
        Section {
            Text(viewModel.effectDescription)
                .font(.callout)
                .foregroundStyle(.secondary)
        } header: {
            Text(t("影响", "Effect"))
        }
    }

    @ViewBuilder
    private var controlSection: some View {
        switch viewModel.request {
        case .setPreference(let setting, _):
            Section {
                Toggle(
                    t(setting.titleChinese, setting.titleEnglish),
                    isOn: $viewModel.stagedSettingEnabled
                )
                .disabled(viewModel.phase != .ready)
            }
        case .setDefault:
            modelPicker(options: viewModel.options, selection: $viewModel.stagedModelID)
        case .setAuxiliary:
            modelPicker(options: viewModel.options, selection: $viewModel.stagedModelID)
        case .none:
            EmptyView()
        }
    }

    private func modelPicker(options: [AgentPreferenceChangeViewModel.ModelOption], selection: Binding<UUID?>) -> some View {
        Section {
            Picker(t("选择模型", "Choose a model"), selection: selection) {
                if viewModel.allowsInheritDefault {
                    Text(t("跟随默认模型", "Follow default model")).tag(UUID?.none)
                }
                ForEach(options) { option in
                    Text(option.label).tag(UUID?.some(option.id))
                }
            }
            .disabled(viewModel.phase != .ready)
        }
    }

    private var buttonsSection: some View {
        Section {
            Button(viewModel.confirmTitle) {
                viewModel.confirm()
            }
            .disabled(!viewModel.canConfirm)
            .accessibilityIdentifier("agentPreferenceChange.confirm")

            Button(t("取消", "Cancel"), role: .cancel) {
                viewModel.cancel()
            }
            .disabled(viewModel.phase == .applying)
            .accessibilityIdentifier("agentPreferenceChange.cancel")
        } footer: {
            Text(t("仅在点按确认后保存；失败时可重试，不会丢失已选内容。",
                   "Changes save only after you confirm; on failure you can retry without losing your selection."))
        }
    }

    private func t(_ chinese: String, _ english: String) -> String {
        FloeL10n.bilingual(chinese: chinese, english: english)
    }
}

// MARK: - View model

@MainActor
final class AgentPreferenceChangeViewModel: ObservableObject {

    enum Phase: Equatable {
        case loading
        case ready
        case applying
        case failed(String)
        case obsolete
        case unavailable(String)
    }

    struct ModelOption: Identifiable, Equatable {
        let id: UUID
        let label: String
    }

    /// Parsed request; nil renders the unavailable card and never writes.
    private(set) var request: AgentPreferenceChangeRequest?

    @Published private(set) var phase: Phase = .loading
    @Published private(set) var options: [ModelOption] = []
    @Published var stagedModelID: UUID?
    @Published var stagedSettingEnabled = false
    @Published private(set) var currentSummary: String = ""
    @Published private(set) var targetSummary: String = ""
    @Published private(set) var effectDescription: String = ""
    @Published private(set) var title: String = ""
    @Published private(set) var confirmTitle: String = ""

    /// setAuxiliary offers the explicit "follow default" choice (nil).
    private(set) var allowsInheritDefault = false

    private let center: ConversationCenter
    private let isCurrent: @MainActor () -> Bool
    private let finish: @MainActor (Bool) -> Void
    private var gate = AgentPreferenceChangePlanner.FinishGate()
    private var snapshotIsCurrent: Bool?
    private var applyGeneration = 0

    init(
        center: ConversationCenter,
        action: String,
        modelID: UUID?,
        setting: String?,
        enabled: Bool?,
        isCurrent: @escaping @MainActor () -> Bool,
        finish: @escaping @MainActor (Bool) -> Void
    ) {
        self.center = center
        self.isCurrent = isCurrent
        self.finish = finish
        self.request = AgentPreferenceChangePlanner.parse(
            action: action,
            modelID: modelID,
            setting: setting,
            enabled: enabled
        )
    }

    // MARK: Load / reload

    func load() async {
        guard let request else {
            phase = .unavailable(t("无法识别的偏好设置操作。", "Unrecognized preference action."))
            return
        }
        snapshotIsCurrent = isCurrent()
        switch request {
        case .setDefault(let modelID):
            title = t("默认 Agent 模型", "Default Agent Model")
            confirmTitle = t("设为默认模型", "Set as Default Model")
            effectDescription = t(
                "新对话和未指定模型的任务将使用所选模型。",
                "New conversations and tasks without an explicit model will use this model."
            )
            allowsInheritDefault = false
            await loadModelOptions(staged: modelID)
        case .setAuxiliary(let modelID):
            title = t("辅助文本模型", "Auxiliary Text Model")
            confirmTitle = t("设为辅助模型", "Set as Auxiliary Model")
            effectDescription = t(
                "后台文字工作使用所选模型；选择“跟随默认模型”时继承默认 Agent 模型。",
                "Background text work uses the selected model; 'Follow default model' inherits the default agent model."
            )
            allowsInheritDefault = true
            await loadModelOptions(staged: modelID)
        case .setPreference(let setting, let enabled):
            title = t(setting.titleChinese, setting.titleEnglish)
            confirmTitle = t("保存设置", "Save Setting")
            effectDescription = t(setting.purposeChinese, setting.purposeEnglish)
            stagedSettingEnabled = enabled
            currentSummary = summary(for: setting.currentValue())
            targetSummary = summary(for: enabled)
            phase = .ready
        }
    }

    /// Re-stage after an obsolete detection. Re-snapshots isCurrent and
    /// re-reads candidates / current values, then returns to .ready.
    func reload() {
        let stagedModel = stagedModelID
        let stagedSetting = stagedSettingEnabled
        phase = .loading
        switch request {
        case .setDefault, .setAuxiliary:
            Task { await loadModelOptions(staged: stagedModel ?? stagedModelFromRequest()) }
        case .setPreference:
            snapshotIsCurrent = isCurrent()
            if case .setPreference(let setting, _) = request {
                currentSummary = summary(for: setting.currentValue())
                targetSummary = summary(for: stagedSetting)
            }
            phase = .ready
        case .none:
            break
        }
    }

    /// After a failed save the staged values are still live; return to .ready
    /// so the user can retry the single confirmation.
    func retry() {
        guard case .failed = phase else { return }
        phase = .ready
    }

    // MARK: Confirm / cancel

    var canConfirm: Bool {
        guard phase == .ready, let request else { return false }
        switch request {
        case .setDefault, .setAuxiliary:
            // No-op guard: confirming an unchanged selection is disabled.
            return stagedModelID != currentModelID()
        case .setPreference(let setting, _):
            return stagedSettingEnabled != setting.currentValue()
        }
    }

    /// Single confirmation entry point. Repeated taps are absorbed by the
    /// phase guard and the generation counter drops superseded completions.
    func confirm() {
        guard phase == .ready, var request, isCurrent() else { return }
        switch request {
        case .setDefault:
            guard let selected = stagedModelID else { return }
            request = .setDefault(modelID: selected)
        case .setAuxiliary: request = .setAuxiliary(modelID: stagedModelID)
        case .setPreference: break
        }
        self.request = request
        applyGeneration &+= 1
        let generation = applyGeneration
        phase = .applying

        let candidateIDs = currentCandidateIDs()
        guard AgentPreferenceChangePlanner.validateSelection(request, candidateModelIDs: candidateIDs) else {
            phase = .obsolete
            return
        }

        Task { [weak self] in
            guard let self, self.applyGeneration == generation, self.isCurrent() else { return }
            let storedMatches = await self.apply(request)
            // Drop this completion if a newer confirm/reload superseded it.
            guard self.applyGeneration == generation else { return }
            let stagedStillValid = self.stagedSelectionStillValid(candidateIDs: self.currentCandidateIDs())
            let verdict = AgentPreferenceChangePlanner.verdict(
                externalChanged: self.snapshotIsCurrent != self.isCurrent(),
                stagedModelStillValid: stagedStillValid,
                storedMatchesStaged: storedMatches
            )
            switch verdict {
            case .finish:
                self.updateSummariesAfterSave(request)
                if self.gate.markFinished() {
                    self.finish(true)
                }
            case .treatAsObsolete:
                self.phase = .obsolete
            case .treatAsFailed:
                self.phase = .failed(self.t("未能写入，请重试。", "Could not save. Please retry."))
            }
        }
    }

    /// User declines: finish(false) exactly once, no writes.
    func cancel() {
        if gate.markFinished() {
            finish(false)
        }
    }

    // MARK: - Private

    /// Performs the one write per request and returns whether the persisted
    /// value afterwards matches the staged value. Never throws: failures map
    /// to `false` so the verdict becomes `.treatAsFailed` and the draft stays.
    private func apply(_ request: AgentPreferenceChangeRequest) async -> Bool {
        switch request {
        case .setDefault(let modelID):
            await center.setDefaultAgentModel(modelID)
            return center.modelPreferences.defaultAgentModelID == modelID
        case .setAuxiliary(let modelID):
            do {
                var preferences = center.modelPreferences
                preferences.generalAuxiliaryLLMModelID = modelID
                try await center.saveModelPreferences(preferences)
                return center.modelPreferences.generalAuxiliaryLLMModelID == modelID
            } catch {
                return false
            }
        case .setPreference(let setting, _):
            setting.setValue(stagedSettingEnabled)
            return setting.currentValue() == stagedSettingEnabled
        }
    }

    private func stagedSelectionStillValid(candidateIDs: Set<UUID>) -> Bool {
        guard let request else { return false }
        return AgentPreferenceChangePlanner.validateSelection(request, candidateModelIDs: candidateIDs)
    }

    private func currentCandidateIDs() -> Set<UUID> {
        switch request {
        case .setDefault:
            return candidateIDsForDefault()
        case .setAuxiliary:
            return candidateIDsForAuxiliary()
        case .setPreference, .none:
            return []
        }
    }

    /// Exactly the list the primary chat picker offers.
    private func candidateIDsForDefault() -> Set<UUID> {
        Set(center.availableAgentModels.map(\.id))
    }

    /// Mirrors AuxiliaryModelsViewModel.textCandidates: enabled models whose
    /// capabilities qualify for general auxiliary text work.
    private func candidateIDsForAuxiliary() -> Set<UUID> {
        Set(center.modelsByProvider.values.flatMap { $0 }
            .filter { $0.isEnabled && $0.supportsGeneralAuxiliaryLLM }
            .map(\.id))
    }

    /// Reload candidates fresh, then validate the staged choice against the
    /// reloaded list. A model disabled or deleted in the meantime renders the
    /// unavailable state instead of offering a dead choice.
    private func loadModelOptions(staged: UUID?) async {
        await center.reload()
        let candidates: [ModelProfile]
        switch request {
        case .setDefault:
            candidates = center.availableAgentModels
        case .setAuxiliary:
            candidates = center.modelsByProvider.values.flatMap { $0 }
                .filter { $0.isEnabled && $0.supportsGeneralAuxiliaryLLM }
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        default:
            candidates = []
        }
        let candidateIDs = Set(candidates.map(\.id))
        let stagedValid: Bool
        switch request {
        case .setDefault:
            stagedValid = staged.map(candidateIDs.contains) ?? false
        case .setAuxiliary:
            stagedValid = staged.map(candidateIDs.contains) ?? true
        default:
            stagedValid = false
        }
        guard stagedValid else {
            phase = .unavailable(t("所选模型已不可用，请重新选择。", "The selected model is no longer available. Choose again."))
            return
        }
        options = candidates.map { model in
            let provider = center.providers.first(where: { $0.id == model.providerID })
            let providerName = provider.flatMap { $0.displayName?.isEmpty == false ? $0.displayName : nil }
                ?? provider.map { ProviderPreset.preset(for: $0.kind).displayName }
                ?? t("未知提供方", "Unknown provider")
            return ModelOption(id: model.id, label: "\(model.displayName) · \(providerName)")
        }
        stagedModelID = staged
        currentSummary = summary(for: currentModelID())
        targetSummary = summary(for: staged)
        phase = .ready
    }

    private func stagedModelFromRequest() -> UUID? {
        switch request {
        case .setDefault(let id): return id
        case .setAuxiliary(let id): return id
        default: return nil
        }
    }

    private func currentModelID() -> UUID? {
        switch request {
        case .setDefault:
            return center.modelPreferences.defaultAgentModelID
        case .setAuxiliary:
            return center.modelPreferences.generalAuxiliaryLLMModelID
        default:
            return nil
        }
    }

    private func updateSummariesAfterSave(_ request: AgentPreferenceChangeRequest) {
        switch request {
        case .setDefault, .setAuxiliary:
            currentSummary = summary(for: currentModelID())
        case .setPreference(let setting, _):
            currentSummary = summary(for: setting.currentValue())
        }
    }

    private func summary(for value: Bool) -> String {
        value ? t("开", "On") : t("关", "Off")
    }

    private func summary(for modelID: UUID?) -> String {
        guard let modelID,
              let option = options.first(where: { $0.id == modelID }) else {
            if allowsInheritDefault && modelID == nil {
                return t("跟随默认模型", "Follow default model")
            }
            return t("未设置", "Not set")
        }
        return option.label
    }

    private func t(_ chinese: String, _ english: String) -> String {
        FloeL10n.bilingual(chinese: chinese, english: english)
    }
}

#endif
