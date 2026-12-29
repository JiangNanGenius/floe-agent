// FloeAppTests — Role-specific provider editor contracts.
//
// These tests pin the editor's role-specific decision rules WITHOUT a
// ConversationCenter, Keychain or network: every member under test is a pure
// static of ProviderEditorViewModel driven by the FloeProviders form spec.
// Offline only (the resolver probes shipped adapters, never the wire).

#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeProviders
@testable import FloeApp

@Suite("FloeApp.ProviderFormSpec")
@MainActor
struct ProviderFormSpecAppTests {

    private func chatModel(_ remoteID: String, providerID: UUID) -> ModelProfile {
        ModelProfile(
            providerID: providerID,
            remoteModelID: remoteID,
            displayName: remoteID,
            limits: ModelLimits(contextTokens: 128_000, maxOutputTokens: 16_384),
            capabilities: [.text, .tools]
        )
    }

    // MARK: - Supplier routes

    @Test("Gemini search selects the correct primary endpoint for each role")
    func geminiCatalogRoutes() throws {
        let catalog = try #require(ProviderCatalogIndex.loadBundled())
        let media = try #require(catalog.entry(presetID: "google"))
        let chat = try #require(catalog.entry(presetID: "google-gemini-chat"))
        let configured: Set<String> = [media.presetID, chat.presetID]
        func results(_ role: ProviderCatalogServiceRole, _ query: String,
                     _ filter: ProviderCatalogFilter = .all) -> [ProviderCatalogEntry] {
            ProviderCatalogPicker.entries(in: catalog, role: role, query: query, filter: filter,
                                          configuredPresetIDs: configured)
        }
        for name in ["Gemini", "谷歌", "generativelanguage.googleapis.com"] {
            // Search also matches model IDs on aggregators such as OpenRouter.
            let conversations = results(.conversation, name)
            #expect(conversations.first == chat)
            #expect(conversations.filter { $0.presetID == chat.presetID } == [chat])
            #expect(!conversations.contains(media))
            #expect(results(.image, name) == [media])
            #expect(results(.video, name) == [media])
        }
        #expect(results(.conversation, "", .configured) == [chat])
        #expect(results(.image, "", .configured) == [media])
        #expect(results(.conversation, "", .available).contains(chat))
        #expect(!results(.conversation, "").contains(media))
        #expect(chat.baseURL?.path == "/v1beta/openai")
        #expect(media.baseURL?.path == "/v1")
        #expect(catalog.entry(presetID: media.presetID) == media)
    }

    @Test("A media-only catalog never prefills the image route for chat")
    func olderGeminiCatalogKeepsManualChat() throws {
        let current = try #require(ProviderCatalogIndex.loadBundled())
        let media = try #require(current.entry(presetID: "google"))
        var document = current.document
        document.providers = [media]
        let older = try ProviderCatalogIndex.validated(from: JSONEncoder().encode(document))
        let chat = ProviderCatalogPicker.entries(in: older, role: .conversation, query: "",
                                                 filter: .all, configuredPresetIDs: [media.presetID])
        #expect(chat.isEmpty)
        #expect(older.entry(presetID: media.presetID) == media)
        #expect(ProviderEditorViewModel.presets(for: .conversation).contains(.custom))

        // Local entries are valid for the dedicated on-device segment.
        var local = media
        local.presetID = "offline"
        local.kind = .local
        local.authStyle = "none"
        document.providers = [local, media]
        let mixed = try ProviderCatalogIndex.validated(from: JSONEncoder().encode(document))
        let localMatches = ProviderCatalogPicker.entries(in: mixed, role: .conversation, query: "",
                                                         filter: .local, configuredPresetIDs: [])
        #expect(localMatches == [local])
    }

