// SPDX-License-Identifier: MPL-2.0
import FloeCore
import FloeProviders
import SwiftUI

enum MacAuxiliaryRole: CaseIterable {
    case text, vision, sharedImage, imageGeneration, imageEditing

    func selection(in preferences: ModelSelectionPreferences) -> UUID? {
        switch self {
        case .text: preferences.generalAuxiliaryLLMModelID
        case .vision: preferences.visionModelID
        case .sharedImage: preferences.sharedImageModelID
        case .imageGeneration: preferences.imageGenerationModelID
        case .imageEditing: preferences.imageEditingModelID
        }
    }

    func accepts(_ model: ModelProfile) -> Bool {
        switch self {
        case .text: model.supportsGeneralAuxiliaryLLM
        case .vision: model.supportsAuxiliaryVisionSurface
        case .sharedImage:
            model.supportsImageGenerationSurface
                && model.capabilities.contains(.imageGeneration)
                && model.capabilities.contains(.imageEditing)
        case .imageGeneration:
            model.supportsImageGenerationSurface && model.capabilities.contains(.imageGeneration)
        case .imageEditing:
            model.supportsImageGenerationSurface && model.capabilities.contains(.imageEditing)
        }
    }

    /// Field name in `ModelSelectionPreferences` for iCloud change tracking.
    var preferenceField: String {
        switch self {
        case .text: "generalAuxiliaryLLMModelID"
        case .vision: "visionModelID"
        case .sharedImage: "sharedImageModelID"
        case .imageGeneration: "imageGenerationModelID"
        case .imageEditing: "imageEditingModelID"
        }
    }

    var isImage: Bool {
        switch self {
        case .text, .vision: false
        case .sharedImage, .imageGeneration, .imageEditing: true
        }
    }
}

