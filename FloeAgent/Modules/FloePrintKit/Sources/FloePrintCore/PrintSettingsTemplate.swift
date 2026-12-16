// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Validated machine, process and layer-height configuration shared by the
/// project, per-plate overrides and reusable preset templates.
public nonisolated struct PrintSettingsFile: Codable, Equatable, Sendable {
    public var preset: PrintPreset
    public var layerHeight: Double
    public var processSettings: [String: Double]
    public var machine: PrintMachineConfiguration

    public init(preset: PrintPreset, layerHeight: Double,
                processSettings: [String: Double], machine: PrintMachineConfiguration) {
        self.preset = preset
        self.layerHeight = layerHeight
        self.processSettings = processSettings
        self.machine = machine
    }

    public func validated() throws -> Self {
        try machine.validate()
        guard layerHeight.isFinite, preset.layerHeightRange.contains(layerHeight) else {
            throw PrintError.invalidSetting("layer height")
        }
        var value = self
        value.processSettings = try PrintInput.validatedOverrides(processSettings, preset: preset)
        if let embedded = value.processSettings.removeValue(forKey: preset == .genericMarlinPLA ? "sliceHeight" : "slaSlice"),
           embedded != layerHeight { throw PrintError.invalidSetting("layer height") }
        value.processSettings = Self.resolvedProcessSettings(value.processSettings, preset: preset)
        return value
    }

    /// Display, persistence and slicing share one resolved set of defaults.
    /// Missing keys must not fall through to a different engine preset.
    public nonisolated static func resolvedProcessSettings(_ saved: [String: Double]?, preset: PrintPreset) -> [String: Double] {
        let defaults: [String: Double]
        switch preset {
        case .genericMarlinPLA:
            defaults = ["sliceFillSparse": 0.15, "sliceShells": 2, "sliceTopLayers": 4, "sliceBottomLayers": 4,
                        "outputFeedrate": 45, "sliceSupportEnable": 0, "sliceSupportDensity": 0.15, "sliceSupportAngle": 45]
        case .genericCTBV3:
            defaults = ["slaLayerOn": 2.5, "slaBaseOn": 25, "slaShell": 0,
                        "slaSupportEnable": 0, "slaSupportDensity": 0.15, "slaSupportSize": 0.4, "slaSupportLayers": 5]
        }
        // Known Build 322 aliases migrate without dropping unknown settings.
        // Invalid/ambiguous values remain visible and fail the ordinary
        // validation path instead of silently changing the print.
        let normalized = (try? PrintInput.validatedOverrides(saved ?? [:], preset: preset)) ?? saved ?? [:]
        return defaults.merging(normalized) { _, explicit in explicit }
    }
}

/// A reusable, validated machine + process template. Built-in templates are
/// generic starting points and never certify manufacturer hardware.
public nonisolated struct PrintPresetTemplate: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var settings: PrintSettingsFile
    /// Non-nil only for immutable built-in templates.
    public let builtInKey: String?

    public init(id: UUID = UUID(), name: String, settings: PrintSettingsFile, builtInKey: String? = nil) {
        self.id = id
        self.name = name
        self.settings = settings
        self.builtInKey = builtInKey
    }

    public func validated() throws -> Self {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 160,
              builtInKey == nil || builtInKey!.utf8.count <= 64 else {
            throw PrintError.invalidSetting("template name")
        }
        var copy = self
        copy.name = trimmed
        copy.settings = try settings.validated()
        return copy
    }

    public static func defaults(for preset: PrintPreset) -> PrintSettingsFile {
        PrintSettingsFile(preset: preset,
                          layerHeight: preset == .genericMarlinPLA ? 0.2 : 0.05,
                          processSettings: PrintSettingsFile.resolvedProcessSettings(nil, preset: preset),
                          machine: .generic(for: preset))
    }

    public static func builtIns(for preset: PrintPreset) -> [PrintPresetTemplate] {
        switch preset {
        case .genericMarlinPLA:
            return [
                .init(id: UUID(uuidString: "F10E0001-0000-4000-8000-000000000001")!,
                      name: "Fine 0.12 mm",
                      settings: fdm(layer: 0.12, feed: 40, infill: 0.20, shells: 3), builtInKey: "fdm-fine"),
                .init(id: UUID(uuidString: "F10E0001-0000-4000-8000-000000000002")!,
                      name: "Standard 0.20 mm",
                      settings: fdm(layer: 0.20, feed: 45, infill: 0.15, shells: 2), builtInKey: "fdm-standard"),
                .init(id: UUID(uuidString: "F10E0001-0000-4000-8000-000000000003")!,
                      name: "Fast 0.28 mm",
                      settings: fdm(layer: 0.28, feed: 60, infill: 0.12, shells: 2), builtInKey: "fdm-fast"),
                .init(id: UUID(uuidString: "F10E0001-0000-4000-8000-000000000004")!,
                      name: "Strong",
                      settings: fdm(layer: 0.20, feed: 40, infill: 0.40, shells: 4, top: 5, bottom: 5), builtInKey: "fdm-strong"),
                .init(id: UUID(uuidString: "F10E0001-0000-4000-8000-000000000005")!,
                      name: "Supports",
                      settings: fdm(layer: 0.20, feed: 45, infill: 0.15, shells: 2, supports: true), builtInKey: "fdm-supports")
            ]
        case .genericCTBV3:
            return [
                .init(id: UUID(uuidString: "F10E0002-0000-4000-8000-000000000001")!,
                      name: "Fine 0.03 mm",
                      settings: sla(layer: 0.03, exposure: 3.0, bottom: 30), builtInKey: "sla-fine"),
                .init(id: UUID(uuidString: "F10E0002-0000-4000-8000-000000000002")!,
                      name: "Standard 0.05 mm",
                      settings: sla(layer: 0.05, exposure: 2.5, bottom: 25), builtInKey: "sla-standard"),
                .init(id: UUID(uuidString: "F10E0002-0000-4000-8000-000000000003")!,
                      name: "Fast 0.10 mm",
                      settings: sla(layer: 0.10, exposure: 2.0, bottom: 20), builtInKey: "sla-fast"),
                .init(id: UUID(uuidString: "F10E0002-0000-4000-8000-000000000004")!,
                      name: "Supports",
                      settings: sla(layer: 0.05, exposure: 2.5, bottom: 25, supports: true), builtInKey: "sla-supports")
            ]
        }
    }

    private static func fdm(layer: Double, feed: Double, infill: Double, shells: Double,
                            top: Double = 4, bottom: Double = 4, supports: Bool = false) -> PrintSettingsFile {
        var settings = defaults(for: .genericMarlinPLA)
        settings.layerHeight = layer
        settings.processSettings["outputFeedrate"] = feed
        settings.processSettings["sliceFillSparse"] = infill
        settings.processSettings["sliceShells"] = shells
        settings.processSettings["sliceTopLayers"] = top
        settings.processSettings["sliceBottomLayers"] = bottom
        settings.processSettings["sliceSupportEnable"] = supports ? 1 : 0
        return settings
    }

    private static func sla(layer: Double, exposure: Double, bottom: Double, supports: Bool = false) -> PrintSettingsFile {
        var settings = defaults(for: .genericCTBV3)
        settings.layerHeight = layer
        settings.processSettings["slaLayerOn"] = exposure
        settings.processSettings["slaBaseOn"] = bottom
        settings.processSettings["slaSupportEnable"] = supports ? 1 : 0
        return settings
    }
}