    @Test("Role preset lists show implemented routes only")
    func rolePresetLists() {
        #expect(
            ProviderEditorViewModel.presets(for: .image).map(\.id)
                == [.openAI, .volcengineArk, .volcengineAgentPlan, .alibabaStudio, .alibabaTokenPlan, .googleGemini, .kimiCode]
        )
        #expect(
            ProviderEditorViewModel.presets(for: .video).map(\.id)
                == [.volcengineArk, .volcengineAgentPlan, .alibabaStudio, .alibabaTokenPlan, .googleGemini]
        )
        // The video list can no longer contain a generic custom endpoint and
        // the image list no longer offers the dead generic custom route.
        #expect(!ProviderEditorViewModel.presets(for: .video).map(\.id).contains(.custom))
        #expect(!ProviderEditorViewModel.presets(for: .image).map(\.id).contains(.custom))
        #expect(!ProviderEditorViewModel.presets(for: .video).map(\.id).contains(.openAI))
        let chat = ProviderEditorViewModel.presets(for: .conversation).map(\.id)
        #expect(chat.contains(.openAI))
        #expect(chat.contains(.custom))
        #expect(!chat.contains(.googleGemini))
        #expect(!chat.contains(.local))
    }

    // MARK: - Verified media merge (no blanket stamp)

    @Test("Chat listing results are never blanket-stamped as image models")
    func mediaMergeNeverStampsUnverified() {
        let providerID = UUID()
        let spec = ProviderFormSpecResolver.resolve(
            role: .image,
            preset: .openAIResponses,
            baseURL: URL(string: "https://api.openai.com/v1")
        )
        let existing = ModelProfile(
            id: UUID(),
            providerID: providerID,
            remoteModelID: "gpt-image-2",
            displayName: "我的图像模型",
            limits: ModelLimits(contextTokens: 4_096, maxOutputTokens: 0),
            capabilities: [.imageGeneration],
            useSurfaces: .imageGeneration,
            isEnabled: false,
            isHiddenFromPrimaryPicker: true,
            explicitCapabilities: [.imageGeneration]
        )
        let discovered = [
            chatModel("gpt-image-2", providerID: providerID),
            chatModel("gpt-image-2.5-flare", providerID: providerID),
            chatModel("deepseek-chat", providerID: providerID)
        ]
        let outcome = ProviderEditorViewModel.mediaMergePlan(
            existing: [existing],
            discovered: discovered,
            spec: spec,
            providerID: providerID
        )
        // Existing row preserved byte-for-byte (disabled + explicit bits).
        let expectedCapabilities = ModelCapabilities.imageGeneration
        let preservedExistingRow = outcome.models.contains { model in
            model.id == existing.id && model.isEnabled == false
                && model.capabilities == expectedCapabilities
                && model.explicitCapabilities == expectedCapabilities
        }
        #expect(preservedExistingRow)
        // No duplicate for the already-known verified ID.
        #expect(outcome.models.filter { $0.remoteModelID == "gpt-image-2" }.count == 1)
        // The verified manifest model is added with the role contract.
        let flare = outcome.models.first(where: { $0.remoteModelID == "gpt-image-2.5-flare" })
        #expect(flare != nil)
        #expect((flare?.capabilities ?? []) == [.imageGeneration, .imageEditing])
        #expect((flare?.useSurfaces ?? []) == .imageGeneration)
        #expect(flare?.isHiddenFromPrimaryPicker == true)
        #expect(flare?.providerID == providerID)
        // The chat model is skipped, never converted.
        #expect(outcome.skippedRemoteIDs == ["deepseek-chat"])
        #expect(!outcome.models.contains(where: { $0.remoteModelID == "deepseek-chat" }))
    }

    @Test("Agent Plan listing can add its own image model but never a PAYG one")
    func agentPlanMediaMergeIsolation() {
        let providerID = UUID()
        let entry = ProviderCatalogEntry(
            presetID: "volcengine-agent-plan",
            name: "Volcengine Agent Plan",
            kind: .custom,
            defaultProtocol: .openAIChatCompletions,
            baseURL: ProviderPreset.volcengineAgentPlan.defaultBaseURL,
            domains: ["ark.cn-beijing.volces.com"],
            models: ["ark-code-latest"],
            availability: .available,
            upstreamID: "volcengine-agent-plan",
            authStyle: "bearer",
            serviceOffers: [
                ProviderCatalogServiceOffer(role: .image, models: ["doubao-seedream-5.0-lite"])
            ]
        )
        let spec = ProviderFormSpecResolver.resolve(
            role: .image,
            preset: .volcengineAgentPlan,
            baseURL: ProviderPreset.volcengineAgentPlan.defaultBaseURL,
            catalogEntry: entry
        )
        let outcome = ProviderEditorViewModel.mediaMergePlan(
            existing: [],
            discovered: [
                chatModel("doubao-seedream-5.0-lite", providerID: providerID),
                chatModel("doubao-seedream-5-0-lite-260128", providerID: providerID)
            ],
            spec: spec,
            providerID: providerID
        )
        #expect(outcome.models.map(\.remoteModelID) == ["doubao-seedream-5.0-lite"])
        #expect(outcome.skippedRemoteIDs == ["doubao-seedream-5-0-lite-260128"])
    }

    @Test("Kimi Code account listings remain the trusted image source")
    func mediaMergeTrustsKimiListing() {
        let providerID = UUID()
        let spec = ProviderFormSpecResolver.resolve(
            role: .image,
            preset: .kimiCode,
            baseURL: ProviderPreset.kimiCode.defaultBaseURL
        )
        #expect(spec.trustsDiscoveryForMedia)
        let outcome = ProviderEditorViewModel.mediaMergePlan(
            existing: [],
            discovered: [chatModel("account-image-model-9", providerID: providerID)],
            spec: spec,
            providerID: providerID
        )
        #expect(outcome.skippedRemoteIDs.isEmpty)
        #expect(outcome.verifiedAddedIDs.count == 1)
        #expect(outcome.models.first?.capabilities.contains(.imageGeneration) == true)
    }

    @Test("Video verified merge follows the video manifest only")
    func mediaMergeVideo() {
        let providerID = UUID()
        let spec = ProviderFormSpecResolver.resolve(
            role: .video,
            preset: .volcengineArk,
            baseURL: ProviderPreset.volcengineArk.defaultBaseURL
        )
        let outcome = ProviderEditorViewModel.mediaMergePlan(
            existing: [],
            discovered: [
                chatModel("doubao-seedance-2-5-260628", providerID: providerID),
                chatModel("doubao-seed-1-6-250615", providerID: providerID)
            ],
            spec: spec,
            providerID: providerID
        )
        #expect(outcome.verifiedAddedIDs.count == 1)
        #expect(outcome.skippedRemoteIDs == ["doubao-seed-1-6-250615"])
        let staged = outcome.models.first
        #expect(staged?.capabilities.contains(.videoGeneration) == true)
        #expect(staged?.capabilities.contains(.imageGeneration) == false)
    }

    @Test("Subscription probe only uses an actually selected chat row")
    func chatProbeSelectionContract() {
        let providerID = UUID()
        let first = chatModel("first-chat", providerID: providerID)
        let second = chatModel("second-chat", providerID: providerID)
        let media = ModelProfile(
            providerID: providerID,
            remoteModelID: "selected-image",
            displayName: "image",
            limits: ModelLimits(contextTokens: 32_768, maxOutputTokens: 0),
            capabilities: [.imageGeneration, .imageEditing],
            useSurfaces: .imageGeneration
        )
        // No selection: the existence of candidates is not consent to spend.
        #expect(ProviderEditorViewModel.chatProbeModelRemoteID(
            defaultModelID: nil,
            selectedModelIDs: [],
            candidates: [first, second, media]
        ) == nil)
        // Unselected default + one selected row: never probe the default.
        #expect(ProviderEditorViewModel.chatProbeModelRemoteID(
            defaultModelID: first.id,
            selectedModelIDs: [second.id, media.id],
            candidates: [first, second, media]
        ) == "second-chat")
        // A selected default wins.
        #expect(ProviderEditorViewModel.chatProbeModelRemoteID(
            defaultModelID: first.id,
            selectedModelIDs: [first.id, second.id],
            candidates: [first, second, media]
        ) == "first-chat")
        // Only a media row selected: no chat probe.
        #expect(ProviderEditorViewModel.chatProbeModelRemoteID(
            defaultModelID: nil,
            selectedModelIDs: [media.id],
            candidates: [first, media]
        ) == nil)
    }

    // MARK: - New-add selection gate

    @Test("A brand-new add requires one selection; edits keep the empty-provider path")
    func newAddSelectionGate() throws {
        let gate = ProviderEditorViewModel.newAddSelectionGateIssue(
            isNewProvider: true, selectedCount: 0
        )
        #expect(gate?.messageKey == "providers.no_models")
        #expect(ProviderEditorViewModel.newAddSelectionGateIssue(
            isNewProvider: true, selectedCount: 1
        ) == nil)
        #expect(ProviderEditorViewModel.newAddSelectionGateIssue(
            isNewProvider: false, selectedCount: 0
        ) == nil)
        // The message key is an existing bilingual catalog entry, so the
        // rejection is readable before any new string lands.
        let message = ProviderEditorViewModel.presentableMessage(for: try #require(gate))
        #expect(!message.isEmpty)
        #expect(message != "providers.no_models")
    }

    // MARK: - Role-default refresh without overwrite

    @Test("A saved video add fills only a missing default with an adapter-usable route")
    func videoDefaultFill() {
        let providerID = UUID()
        let provider = ProviderProfile(
            id: providerID,
            kind: .volcengineArk,
            wireProtocol: .openAIChatCompletions,
            baseURL: ProviderPreset.volcengineArk.defaultBaseURL
        )
        let videoModel = ModelProfile(
            providerID: providerID,
            remoteModelID: "doubao-seedance-2-5-260628",
            displayName: "Seedance 2.5",
            limits: ModelLimits(contextTokens: 32_768, maxOutputTokens: 0),
            capabilities: [.videoGeneration],
            useSurfaces: .videoGeneration,
            isHiddenFromPrimaryPicker: true
        )
        var preferences = ModelSelectionPreferences()
        preferences.defaultVideoModelID = nil
        let filled = ProviderEditorViewModel.fillingMissingRoleDefaults(
            preferences, canonical: [videoModel], role: .video, provider: provider
        )
        #expect(filled.defaultVideoModelID == videoModel.id)
        // An existing global default is never overwritten.
        let other = UUID()
        preferences.defaultVideoModelID = other
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            preferences, canonical: [videoModel], role: .video, provider: provider
        ).defaultVideoModelID == other)
        // A model on a kind without a shipped video adapter never becomes
        // the default (this is exactly the UI/runtime filter mismatch).
        let openAIProvider = ProviderProfile(
            kind: .openAI,
            wireProtocol: .openAIChatCompletions,
            baseURL: ProviderPreset.openAIResponses.defaultBaseURL
        )
        let stale = ModelProfile(
            providerID: openAIProvider.id,
            remoteModelID: "gpt-no-video-route",
            displayName: "Stale",
            limits: ModelLimits(contextTokens: 32_768, maxOutputTokens: 0),
            capabilities: [.videoGeneration],
            useSurfaces: .videoGeneration
        )
        var empty = ModelSelectionPreferences()
        empty.defaultVideoModelID = nil
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            empty, canonical: [stale], role: .video, provider: openAIProvider
        ).defaultVideoModelID == nil)
        // A disabled provider fills nothing.
        var disabled = provider
        disabled.isEnabled = false
        var prefs2 = ModelSelectionPreferences()
        prefs2.defaultVideoModelID = nil
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            prefs2, canonical: [videoModel], role: .video, provider: disabled
        ).defaultVideoModelID == nil)
    }

    @Test("A saved image add respects the auxiliary mode and never overwrites")
    func imageDefaultFill() {
        let providerID = UUID()
        let provider = ProviderProfile(
            id: providerID,
            kind: .openAI,
            wireProtocol: .openAIResponses,
            baseURL: ProviderPreset.openAIResponses.defaultBaseURL
        )
        let generateOnly = ModelProfile(
            providerID: providerID,
            remoteModelID: "gpt-image-2",
            displayName: "GPT Image 2",
            limits: ModelLimits(contextTokens: 32_768, maxOutputTokens: 0),
            capabilities: [.imageGeneration],
            useSurfaces: .imageGeneration,
            isHiddenFromPrimaryPicker: true
        )
        let both = ModelProfile(
            providerID: providerID,
            remoteModelID: "gpt-image-2.5-flare",
            displayName: "GPT Image 2.5 Flare",
            limits: ModelLimits(contextTokens: 32_768, maxOutputTokens: 0),
            capabilities: [.imageGeneration, .imageEditing],
            useSurfaces: .imageGeneration,
            isHiddenFromPrimaryPicker: true
        )
        // Shared mode needs a model that can do both operations.
        var shared = ModelSelectionPreferences(auxiliaryImageMode: .shared)
        shared.sharedImageModelID = nil
        let filledShared = ProviderEditorViewModel.fillingMissingRoleDefaults(
            shared, canonical: [generateOnly, both], role: .image, provider: provider
        )
        #expect(filledShared.sharedImageModelID == both.id)
        let keepID = UUID()
        shared.sharedImageModelID = keepID
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            shared, canonical: [both], role: .image, provider: provider
        ).sharedImageModelID == keepID)
        // Separate mode fills only the missing slots.
        var separate = ModelSelectionPreferences(auxiliaryImageMode: .separate)
        let filledSeparate = ProviderEditorViewModel.fillingMissingRoleDefaults(
            separate, canonical: [generateOnly, both], role: .image, provider: provider
        )
        #expect(filledSeparate.imageGenerationModelID == generateOnly.id)
        #expect(filledSeparate.imageEditingModelID == both.id)
        separate.imageGenerationModelID = both.id
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            separate, canonical: [generateOnly, both], role: .image, provider: provider
        ).imageGenerationModelID == both.id)

        var editOnly = both
        editOnly.id = UUID()
        editOnly.capabilities = [.imageEditing]
        var foreign = editOnly
        foreign.providerID = UUID()
        var disabled = editOnly
        disabled.isEnabled = false
        #expect(!ProviderEditorViewModel.supportsImageRoute(.edit, model: foreign, provider: provider))
        #expect(!ProviderEditorViewModel.supportsImageRoute(.edit, model: disabled, provider: provider))
        let editFirst = [editOnly, generateOnly]
        let split = ProviderEditorViewModel.fillingMissingRoleDefaults(
            .init(auxiliaryImageMode: .separate), canonical: editFirst, role: .image, provider: provider)
        #expect(split.imageGenerationModelID == generateOnly.id)
        #expect(split.imageEditingModelID == editOnly.id)
        let sharedOnly = ProviderEditorViewModel.fillingMissingRoleDefaults(
            .init(auxiliaryImageMode: .shared), canonical: editFirst, role: .image, provider: provider)
        #expect(sharedOnly.sharedImageModelID == nil)
        let editAlone = ProviderEditorViewModel.fillingMissingRoleDefaults(
            .init(auxiliaryImageMode: .separate), canonical: [editOnly], role: .image, provider: provider)
        #expect(editAlone.imageGenerationModelID == nil)
        #expect(editAlone.imageEditingModelID == editOnly.id)
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            split, canonical: [both], role: .image, provider: provider
        ).imageEditingModelID == editOnly.id)
    }

    @Test("The conversation role path is untouched by the media fill")
    func conversationFillUnchanged() {
        var preferences = ModelSelectionPreferences()
        preferences.defaultAgentModelID = nil
        let provider = ProviderProfile(
            kind: .openAI,
            wireProtocol: .openAIResponses,
            baseURL: ProviderPreset.openAIResponses.defaultBaseURL
        )
        let model = chatModel("gpt-5", providerID: provider.id)
        #expect(ProviderEditorViewModel.fillingMissingRoleDefaults(
            preferences, canonical: [model], role: .conversation, provider: provider
        ) == preferences)
    }
}
#endif
