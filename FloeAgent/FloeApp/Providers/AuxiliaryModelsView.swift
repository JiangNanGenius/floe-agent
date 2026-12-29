// FloeApp — Dedicated image generation/editing model routing.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeCore
import FloeProviders

struct AuxiliaryModelsView: View {
    @StateObject private var viewModel: AuxiliaryModelsViewModel

    init(center: ConversationCenter) {
        _viewModel = StateObject(wrappedValue: AuxiliaryModelsViewModel(center: center))
    }

    var body: some View {
        Form {
            Section {
                Picker("providers.auxiliary_models_view.general_auxiliary_llm", selection: $viewModel.generalLLMModelID) {
                    Text("providers.auxiliary_models_view.follow_the_main_chat_model").tag(Optional<UUID>.none)
                    ForEach(viewModel.textCandidates) { model in
                        Text(viewModel.label(for: model)).tag(Optional(model.id))
                    }
                }
                LabeledContent("providers.auxiliary_models_view.currently_in_use", value: viewModel.center.generalAuxiliaryModelLabel)
                    .font(FloeTheme.Typography.metadata)
            } header: {
                Text("providers.auxiliary_models_view.text_assistance")
            } footer: {
                Text("providers.auxiliary_models_view.used_for_memory_organization_user_profiles")
            }
            Section("model.capability.vision") {
                modelPicker(selection: $viewModel.visionModelID, models: viewModel.visionCandidates)
                Toggle("auxiliary.vision.reasoning", isOn: $viewModel.visionReasoningEnabled)
                Text("auxiliary.vision.reasoning.footer")
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
                if viewModel.visionCandidates.isEmpty {
                        Label("auxiliary.vision.empty", systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("providers.auxiliary_models_view.package_review", selection: $viewModel.packageReviewModelID) {
                    Text("providers.auxiliary_models_view.follow_the_general_auxiliary_llm").tag(Optional<UUID>.none)
                    ForEach(viewModel.packageReviewCandidates) { model in
                        Text(viewModel.label(for: model)).tag(Optional(model.id))
                    }
                }
                LabeledContent("providers.auxiliary_models_view.currently_in_use", value: viewModel.packageReviewModelLabel)
                    .font(FloeTheme.Typography.metadata)
                Text("providers.auxiliary_models_view.before_installing_a_python_package_floe")
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
            } header: {
                Text("providers.auxiliary_models_view.package_review_model")
            }

            Section {
                Toggle("providers.auxiliary_models_view.let_the_model_choose_the_image", isOn: $viewModel.autonomousImageRouting)
            } header: {
                Text("auxiliary.image.configuration")
            } footer: {
                Text("providers.auxiliary_models_view.lets_the_model_choose_configured_providers")
            }

            Section {
                Toggle("auxiliary.shared.toggle", isOn: Binding(
                    get: { viewModel.mode == .shared },
                    set: { viewModel.setSharedMode($0) }
                ))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("auxiliary.reference.setup")
                    Text("auxiliary.keychain.hint")
                }
            }

            if viewModel.mode == .shared {
                Section("auxiliary.shared.model") {
                    modelPicker(selection: $viewModel.sharedModelID, models: viewModel.sharedCandidates)
                    if viewModel.sharedCandidates.isEmpty {
                        Label("auxiliary.shared.empty", systemImage: "info.circle")
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Section("auxiliary.generation") {
                    modelPicker(selection: $viewModel.generationModelID, models: viewModel.generationCandidates)
                }
                Section("auxiliary.editing") {
                    modelPicker(selection: $viewModel.editingModelID, models: viewModel.editingCandidates)
                }
            }

            videoModelSection

            if let error = viewModel.errorMessage {
                Section { Text(error).foregroundStyle(FloeTheme.destructive) }
            }
        }
        .navigationTitle("more.auxiliary_models")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if viewModel.isSaving {
                    ProgressView()
                        .accessibilityLabel("providers.auxiliary_models_view.auto_saving")
                } else if viewModel.errorMessage != nil {
                    Label("providers.auxiliary_models_view.unsaved", systemImage: "exclamationmark.circle")
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(FloeTheme.destructive)
                } else {
                    Text("providers.auxiliary_models_view.auto_saved")
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task { await viewModel.load() }
        .onChange(of: viewModel.autonomousImageRouting) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.mode) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.generalLLMModelID) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.visionModelID) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.visionReasoningEnabled) { _, value in
            viewModel.saveVisionReasoning(value)
        }
        .onChange(of: viewModel.packageReviewModelID) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.sharedModelID) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.generationModelID) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.editingModelID) { _, _ in viewModel.scheduleSave() }
        .onChange(of: viewModel.videoModelID) { _, _ in viewModel.scheduleSave() }
        .onDisappear { viewModel.flushPendingSave() }
    }

    private func modelPicker(
        selection: Binding<UUID?>,
        models: [ModelProfile]
    ) -> some View {
        Picker("model.section.identity", selection: selection) {
            Text("auxiliary.not_configured").tag(Optional<UUID>.none)
            ForEach(models) { model in
                Text(viewModel.label(for: model)).tag(Optional(model.id))
            }
        }
    }

    private var videoModelSection: some View {
        Section {
            modelPicker(
                selection: $viewModel.videoModelID,
                models: viewModel.videoCandidates
            )
            // Honest inline state: a stored default that the runtime would
            // silently drop is surfaced here instead of failing later.
            if viewModel.storedVideoDefaultUnusable {
                Label(
                    "providers.auxiliary_models_view.the_selected_model_is_unavailable_choose",
                    systemImage: "exclamationmark.triangle"
                )
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.pending)
                .accessibilityIdentifier("auxiliary.video.defaultUnusable")
            }
        } header: {
            Text("providers.auxiliary_models_view.default_video_model")
        } footer: {
            Text("providers.auxiliary_models_view.add_and_maintain_video_models_under")
        }
    }
}

