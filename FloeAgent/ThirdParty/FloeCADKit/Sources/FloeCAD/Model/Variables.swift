//
//  Variables.swift
//  openshape3d
//
//  Phase D (task A1): user-defined document variables (spec §6.6). A document
//  owns an ORDERED list of named variables; each variable's expression may
//  reference variables defined EARLIER in the list (creation-order rule), plus
//  the ExpressionEvaluator function library. Forward / cyclic references are
//  errors and resolve to 0.
//
//  nonisolated + Double math to match the kernel.
//

import Foundation

nonisolated struct VariableID: Hashable, Codable, Sendable {
    let raw: UUID
    init() { self.raw = UUID() }
    init(raw: UUID) { self.raw = raw }
}

nonisolated struct Variable: Identifiable, Codable, Hashable, Sendable {
    let id: VariableID
    var name: String
    var expression: String
    var value: Double

    init(id: VariableID = VariableID(), name: String, expression: String, value: Double = 0) {
        self.id = id
        self.name = name
        self.expression = expression
        self.value = value
    }
}

nonisolated enum VariableTable {

    /// Resolve an ORDERED variable list front-to-back. Each variable is
    /// evaluated against a running `[name: value]` map that contains ONLY the
    /// variables defined before it (creation-order rule), so a reference to a
    /// later variable — or to a variable that itself failed — is an error and
    /// resolves to 0 without being added to the running map.
    ///
    /// - Returns: the variables with their `.value` filled in, the final
    ///   `[name: value]` map of successfully-resolved variables, and a
    ///   per-variable error map.
    static func resolve(
        _ vars: [Variable]
    ) -> (resolved: [Variable], values: [String: Double], errors: [VariableID: String]) {
        var values: [String: Double] = [:]
        var errors: [VariableID: String] = [:]
        var resolved: [Variable] = []
        resolved.reserveCapacity(vars.count)

        // Track names seen so far to flag duplicates.
        var seenNames: Set<String> = []

        for var v in vars {
            let trimmedName = v.name.trimmingCharacters(in: .whitespaces)

            // Invalid name -> error, value 0, not added to the map.
            if !isValidName(trimmedName) {
                errors[v.id] = "Invalid name '\(v.name)'"
                v.value = 0
                resolved.append(v)
                continue
            }

            // Duplicate name -> error; last definition would otherwise win, but
            // we flag it and skip adding it so downstream refs use the earlier
            // definition's value.
            if seenNames.contains(trimmedName) {
                errors[v.id] = "Duplicate name '\(trimmedName)'"
                v.value = 0
                resolved.append(v)
                continue
            }

            // Evaluate against ONLY earlier variables.
            if let result = ExpressionEvaluator.evaluate(v.expression, variables: values) {
                v.value = result
                values[trimmedName] = result
                seenNames.insert(trimmedName)
            } else {
                // Give a more specific message when the failure is a reference
                // to a not-yet-defined (later or missing) variable.
                let refs = ExpressionEvaluator.identifiers(in: v.expression)
                let unresolved = refs.filter { values[$0] == nil }
                if let missing = unresolved.sorted().first {
                    errors[v.id] = "Unknown or forward reference '\(missing)'"
                } else {
                    errors[v.id] = "Cannot evaluate '\(v.expression)'"
                }
                v.value = 0
                // Reserve the name so a later duplicate is still flagged, but do
                // NOT publish a value for it.
                seenNames.insert(trimmedName)
            }
            resolved.append(v)
        }

        return (resolved, values, errors)
    }

    /// A commit-free preview of changing one variable's expression. Purely
    /// arithmetical: re-resolves the ordered list with the edited expression
    /// substituted and reports the would-be values, so the Variables panel can
    /// show the blast radius BEFORE the shared service transaction runs. Never
    /// mutates the document, never touches geometry.
    struct ImpactPreview: Equatable, Sendable {
        struct VariableChange: Equatable, Identifiable, Sendable {
            let variableID: VariableID
            let name: String
            let oldValue: Double
            let newValue: Double
            var id: VariableID { variableID }
        }

        /// The edited variable's would-be value; nil when the new expression
        /// does not resolve (see `editedError`).
        let editedValue: Double?
        /// Resolution error of the edited expression itself, same wording
        /// family as `VariableTable.resolve`.
        let editedError: String?
        /// Every variable whose resolved value would change (excluding the
        /// edited one), in document order.
        let dependentChanges: [VariableChange]

        var hasChanges: Bool { !dependentChanges.isEmpty }
    }

    /// Preview the effect of setting `targetID`'s expression to `expression`
    /// without mutating `variables`. Unknown ids and empty lists preview as
    /// nothing changing.
    static func previewImpact(
        ofChanging targetID: VariableID,
        to expression: String,
        in variables: [Variable]
    ) -> ImpactPreview {
        guard variables.contains(where: { $0.id == targetID }) else {
            return ImpactPreview(editedValue: nil, editedError: nil, dependentChanges: [])
        }
        let baseline = resolve(variables)
        var prospective = variables
        if let index = prospective.firstIndex(where: { $0.id == targetID }) {
            prospective[index].expression = expression
        }
        let updated = resolve(prospective)

        let edited = updated.resolved.first { $0.id == targetID }
        let editedError = updated.errors[targetID]
        // A failed edited variable keeps value 0 in the resolver; surface nil
        // instead so the panel can show the error without a bogus "0".
        let editedValue = editedError == nil ? edited?.value : nil

        let baselineValues = Dictionary(uniqueKeysWithValues: baseline.resolved.map { ($0.id, $0.value) })
        let changes: [ImpactPreview.VariableChange] = updated.resolved.compactMap { variable in
            guard variable.id != targetID,
                  let oldValue = baselineValues[variable.id],
                  oldValue != variable.value else { return nil }
            return ImpactPreview.VariableChange(
                variableID: variable.id, name: variable.name,
                oldValue: oldValue, newValue: variable.value)
        }
        return ImpactPreview(editedValue: editedValue, editedError: editedError,
                             dependentChanges: changes)
    }

    /// A valid variable name: alphanumerics + underscore, no leading digit,
    /// no leading "__" (reserved), 1...100 characters.
    static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 100 else { return false }
        guard !name.hasPrefix("__") else { return false }

        let chars = Array(name)
        // First char: letter or underscore (no leading digit).
        let first = chars[0]
        guard first.isLetter || first == "_" else { return false }
        // Remaining: alphanumerics or underscore.
        for c in chars {
            guard c.isLetter || c.isNumber || c == "_" else { return false }
        }
        return true
    }
}
