// SPDX-License-Identifier: MPL-2.0
#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import FloeCore
import FloeModels
import FloeProviders

extension FileImageReference: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try await FileImageReference.read(received.file)
        }
    }
}

struct RemoteImageCreationView: View {
    struct Start: Identifiable {
        let id = UUID()
        var useReferences = false
        var source: AttachmentRef?
    }

    @ObservedObject var center: FilesCenter
    let start: Start
    @Environment(\.dismiss) private var dismiss
    @State private var initialized = false
    @State private var seed: AttachmentRef?
    @State private var importTask: Task<Void, Never>?
    @State private var useReferences = false
    @State private var references = FileImageReferences()
    @State private var importing = false
    @State private var confirmClear = false
    @State private var pending: Submission?
    @State private var prompt = ""
    @State private var options: [FilesCenter.RemoteImageModelOption] = []
    @State private var selectedModelID: UUID?
    @State private var count = 1
    @State private var resolution = ""
    @State private var aspect = ""
    @State private var quality = ""
    @State private var isGenerating = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var nativeRequest: NativeImageRequest?
    private struct NativeImageRequest: Identifiable {
        let id = UUID()
        let input: AppleImagePlaygroundInput
    }

    private struct Submission {
        let option: FilesCenter.RemoteImageModelOption
        let prompt: String
        let selection: ImageGenerationSelection
        let count: Int
        let edit: FilesCenter.ConfirmedImageEdit?
    }

    private var selectedOption: FilesCenter.RemoteImageModelOption? {
        options.first { $0.id == selectedModelID }
    }

    private var contract: ImageGenerationPresetResolver.ParameterContract? {
        selectedOption?.contract
    }

