// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import UniformTypeIdentifiers

struct FloeThemeSettingsLink: View {
    @Environment(\.floeThemeLibrary) private var library
    @Environment(\.floeHolidayTheme) private var style
    @Environment(\.locale) private var locale
    @State private var showing = false
    var body: some View {
        Button { showing = true } label: {
            HStack {
                Text(FloeThemeCopy.title.key).foregroundStyle(.primary)
                Spacer()
                ThemeSwatch(style: style)
                Text(style?.title(locale) ?? "Floe").foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("appearance.themes")
        .sheet(isPresented: $showing) {
            NavigationStack { FloeThemeSettingsView(library: library ?? .shared) }
                #if os(macOS)
                .frame(minWidth: 420, idealWidth: 500, minHeight: 520, idealHeight: 660)
                #endif
        }
    }
}

private struct ThemeSwatch: View {
    let style: FloeThemeStyle?
    var body: some View {
        Circle().fill(LinearGradient(colors: [style?.primary.color ?? .blue, style?.secondary.color ?? .indigo],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 22, height: 22).accessibilityHidden(true)
    }
}

struct FloeThemeSettingsView: View {
    let library: FloeThemeLibrary
    @AppStorage private var key: String
    @AppStorage private var automatic: Bool
    @AppStorage private var reduced: Bool
    @AppStorage private var ambient: String
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.floeHolidayTheme) private var current
    @Environment(\.floeHolidayDay) private var day
    @Environment(\.floeHolidayCatalog) private var catalog
    @State private var picking = false
    @State private var git = false
    @State private var address = ""
    @State private var preview: Preview?
    @State private var issue: FloeThemeCopy?
    @State private var operation: Task<Void, Never>?
    @State private var request = UUID()
    @State private var removal: FloeThemeStyle?
    private struct Preview: Identifiable {
        let id = UUID()
        let source: String
        let package: FloeThemePackage
        let revision: Int
    }
    init(library: FloeThemeLibrary) {
        self.library = library
        _key = AppStorage(wrappedValue: "floe", FloeThemeLibrary.selectionKey, store: library.defaults)
        _automatic = AppStorage(wrappedValue: true, FloeHolidayEffects.enabledKey, store: library.defaults)
        _ambient = AppStorage(wrappedValue: FloeThemeStyle.Ambient.automatic, FloeThemeStyle.Ambient.preferenceKey, store: library.defaults)
        _reduced = AppStorage(wrappedValue: false, "floe.settings.reduceMotion", store: library.defaults)
    }

    private var activeHoliday: Bool { automatic && catalog?.holiday(on: day) != nil }
    private var daily: [FloeThemeStyle] { (catalog?.daily ?? []) + library.installed }
    private var selected: String { daily.contains { $0.id == key } ? key : "floe" }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(FloeThemeCopy.displayed.key)
                    Spacer()
                    ThemeSwatch(style: current)
                    Text(current?.title(locale) ?? "Floe").foregroundStyle(.secondary)
                }
                Toggle(FloeThemeCopy.auto.key, isOn: $automatic)
                    .accessibilityIdentifier("appearance.holidayEffects")
                Picker(FloeThemeCopy.ambient.key, selection: $ambient) {
                    Text(FloeThemeCopy.automatic.key).tag(FloeThemeStyle.Ambient.automatic)
                    ForEach(FloeThemeStyle.Ambient.allCases, id: \.rawValue) { effect in
                        Text(LocalizedStringKey("theme.appearance." + effect.rawValue)).tag(effect.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("theme.ambient")
            }
            Section {
                choice(nil)
                ForEach(daily) { style in
                    HStack {
                        choice(style)
                        if style.id.hasPrefix("user:") {
                            Button(role: .destructive) { removal = style } label: {
                                Image(systemName: "trash").frame(minWidth: 36, minHeight: 40)
                            }.buttonStyle(.borderless).accessibilityLabel(FloeThemeCopy.remove.key)
                        }
                    }
                }
            } header: { Text(FloeThemeCopy.daily.key) }
              footer: { if activeHoliday { Text(FloeThemeCopy.autoOff.key) } }
            Section {
                Button { picking = true } label: { Label(FloeThemeCopy.file.key, systemImage: "doc.badge.plus") }
                    .accessibilityIdentifier("theme.import.file")
                Button { address = ""; git = true } label: { Label(FloeThemeCopy.github.key, systemImage: "link") }
                    .accessibilityIdentifier("theme.import.github")
                if operation != nil {
                    HStack { ProgressView(); Spacer(); Button(FloeThemeCopy.cancel.key) { cancel() } }
                }
            }
        }
        .formStyle(.grouped)
        .floeThemeSidebarSurface()
        .navigationTitle(FloeThemeCopy.title.key)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(FloeThemeCopy.done.key) { cancel(); dismiss() }.accessibilityIdentifier("theme.done")
            }
        }
        .task { await library.load() }
        .onDisappear { cancel() }
        .onChange(of: phase) { _, next in if next == .background { cancel() } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json, UTType(filenameExtension: "floeTheme") ?? .data]) { result in
            do {
                let file = try result.get()
                begin(file.lastPathComponent) {
                    let scoped = file.startAccessingSecurityScopedResource()
                    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                    return try FloeThemeSource.read(file)
                }
            } catch { if (error as NSError).code != NSUserCancelledError { issue = .invalid } }
        }
        .alert(FloeThemeCopy.github.key, isPresented: $git) {
            TextField(verbatimPlaceholder, text: $address)
                #if canImport(UIKit)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            Button(FloeThemeCopy.preview.key) {
                let source = address
                begin(source) { try await FloeThemeSource.download(source) }
            }
            Button(FloeThemeCopy.cancel.key, role: .cancel) {}
        }
        .alert(FloeThemeCopy.remove.key, isPresented: present($removal), presenting: removal) { item in
            Button(FloeThemeCopy.remove.key, role: .destructive) {
                do { try library.remove(item.id) } catch { issue = .storage }
            }
            Button(FloeThemeCopy.cancel.key, role: .cancel) {}
        } message: { item in Text(verbatim: item.title(locale)) }
        .alert(issue?.key ?? FloeThemeCopy.invalid.key, isPresented: present($issue)) {
            Button(FloeThemeCopy.done.key, role: .cancel) {}
        }
        .sheet(item: $preview) { value in
            let replace = library.installed.contains { $0.id == value.package.style.id }
            ThemeImportPreview(style: value.package.style, source: value.source, replace: replace, reduced: reduced) {
                try library.apply(value.package, revision: value.revision, overridingHoliday: activeHoliday)
            }
        }
    }

    private var verbatimPlaceholder: String { "https://github.com/owner/repo" }

    private func present<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func choice(_ style: FloeThemeStyle?) -> some View {
        let id = style?.id ?? "floe"
        return Button {
            cancel()
            library.select(id, overridingHoliday: activeHoliday)
        } label: {
            HStack(spacing: 10) {
                ThemeSwatch(style: style)
                Text(style?.title(locale) ?? "Floe").lineLimit(2).layoutPriority(1)
                Spacer(minLength: 0)
                if let style {
                    FloeThemeLandscape(style: style, start: nil)
                        .frame(minWidth: 36, maxWidth: 150, minHeight: 34, maxHeight: 34)
                        .clipShape(RoundedRectangle(cornerRadius: style.compact ? 6 : 14))
                }
                Image(systemName: "checkmark").foregroundStyle(.tint).opacity(selected == id ? 1 : 0)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == id ? .isSelected : [])
        .accessibilityIdentifier("theme.choice." + id)
    }

    private func cancel() {
        request = UUID()
        operation?.cancel()
        operation = nil
    }

    private func begin(_ source: String, fetch: @escaping @Sendable () async throws -> FloeThemePackage) {
        cancel()
        let token = request
        operation = Task {
            let work = Task.detached(priority: .userInitiated) { try await fetch() }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            await library.load()
            guard token == request, !Task.isCancelled else { return }
            operation = nil
            switch result {
            case .success(let item):
                preview = Preview(source: source, package: item, revision: library.revision)
            case .failure(let error):
                if error is CancellationError { return }
                switch error {
                case FloeThemeFailure.address: issue = .address
                case FloeThemeFailure.tooLarge: issue = .large
                case FloeThemeFailure.download, is URLError: issue = .download
                default: issue = .invalid
                }
            }
        }
    }
}