@MainActor
final class AuxiliaryModelsViewModel: ObservableObject {
    @Published var generalLLMModelID: UUID?
    @Published var autonomousImageRouting = false
    @Published var mode: AuxiliaryImageMode = .shared
    @Published var visionModelID: UUID?
    @Published var visionReasoningEnabled = false
    @Published var packageReviewModelID: UUID?
    @Published var sharedModelID: UUID?
    @Published var generationModelID: UUID?
    @Published var editingModelID: UUID?
    @Published var videoModelID: UUID?
    @Published private(set) var isSaving = false
    @Published var errorMessage: String?

    let center: ConversationCenter
    private let cloudPreferences = NSUbiquitousKeyValueStore.default
    private var hasLoaded = false
    private var saveTask: Task<Void, Never>?

    init(center: ConversationCenter) { self.center = center }

    var visionCandidates: [ModelProfile] { center.visionModels }
    var textCandidates: [ModelProfile] {
        center.modelsByProvider.values.flatMap { $0 }
            .filter { $0.isEnabled && $0.supportsGeneralAuxiliaryLLM }
            .sorted { $0.displayName < $1.displayName }
    }
    var packageReviewCandidates: [ModelProfile] { center.approvalModels }
    var packageReviewModelLabel: String {
        guard let id = center.modelPreferences.packageReviewModelID else {
            return center.generalAuxiliaryModelLabel
        }
        guard let model = packageReviewCandidates.first(where: { $0.id == id }) else {
            return FloeL10n.l("providers.auxiliary_models_view.the_selected_model_is_unavailable_choose")
        }
        return label(for: model)
    }

    var generationCandidates: [ModelProfile] {
        center.imageModels.filter {
            $0.capabilities.contains(.imageGeneration) && supports(.generate, model: $0)
        }
    }
    var editingCandidates: [ModelProfile] {
        center.imageModels.filter {
            $0.capabilities.contains(.imageEditing) && supports(.edit, model: $0)
        }
    }
    var sharedCandidates: [ModelProfile] {
        center.imageModels.filter {
            $0.capabilities.contains(.imageGeneration) && $0.capabilities.contains(.imageEditing)
                && supports(.generate, model: $0) && supports(.edit, model: $0)
        }
    }
    /// Same adapter-backed usability rule the runtime uses
    /// (`VideoModelRegistry.isUsable`), so this picker can never offer a
    /// model the agent would silently drop (for example a chat-only
    /// OpenAI/custom row that the old surface filter accepted).
    var videoCandidates: [ModelProfile] {
        center.videoModels.filter { model in
            guard let provider = center.providers.first(where: { $0.id == model.providerID }) else {
                return false
            }
            return VideoModelRegistry.isUsable(model: model, provider: provider)
        }
    }
    /// True when the stored default video model is NOT a usable runtime
    /// route (deleted, disabled, provider turned off or no shipped video
    /// adapter). The selection stays untouched — this only tells the truth
    /// inline instead of letting the runtime silently fall back.
    var storedVideoDefaultUnusable: Bool {
        guard videoModelID != nil else { return false }
        return !videoCandidates.contains(where: { $0.id == videoModelID })
    }

