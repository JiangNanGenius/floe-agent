// SPDX-License-Identifier: MPL-2.0

import FloeCore
import Foundation
import SwiftUI

/// Device-local, bounded history of successfully selected profile IDs.
enum ComposerModelUsage {
    static let key = "composer.model.choices.v1"

    static func record(_ id: UUID, defaults: UserDefaults = .standard) {
        let previous = defaults.stringArray(forKey: key) ?? []
        defaults.set([id.uuidString] + Array(previous.prefix(29)), forKey: key)
    }

    static func shortcuts(eligible: Set<UUID>, defaults: UserDefaults = .standard) -> [UUID] {
        let choices = (defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))
            .filter { eligible.contains($0) }
        let counts = Dictionary(grouping: choices, by: { $0 }).mapValues { $0.count }
        var seen = Set<UUID>()
        let recent = choices.filter { seen.insert($0).inserted }
        let frequent = recent.filter { counts[$0, default: 0] > 1 }
            .sorted { counts[$0, default: 0] > counts[$1, default: 0] }.prefix(2)
        return Array((frequent + recent.filter { !frequent.contains($0) }).prefix(4))
    }
}

/// The model menu used by the thread composer on iPad and Mac. The host
/// supplies eligible models and performs any preparation needed to select one.
struct ThreadComposerModelMenu<Trigger: View, ExtraActions: View>: View {
    let models: [ModelProfile]
    let providers: [ProviderProfile]
    #if FLOE_UNIFIED_MAC
    @ObservedObject var balances: ProviderBalanceStore
    #elseif canImport(UIKit)
    @ObservedObject private var balances = ProviderBalanceStore.shared
    #endif
    var appleSystemModelID: String? = nil
    let selectedModelID: UUID?
    let onSelect: (ModelProfile) -> Void
    @ViewBuilder let trigger: () -> Trigger
    @ViewBuilder let extraActions: () -> ExtraActions

    var body: some View {
        Menu {
            #if canImport(UIKit) && !FLOE_UNIFIED_MAC
            let shortcuts = ComposerModelUsage.shortcuts(eligible: Set(models.map(\.id))).compactMap { id in
                models.first { $0.id == id }
            }
            if !shortcuts.isEmpty {
                Section(FloeL10n.bilingual(chinese: "常用与最近使用", english: "Frequent & recent")) {
                    ForEach(shortcuts) { model in
                        Button { onSelect(model) } label: {
                            Text(verbatim: model.displayName)
                            if model.providerID != ProviderProfile.onDeviceProviderID {
                                Text(verbatim: providerName(model.providerID))
                            }
                            if selectedModelID == model.id { Image(systemName: "checkmark") }
                        }
                        .accessibilityIdentifier("composer.recent." + model.id.uuidString)
                    }
                }
            }
            #endif
            ForEach(groups) { group in
                Section {
                    ForEach(group.models) { model in
                        Button { onSelect(model) } label: {
                            if selectedModelID == model.id {
                                Label { Text(verbatim: model.displayName) } icon: { Image(systemName: "checkmark") }
                            } else {
                                Text(verbatim: model.displayName)
                            }
                        }
                        .accessibilityIdentifier("composer.model.option.\(model.id.uuidString)")
                    }
                } header: {
                    sectionHeader(group)
                }
            }
            extraActions()
        } label: {
            trigger()
        }
    }

    private struct Group: Identifiable {
        let id: String
        let title: LocalizedStringKey
        var cloudProvider: String? = nil
        var beta = false
        let models: [ModelProfile]
    }

    private var groups: [Group] {
        let device = models.filter { $0.providerID == ProviderProfile.onDeviceProviderID }
        let local = device.filter { $0.remoteModelID != appleSystemModelID }
        let apple = device.filter { $0.remoteModelID == appleSystemModelID }
        var result: [Group] = []
        if !local.isEmpty {
            result.append(.init(id: "local-mlx", title: "composer.model.group.on_device", beta: true, models: sorted(local)))
        }
        if !apple.isEmpty {
            result.append(.init(id: "local-apple", title: "composer.model.group.apple", models: sorted(apple)))
        }
        let cloud = Dictionary(grouping: models.filter { $0.providerID != ProviderProfile.onDeviceProviderID }, by: \.providerID)
        let cloudGroups = cloud.map { id, models in
            Group(id: id.uuidString, title: "composer.model.group.cloud_prefix",
                cloudProvider: providerName(id), models: sorted(models))
        }.sorted { lhs, rhs in
            let order = (lhs.cloudProvider ?? "").localizedCaseInsensitiveCompare(rhs.cloudProvider ?? "")
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        return result + cloudGroups
    }

    private func sectionHeader(_ group: Group) -> some View {
        HStack(spacing: 6) {
            if let name = group.cloudProvider {
                let title = "\(String(localized: "composer.model.group.cloud_prefix")) · \(name)"
                #if FLOE_UNIFIED_MAC || canImport(UIKit)
                // Native menu section headers accept one text label.
                let amount = providers.first(where: { $0.id.uuidString == group.id }).flatMap { balances.summary($0) }
                Text(verbatim: title + (amount.map { " · " + $0 } ?? "")).privacySensitive()
                #else
                Text(verbatim: title)
                #endif
            } else {
                Text(group.title)
            }
            if group.beta {
                Text("localmodels.beta_badge")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(FloeTheme.pending)
            }
        }
    }

    private func providerName(_ id: UUID) -> String {
        guard let provider = providers.first(where: { $0.id == id }) else {
            return String(localized: "composer.model.group.unknown_provider")
        }
        let custom = provider.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.flatMap { $0.isEmpty ? nil : $0 } ?? provider.kind.rawValue
    }

    private func sorted(_ models: [ModelProfile]) -> [ModelProfile] {
        models.sorted { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
    }
}