private struct ThemeImportPreview: View {
    let style: FloeThemeStyle
    let source: String
    let replace: Bool
    let reduced: Bool
    let apply: @MainActor () throws -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @State private var failed = false
    private var animates: Bool { !reduceMotion && !reduced && style.motion != .none }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        ThemeSwatch(style: style)
                        Text(verbatim: style.title(locale)).font(.headline)
                        Spacer()
                        if let badge = style.badge {
                            Image(decorative: badge, scale: 2).resizable().frame(width: 42, height: 42)
                        }
                    }
                    if let author = style.author { Text(verbatim: author) }
                    Text(verbatim: source).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    FloeThemeLandscape(style: style, start: animates ? start : nil).frame(height: 224)
                        .overlay {
                            if !reduced && !reduceMotion && style.ambient != .none {
                                FloeThemeAtmosphere(effect: style.ambient.rawValue, density: style.density, speed: style.speed,
                                    wind: style.wind, theme: style, dark: scheme == .dark,
                                    active: phase == .active, preview: true)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: style.compact ? 6 : 17))
                    HStack {
                        ForEach([style.light, style.dark, style.primary, style.secondary].indices, id: \.self) { index in
                            [style.light, style.dark, style.primary, style.secondary][index].color
                                .frame(height: 26).clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                    }
                    if animates { Button(FloeThemeCopy.play.key) { start = .now } }
                }
                if failed { Text(FloeThemeCopy.storage.key).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle(FloeThemeCopy.preview.key)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(FloeThemeCopy.cancel.key) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(replace ? FloeThemeCopy.replace.key : FloeThemeCopy.apply.key) {
                        do { try apply(); dismiss() } catch { failed = true }
                    }.accessibilityIdentifier("theme.apply")
                }
            }
            .onAppear { if animates { start = .now } }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 430)
        #endif
    }
}

private enum FloeThemeCopy: String {
    case title, auto, ambient, automatic, displayed, daily, autoOff, file, github, preview, cancel, done, apply, replace, remove, play
    case invalid, large, address, download, storage
    var key: LocalizedStringKey { LocalizedStringKey("theme.appearance." + rawValue) }
}