    func load() async {
        hasLoaded = false
        saveTask?.cancel()
        await center.reload()
        let preferences = center.modelPreferences
        generalLLMModelID = preferences.generalAuxiliaryLLMModelID
        mode = preferences.auxiliaryImageMode
        autonomousImageRouting = preferences.autonomousImageRouting == true
        visionModelID = preferences.visionModelID
        if cloudPreferences.object(
            forKey: ConversationCenter.auxiliaryVisionReasoningDefaultsKey
        ) != nil {
            visionReasoningEnabled = cloudPreferences.bool(
                forKey: ConversationCenter.auxiliaryVisionReasoningDefaultsKey
            )
            UserDefaults.standard.set(
                visionReasoningEnabled,
                forKey: ConversationCenter.auxiliaryVisionReasoningDefaultsKey
            )
        } else {
            visionReasoningEnabled = UserDefaults.standard.bool(
                forKey: ConversationCenter.auxiliaryVisionReasoningDefaultsKey
            )
        }
        packageReviewModelID = preferences.packageReviewModelID
        sharedModelID = preferences.sharedImageModelID
        generationModelID = preferences.imageGenerationModelID
        editingModelID = preferences.imageEditingModelID
        videoModelID = preferences.defaultVideoModelID
        hasLoaded = true
    }

    func saveVisionReasoning(_ enabled: Bool) {
        guard hasLoaded else { return }
        UserDefaults.standard.set(
            enabled,
            forKey: ConversationCenter.auxiliaryVisionReasoningDefaultsKey
        )
        cloudPreferences.set(
            enabled,
            forKey: ConversationCenter.auxiliaryVisionReasoningDefaultsKey
        )
        cloudPreferences.synchronize()
        FloeLogger(category: .sync).info(
            "auxiliaryVisionReasoningSaved enabled=\(enabled)"
        )
    }

    func setSharedMode(_ shared: Bool) {
        var preferences = ModelSelectionPreferences(
            visionModelID: visionModelID,
            auxiliaryImageMode: mode,
            sharedImageModelID: sharedModelID,
            imageGenerationModelID: generationModelID,
            imageEditingModelID: editingModelID
        )
        preferences.switchAuxiliaryMode(to: shared ? .shared : .separate) { id in
            center.imageModels.first(where: { $0.id == id })?.capabilities
        }
        mode = preferences.auxiliaryImageMode
        sharedModelID = preferences.sharedImageModelID
        generationModelID = preferences.imageGenerationModelID
        editingModelID = preferences.imageEditingModelID
    }

    func save() async {
        isSaving = true
        defer { isSaving = false }
        errorMessage = nil
        do {
            var preferences = center.modelPreferences
            preferences.generalAuxiliaryLLMModelID = generalLLMModelID
            preferences.visionModelID = visionModelID
            preferences.packageReviewModelID = packageReviewModelID
            preferences.autonomousImageRouting = autonomousImageRouting
            preferences.auxiliaryImageMode = mode
            preferences.sharedImageModelID = mode == .shared ? sharedModelID : nil
            preferences.imageGenerationModelID = mode == .separate ? generationModelID : nil
            preferences.imageEditingModelID = mode == .separate ? editingModelID : nil
            preferences.defaultVideoModelID = videoModelID
            try await center.saveModelPreferences(preferences)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Model routing is a preference, not an editor transaction. Persist it
    /// shortly after every change so leaving this screen cannot silently lose
    /// the auxiliary vision selection needed by a text-only model.
    func scheduleSave() {
        guard hasLoaded else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            await self.save()
        }
    }

    func flushPendingSave() {
        guard hasLoaded else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            await self?.save()
        }
    }

    func label(for model: ModelProfile) -> String {
        if model.id == AppleImagePlaygroundModelIdentity.profileID {
            return IDELanguageRunText.t("图乐园 · Apple", "Image Playground · Apple")
        }
        let provider = center.providers.first(where: { $0.id == model.providerID })
        return "\(model.displayName) · \(provider.map(providerName) ?? String(localized: "auxiliary.provider"))"
    }

    private func supports(_ operation: RemoteImageOperation, model: ModelProfile) -> Bool {
        if model.id == AppleImagePlaygroundModelIdentity.profileID {
            return operation == .generate && AppleImagePlaygroundService.systemIsAvailable
                && AppleImagePlaygroundModelIdentity.automaticRoutingEnabled()
        }
        guard let provider = center.providers.first(where: { $0.id == model.providerID }) else { return false }
        return ProviderEditorViewModel.supportsImageRoute(operation, model: model, provider: provider)
    }

    private func providerName(_ provider: ProviderProfile) -> String {
        let custom = provider.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.flatMap { $0.isEmpty ? nil : $0 }
            ?? ProviderPreset.preset(for: provider.kind).displayName
    }
}

#endif