struct MacAuxiliaryModelsView: View {
    @ObservedObject var workspace: HostAgentWorkspace
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("mac.aux.title").font(.headline).padding()
            controls
        }.frame(minWidth: 440, minHeight: 340)
        #if FLOE_MAC_HOST_SMOKE
        .onAppear { workspace.smokeAuxiliaryModelsMounted = true }
        .onDisappear { workspace.smokeAuxiliaryModelsMounted = false }
        #endif
    }

    private var controls: some View {
        Form {
            Section {
                picker(.text, label: "mac.aux.text", fallback: "mac.aux.follow")
            } footer: { Text("mac.aux.text.detail") }
            Section {
                picker(.vision, label: "mac.aux.vision", fallback: "mac.aux.none")
                Toggle("mac.aux.reasoning", isOn: $workspace.auxiliaryVisionReasoning)
                    .disabled(workspace.selectedAuxiliary(.vision) == nil)
            } footer: { Text("mac.aux.vision.detail") }
            Section {
                Toggle("mac.aux.image.routing", isOn: Binding(get: { workspace.auxiliaryPreferences.autonomousImageRouting == true },
                                                            set: workspace.setAutonomousImageRouting))
            } footer: { Text("mac.aux.image.routing.detail") }
            Section {
                Toggle(MacImageWorkbenchText.t("生成与编辑共用模型", "Use one model for generation and editing"),
                       isOn: Binding(get: { workspace.auxiliaryPreferences.auxiliaryImageMode == .shared },
                                     set: { workspace.setAuxiliaryImageMode($0 ? .shared : .separate) }))
                    .accessibilityIdentifier("settings.auxiliaryModels.imageMode")
            } footer: {
                Text(MacImageWorkbenchText.t(
                    "共用模式要求模型同时支持生成与编辑；分开模式可分别选择。切换时仅保留模型实际支持的角色。",
                    "Shared mode requires both generation and editing support; separate mode chooses each role independently. Switching keeps only roles the model supports."))
            }
            if workspace.auxiliaryPreferences.auxiliaryImageMode == .shared {
                Section {
                    picker(.sharedImage,
                           labelText: MacImageWorkbenchText.t("共用图像模型", "Shared image model"),
                           fallback: "mac.aux.none")
                        .accessibilityIdentifier("settings.auxiliaryModels.sharedImage")
                    if workspace.auxiliaryCandidates(.sharedImage).isEmpty {
                        Text(MacImageWorkbenchText.t(
                            "暂无同时支持生成与编辑的可用模型，可切换为分开配置。",
                            "No available model supports both generation and editing; switch to separate models."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(MacImageWorkbenchText.t("共用图像模型", "Shared image model"))
                } footer: {
                    Text(MacImageWorkbenchText.t(
                        "作为任务图像生成、参考图编辑和图像工作台的默认模型。",
                        "Default route for task image generation, reference-image editing and the image workbench."))
                }
            } else {
                Section {
                    picker(.imageGeneration,
                           labelText: MacImageWorkbenchText.t("图像生成模型", "Image generation model"),
                           fallback: "mac.aux.none")
                        .accessibilityIdentifier("settings.auxiliaryModels.imageGeneration")
                } header: {
                    Text(MacImageWorkbenchText.t("图像生成", "Image generation"))
                } footer: {
                    Text(MacImageWorkbenchText.t(
                        "用于 image.generate 和不带参考图的生成请求。",
                        "Used by image.generate and requests without reference images."))
                }
                Section {
                    picker(.imageEditing,
                           labelText: MacImageWorkbenchText.t("图像编辑模型", "Image editing model"),
                           fallback: "mac.aux.none")
                        .accessibilityIdentifier("settings.auxiliaryModels.imageEditing")
                } header: {
                    Text(MacImageWorkbenchText.t("图像编辑", "Image editing"))
                } footer: {
                    Text(MacImageWorkbenchText.t(
                        "用于带参考图的图像编辑；未配置时不会在非自动模式下静默改用其他模型。",
                        "Used for edits with reference images; when unset, non-autonomous routing never silently substitutes another model."))
                }
            }
            Section {
                Picker("mac.aux.reviewer", selection: Binding(get: { workspace.approvalModelID },
                       set: workspace.setApprovalModelID)) {
                    Text("mac.aux.none").tag(UUID?.none)
                    ForEach(workspace.providers.filter { $0.profile.isEnabled && $0.model.isEnabled && $0.model.supportsApprovalSurface }, id: \.model.id) {
                        Text(label($0)).tag(Optional($0.model.id))
                    }
                }.disabled(workspace.savingApprovalMode)
            } footer: { Text("mac.aux.reviewer.detail") }

        }
        .formStyle(.grouped)
        .accessibilityIdentifier("settings.auxiliaryModels")
    }

    private func picker(_ role: MacAuxiliaryRole, label title: LocalizedStringKey, fallback: LocalizedStringKey) -> some View {
        pickerContent(role, label: Text(title), fallback: fallback)
    }

    private func picker(_ role: MacAuxiliaryRole, labelText title: String, fallback: LocalizedStringKey) -> some View {
        pickerContent(role, label: Text(title), fallback: fallback)
    }

    private func pickerContent<L: View>(_ role: MacAuxiliaryRole, label: L, fallback: LocalizedStringKey) -> some View {
        Picker(selection: Binding(get: { role.selection(in: workspace.auxiliaryPreferences) },
                                  set: { workspace.setAuxiliaryModel($0, for: role) })) {
            Text(fallback).tag(UUID?.none)
            if let saved = role.selection(in: workspace.auxiliaryPreferences), workspace.selectedAuxiliary(role) == nil {
                Text("mac.aux.unavailable").tag(Optional(saved))
            }
            ForEach(workspace.auxiliaryCandidates(role), id: \.model.id) {
                Text(self.label($0)).tag(Optional($0.model.id))
            }
        } label: {
            label
        }
    }

    private func label(_ record: HostAgentProvider) -> String {
        [record.profile.displayName ?? record.profile.baseURL.host ?? record.profile.kind.rawValue,
         record.model.displayName].joined(separator: " · ")
    }
}