    private var maximum: Int { contract?.maximumReferenceImages ?? 0 }
    private var canGenerate: Bool {
        initialized && !importing && !isGenerating && statusMessage == nil && selectedOption != nil
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && references.canSend(usingReferences: useReferences, maximum: maximum)
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Picker("files.image.mode", selection: Binding(get: { useReferences }, set: switchMode)) {
                        Text("files.image.text").tag(false)
                        Text("files.image.reference").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("files.image.mode")
                    if useReferences {
                        FileImageReferencePicker(
                            maximum: maximum, recent: center.recentFiles.filter { $0.kind == .image },
                            resolve: center.resolveURL(for:), references: $references,
                            importing: $importing, errorMessage: $errorMessage, seed: $seed, importTask: $importTask)
                    }
                    Section("files.remote_image_creation_view.image_description") {
                        TextEditor(text: $prompt).frame(minHeight: 110)
                            .accessibilityLabel(Text("files.remote_image_creation_view.image_description"))
                    }
                    modelSection
                }
                .disabled(importing || isGenerating || statusMessage != nil)
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
                if let statusMessage {
                    Section("files.remote_image_creation_view.result") {
                        Text(statusMessage)
                        Button("action.done") { dismiss() }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("files.files_view.generate_image")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") { dismiss() }.disabled(isGenerating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("canvas.artifact.action.generate", action: review)
                        .disabled(!canGenerate)
                        .accessibilityIdentifier("files.image.generate")
                }
            }
            .interactiveDismissDisabled(isGenerating)
            .overlay {
                if isGenerating {
                    ProgressView("files.remote_image_creation_view.generating")
                        .padding().background(.regularMaterial, in: Capsule())
                }
            }
            .task { initialize() }
            .onChange(of: selectedModelID) { _, _ in normalizeControls() }
            .alert("files.image.clear_title", isPresented: $confirmClear) {
                Button("files.image.clear_action", role: .destructive) {
                    references = FileImageReferences()
                    loadOptions(edit: false)
                }
                Button("action.cancel", role: .cancel) {}
            }
            .alert("files.image.confirm_title", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil } }
            ), presenting: pending) { request in
                Button("thread.send") { send(request) }
                Button("action.cancel", role: .cancel) {}
            } message: { request in
                Text(FloeL10n.l("files.image.confirm_body", request.edit?.references.images.count ?? 0,
                                request.option.providerTitle, request.option.title, request.count))
            }
            .sheet(item: $nativeRequest) { request in
                AppleImagePlaygroundManualSheet(input: request.input) { result in
                    guard nativeRequest?.id == request.id else { return }
                    nativeRequest = nil
                    switch result {
                    case .success(let image):
                        let format = ImageGenerationImageFormat(mimeType: image.mimeType,
                            fileExtension: image.fileExtension, uti: image.uti)
                        let saved = center.persistGeneratedImagesOutcome([image.data], operation: .generate, nativeFormats: [format])
                        if saved.failure == nil, saved.attachments.count == 1 { dismiss() }
                        else { errorMessage = IDELanguageRunText.t("未能保存图像，请重试。", "The image could not be saved. Try again.") }
                    case .failure(.cancelled): break
                    case .failure(let failure): errorMessage = AppleImagePlaygroundCopy.message(for: failure)
                    }
                }
            }
            .onDisappear {
                nativeRequest = nil
                importTask?.cancel()
            }
        }
    }

    private var modelSection: some View {
        Section("auxiliary.image_model") {
            if options.isEmpty {
                if useReferences {
                    Text("files.image.no_editor").foregroundStyle(.secondary)
                } else {
                    Text("files.remote_image_creation_view.no_available_model").foregroundStyle(.secondary)
                }
            } else if options.count == 1, let selectedOption {
                Text(selectedOption.title)
            } else {
                Picker("auxiliary.image_model", selection: $selectedModelID) {
                    Text(IDELanguageRunText.t("选择模型", "Choose a model")).tag(Optional<UUID>.none)
                    ForEach(options) { option in
                        Text(option.title + " · " + option.providerTitle).tag(Optional(option.id))
                    }
                }
            }
            if let selectedOption {
                Text(selectedOption.providerTitle).font(.caption).foregroundStyle(.secondary)
            }
            if let contract {
                parameter("workspace.workspace_canvas_view.aspect_ratio", choices: contract.aspectRatio, value: $aspect)
                parameter("providers.model_editor_view.resolution", choices: contract.resolution, value: $resolution)
                parameter("workspace.workspace_canvas_view.quality", choices: contract.quality, value: $quality)
                if contract.maximumCount > contract.minimumCount {
                    Stepper(FloeL10n.l("files.remote_image_creation_view.count", count), value: $count,
                            in: contract.minimumCount...contract.maximumCount)
                }
            }
        }
    }

    @ViewBuilder private func parameter(_ label: LocalizedStringKey, choices: [String], value: Binding<String>) -> some View {
        if !choices.isEmpty {
            Picker(label, selection: value) {
                Text("settings.general_settings_view.automatic").tag("")
                ForEach(choices, id: \.self) { Text($0).tag($0) }
            }
        }
    }

    private func initialize() {
        guard !initialized else { return }
        initialized = true
        let edit = start.useReferences || start.source != nil ||
            (center.remoteImageModelOptions(operation: .generate).allSatisfy {
                $0.id == AppleImagePlaygroundModelIdentity.profileID
            } && !center.remoteImageModelOptions(operation: .edit).isEmpty)
        loadOptions(edit: edit)
        if edit && maximum > 0 { seed = start.source }
    }

    private func switchMode(_ edit: Bool) {
        guard edit != useReferences, !importing, !isGenerating else { return }
        if !edit && !references.images.isEmpty { confirmClear = true }
        else { loadOptions(edit: edit) }
    }

    private func loadOptions(edit: Bool) {
        useReferences = edit
        errorMessage = nil
        let operation: RemoteImageOperation = edit ? .edit : .generate
        options = center.remoteImageModelOptions(operation: operation).filter {
            !edit || $0.contract.maximumReferenceImages > 0
        }
        let preferred = center.environment.conversationCenter.auxiliaryProviderAndModel(for: operation)?.1.id
        let automatic = options.filter { $0.id != AppleImagePlaygroundModelIdentity.profileID
            || AppleImagePlaygroundModelIdentity.automaticRoutingEnabled() }
        selectedModelID = automatic.first(where: { $0.id == preferred })?.id ?? automatic.first?.id
        normalizeControls()
    }

    private func normalizeControls() {
        count = contract?.minimumCount ?? 1
        resolution = contract?.defaultResolution ?? contract?.resolution.first ?? ""
        aspect = contract?.defaultAspectRatio ?? ""
        quality = contract?.defaultQuality ?? ""
    }

    private func review() {
        guard canGenerate, let selectedOption else { return }
        let selection = ImageGenerationSelection(aspectRatio: aspect.isEmpty ? nil : aspect,
            resolution: resolution.isEmpty ? nil : resolution, quality: quality.isEmpty ? nil : quality)
        let request = Submission(option: selectedOption,
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines), selection: selection, count: count,
            edit: useReferences ? .init(option: selectedOption, references: references) : nil)
        if useReferences { pending = request } else { send(request) }
    }

    private func send(_ request: Submission) {
        guard canGenerate, useReferences == (request.edit != nil),
              selectedOption?.id == request.option.id,
              references.images.map(\.id) == (request.edit?.references.images.map(\.id) ?? []) else { return }
        isGenerating = true
        errorMessage = nil
        Task { await generate(request) }
    }

    private func generate(_ request: Submission) async {
        defer { isGenerating = false }
        do {
            if request.edit == nil && request.option.id == AppleImagePlaygroundModelIdentity.profileID {
                guard center.environment.appleImagePlaygroundService.isAvailable else { throw AppleImagePlaygroundFailure.unavailable }
                let input = AppleImagePlaygroundInput(prompt: request.prompt)
                try input.validate()
                nativeRequest = NativeImageRequest(input: input)
                return
            }
            let (attachments, report) = try await center.performRemoteImageResult(
                operation: request.edit == nil ? .generate : .edit,
                prompt: request.prompt, count: request.count,
                modelID: request.option.id, selection: request.selection,
                agentInitiated: true, routing: .selected, confirmedEdit: request.edit
            )
            if report.isComplete {
                dismiss()
                return
            }
            var message = report.userSummary
            if !attachments.isEmpty {
                message += " " + FloeL10n.l("files.remote_image_creation_view.created_images_saved")
            }
            statusMessage = message
        } catch is FilesCenter.ConfirmedImageEdit.NeedsReview {
            loadOptions(edit: true)
            errorMessage = FloeL10n.l("files.image.review")
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct FileImageReferencePicker: View {
    let maximum: Int
    let recent: [AttachmentRef]
    let resolve: @MainActor (AttachmentRef) throws -> URL
    @Binding var references: FileImageReferences
    @Binding var importing: Bool
    @Binding var errorMessage: String?
    @Binding var seed: AttachmentRef?
    @Binding var importTask: Task<Void, Never>?
    @State private var showFiles = false
    @State private var photos: [PhotosPickerItem] = []
    private var remaining: Int { max(0, maximum - references.images.count) }

    var body: some View {
        Section {
            ForEach(Array(references.images.enumerated()), id: \.element.id) { index, image in
                HStack {
                    Image(decorative: image.preview, scale: 1)
                        .resizable().scaledToFit().frame(width: 84, height: 84)
                    Text(FloeL10n.l("files.image.reference_number", index + 1))
                    Spacer()
                    Button {
                        references.remove(image.id)
                        errorMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill").frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(FloeL10n.l("files.image.remove_reference", index + 1)))
                }
            }
            if importing { ProgressView() }
            if remaining > 0 {
                PhotosPicker(selection: $photos, maxSelectionCount: remaining, selectionBehavior: .ordered,
                             matching: .images, preferredItemEncoding: .compatible) {
                    Label("composer.attachment.photo_library", systemImage: "photo.on.rectangle")
                }
                .onChange(of: photos) { _, items in
                    guard !items.isEmpty else { return }
                    photos = []
                    add(items) { item in
                        guard let image = try await item.loadTransferable(type: FileImageReference.self)
                        else { throw FileImageReference.Failure.unreadable }
                        return image
                    }
                }
                Button("files.image.choose_files", systemImage: "folder") { showFiles = true }
                    .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image],
                                  allowsMultipleSelection: remaining > 1) { result in
                        switch result {
                        case .success(let urls): add(urls) { try await FileImageReference.read($0) }
                        case .failure: errorMessage = FloeL10n.l("files.image.import_failed")
                        }
                    }
                if !recent.isEmpty {
                    Menu("files.image.recent", systemImage: "clock") {
                        ForEach(recent) { item in
                            Button(item.displayName) { addRecent(item) }
                        }
                    }
                }
            }
        } header: {
            if maximum > 0 {
                Text(FloeL10n.l("workspace.workspace_canvas_view.reference_images", references.images.count, maximum))
            } else {
                Text("files.image.references")
            }
        } footer: {
            if maximum > 0 && references.images.count > maximum {
                Text(FloeL10n.l("files.image.reference_limit", maximum)).foregroundStyle(.red)
            } else {
                Text("files.image.reference_hint")
            }
        }
        .onChange(of: seed, initial: true) { _, value in
            if let source = value {
                seed = nil
                addRecent(source)
            }
        }

    }

    private func addRecent(_ source: AttachmentRef) {
        add([source]) { try await FileImageReference.read(resolve($0)) }
    }

    // Commit a selection together. A bad second file must not silently submit only the first.
    private func add<Item>(_ items: [Item], load: @escaping @MainActor (Item) async throws -> FileImageReference) {
        guard !importing, !items.isEmpty else { return }
        let limit = maximum
        guard items.count <= remaining else {
            errorMessage = FloeL10n.l("files.image.reference_limit", limit)
            return
        }
        errorMessage = nil
        importing = true
        importTask = Task { @MainActor in
            defer { importing = false; importTask = nil }
            do {
                var batch = references
                for item in items {
                    try Task.checkCancellation()
                    let image = try await load(item)
                    try Task.checkCancellation()
                    try batch.append(image, maximum: limit)
                }
                references = batch
            } catch is CancellationError {
                return
            } catch FileImageReference.Failure.size {
                errorMessage = FloeL10n.l("files.image.batch_limit")
            } catch {
                errorMessage = FloeL10n.l("files.image.import_failed")
            }
        }
    }
}
#endif
