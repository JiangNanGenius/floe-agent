// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeTools
import FloeBiologyCore
import FloeBiologyEngine

/// Decorates the real adapter runner rather than defining another executor.
/// Tests can exercise the same boundary with genuine scoped stores/registry.
@MainActor final class BiologyToolCallBoundary {
    let access: BiologyHostAccess
    let hooks: BiologyLibraryHooks
    private let store: BiologyProjectStore?
    private let didMutate: @MainActor @Sendable (Set<UUID>, String) async throws -> Void
    init(access: BiologyHostAccess, hooks: BiologyLibraryHooks, store: BiologyProjectStore? = nil,
         didMutate: @escaping @MainActor @Sendable (Set<UUID>, String) async throws -> Void = { _, _ in }) {
        self.access = access; self.hooks = hooks; self.store = store; self.didMutate = didMutate
    }
    func wrap(_ original: AnyAgentTool) -> AnyAgentTool {
        var result = original
        result.run = { [self] data, context in try await execute(original, data: data, context: context) }
        return result
    }
    private func execute(_ tool: AnyAgentTool, data: Data, context: ToolContext) async throws -> ToolExecutionOutput {
        try tool.validateArguments(data)
        let value = try JSONDecoder().decode(BiologyJSON.self, from: data)
        let targets = try await access.validateTargets(value, name: tool.descriptor.name, context: context)
        let grant = try await access.grant(context)
        let mutation: BiologyLibraryMutation?
        if let id = value["projectID"]?.string.flatMap(UUID.init(uuidString:)), tool.descriptor.name == "biology.deleteProject" { mutation = .delete(projectID: id) }
        else if let id = value["projectID"]?.string.flatMap(UUID.init(uuidString:)), tool.descriptor.name == "biology.restoreDeleted" { mutation = .restore(projectID: id) }
        else { mutation = nil }
        let scope = BiologyHostCallScope(context: context, projects: grant.projects,
            canCreate: grant.canCreate, lifecycle: mutation != nil, recoveringNativeWorkers: false)
        if let mutation {
            let output = try await BiologyHostOperation.$scope.withValue(scope) {
                try await hooks.lifecycle(mutation, context) { try await tool.run(data, context) }
            }
            if output.exitStatus == 0 { try await didMutate(targets, tool.descriptor.name) }
            return output
        }
        let leases = try await access.acquire(targets)
        defer { for lease in leases { lease.release() } }
        let output = try await BiologyHostOperation.$scope.withValue(scope) { try await tool.run(data, context) }
        if output.exitStatus == 0, tool.descriptor.name == "biology.read",
           value["assetID"] == nil, value["runID"] == nil {
            return try await enrichSummary(output, arguments: value)
        }
        if output.exitStatus == 0, !BiologyToolSchemas.readOnlyNames.contains(tool.descriptor.name) {
            var changed = Set<UUID>()
            if let id = value["projectID"]?.string.flatMap(UUID.init(uuidString:)) { changed.insert(id) }
            if ["biology.create", "biology.importProject"].contains(tool.descriptor.name),
               let text = output.capturedOutput ?? (output.summary.isEmpty ? nil : output.summary),
               let result = try? JSONDecoder().decode(BiologyJSON.self, from: Data(text.utf8)),
               let created = result["id"]?.string.flatMap(UUID.init(uuidString:)) { changed.insert(created) }
            // A read-only sourceProjectID is not a modified target.
            try await didMutate(changed, tool.descriptor.name)
        }
        return output
    }
    /// Adds a compact, bounded locating index to a read-only project summary
    /// so a read-only assistant can find the right dataset, record, annotation
    /// or notes without N+1 reads. Never mutates the original or grants access.
    private func enrichSummary(_ output: ToolExecutionOutput, arguments: BiologyJSON) async throws -> ToolExecutionOutput {
        let text = output.capturedOutput ?? output.summary
        guard let decoded = try? JSONDecoder().decode(BiologyJSON.self, from: Data(text.utf8)),
              var fields = decoded.object,
              let rawID = arguments["projectID"]?.string, let id = UUID(uuidString: rawID),
              fields["id"]?.string?.lowercased() == id.uuidString.lowercased() else { return output }
        let notes = fields["notes"]?.string ?? ""
        var index: [String: BiologyJSON] = [
            "notesCharacters": .number(Double(notes.count)),
            "notesPreview": .string(String(notes.prefix(500)))
        ]
        if let store {
            let project = try await store.load(id)
            index["assets"] = .array(project.assets.prefix(128).map { asset in
                var entry: [String: BiologyJSON] = [
                    "assetID": .string(asset.id.uuidString),
                    "title": .string(String(asset.title.prefix(300))),
                    "kind": .string(asset.kind.rawValue),
                    "revision": .number(Double(asset.revision))
                ]
                if case .sequence(let records) = asset.payload {
                    entry["records"] = .array(records.prefix(16).enumerated().map { offset, record in
                        .object([
                            "record": .number(Double(offset)),
                            "name": .string(String(record.name.prefix(200))),
                            "symbols": .number(Double(record.sequence.count)),
                            "annotations": .array(record.annotations.prefix(32).map {
                                .object(["id": .string($0.id.uuidString), "name": .string(String($0.name.prefix(200))),
                                         "start": .number(Double($0.start)), "end": .number(Double($0.end))])
                            }),
                            "annotationCount": .number(Double(record.annotations.count))
                        ])
                    })
                }
                return .object(entry)
            })
            index["truncatedAssets"] = .bool(project.assets.count > 128)
            let files = BiologyOrganizationEngine.fileEntries(in: project)
            let annotations = BiologyOrganizationEngine.annotationEntries(in: project)
            index["organization"] = .object([
                "fileBackedAssets": .number(Double(files.filter(\.isFileBacked).count)),
                "derivedAssets": .number(Double(files.filter { $0.origin == "derived" }.count)),
                "sequenceAnnotations": .number(Double(annotations.count)),
                "savedSelections": .number(Double(files.filter(\.hasSavedSelection).count))
            ])
        }
        fields["referenceIndex"] = .object(index)
        let encoded = try BiologyCoding.encode(BiologyJSON.object(fields))
        var enriched = output
        let encodedText = String(decoding: encoded, as: UTF8.self)
        enriched.summary = String(encodedText.prefix(4096))
        enriched.summaryTruncated = encodedText.count > 4096
        enriched.capturedOutput = encodedText
        enriched.fullOutputSHA256 = StudioToolOutput.hash(encoded)
        return enriched
    }
}
#endif
