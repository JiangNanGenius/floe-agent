// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeToolboxCore
import FloeToolboxUtilities

// Local calculator panel only. The caller owns editing and history selection.
// No expression, path or settings are persisted by the pipe.
enum CalculatorSession {
    private enum Failure: String, Error {
        case invalid, empty, syntax, divisionByZero, domain, range, limit, number, units, absoluteZero
    }

    private struct Event: Decodable {
        enum Op: String, Decodable { case units, evaluate, convert }
        let op: Op
        let expression, locale, input, source, target: String?
        let angleMode: EverydayCalculator.AngleMode?
        let category: EverydayUnitCategory?
        let precision: Int?

        func validate(_ data: Data) throws {
            let fields: Set<String>
            switch op {
            case .units: fields = ["op"]
            case .evaluate: fields = ["op", "expression", "angleMode", "locale"]
            case .convert: fields = ["op", "input", "category", "source", "target", "precision", "locale"]
            }
            // None of the flat scalar values accepts a colon. Count separators
            // as well as decoded fields to reject duplicate JSON keys.
            guard data.lazy.filter({ $0 == 58 }).count == fields.count,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == fields, !object.values.contains(where: { $0 is NSNull })
            else { throw Failure.invalid }
        }
    }

    private struct Choice: Encodable {
        let id, symbol: String
    }

    private struct Group: Encodable {
        let category: EverydayUnitCategory
        let units: [Choice]
    }

    private static func units(_ category: EverydayUnitCategory) -> [EverydayUnit] {
        var values = EverydayUnitConverter.units(for: category)
        // Retain the existing Windows bit choice. Conversion still uses
        // EverydayUnitConverter, whose dataSize base is one byte.
        if category == .dataSize && !values.contains(where: { $0.id == "bit" }) {
            values.append(EverydayUnit(id: "bit", category: .dataSize, symbol: "bit", factor: 0.125))
        }
        return values
    }

    private static func reply(_ data: Data) throws -> Data {
        let event = try JSONDecoder().decode(Event.self, from: data)
        try event.validate(data)
        let encoder = JSONEncoder()
        if event.op == .units {
            let groups = EverydayUnitCategory.allCases.map { category in
                Group(category: category, units: units(category).map { Choice(id: $0.id, symbol: $0.symbol) })
            }
            return try encoder.encode(["groups": groups])
        }
        guard let identifier = event.locale, ["zh_CN", "en_US", "de_DE"].contains(identifier)
        else { throw Failure.invalid }
        let locale = Locale(identifier: identifier)
        if event.op == .evaluate {
            guard let expression = event.expression, let mode = event.angleMode else { throw Failure.invalid }
            guard expression.utf8.count <= 1024 else { throw Failure.limit }
            // Preserve typed π, upper-case function names and scientific notation.
            let canonical = EverydayNumberText.canonical(expression, locale: locale)
                .replacingOccurrences(of: "π", with: "pi").lowercased()
            let value = try EverydayCalculator.evaluate(canonical, angleMode: mode)
            guard let input = EverydayUnitConverter.input(for: value, locale: locale) else { throw Failure.range }
            return try encoder.encode(["expression": canonical, "input": input,
                                       "result": EverydayNumberText.calculatorString(for: value, locale: locale)])
        }
        guard let precision = event.precision, (0...6).contains(precision),
              let category = event.category, let input = event.input else { throw Failure.invalid }
        guard input.utf8.count <= 128 else { throw Failure.limit }
        let choices = units(category)
        guard let source = choices.first(where: { $0.id == event.source }),
              let target = choices.first(where: { $0.id == event.target }) else { throw Failure.units }
        let canonical = EverydayNumberText.canonical(input.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
        guard let value = Double(canonical), value.isFinite else { throw Failure.number }
        let checked = try EverydayUnitConverter.convert(value, from: source, to: target)
        // Apply all domain and range checks first. A change of zero units must
        // not turn rounding noise from an affine offset into an approximation.
        let converted = source.id == target.id ? value : checked

        // Same display policy as MacUnitConverterPanel, including tiny nonzero values.
        func formatted(_ value: Double) -> String {
            if value != 0 && abs(value) < pow(10.0, -Double(precision)) {
                return EverydayUnitConverter.input(for: value, locale: locale) ?? ""
            }
            let formatter = NumberFormatter()
            formatter.locale = locale
            formatter.minimumFractionDigits = 0
            formatter.maximumFractionDigits = precision
            formatter.usesGroupingSeparator = false
            return formatter.string(from: NSNumber(value: value))
                ?? EverydayNumberText.calculatorString(for: value, locale: locale)
        }
        let result = formatted(converted)
        // Keep the carried input intact. Show when either side would lose
        // precision at this display setting, without changing the copy value.
        func roundTrips(_ text: String, as number: Double) -> Bool {
            Double(EverydayNumberText.canonical(text, locale: locale)) == number
        }
        guard let left = EverydayUnitConverter.input(for: value, locale: locale) else { throw Failure.number }
        let exact = roundTrips(formatted(value), as: value) && roundTrips(result, as: converted)
        let relation = exact ? "=" : "≈"
        let equation = "\(left) \(source.symbol) \(relation) \(result) \(target.symbol)"
        return try encoder.encode(["result": result, "equation": equation])
    }

    private static func failure(_ error: Error) -> Failure {
        if let value = error as? Failure { return value }
        guard let error = error as? FloeToolboxCore.ToolboxError else { return .invalid }
        switch error {
        case .invalid("empty expression"): return .empty
        case .invalid("calculator syntax"): return .syntax
        case .invalid("division by zero"): return .divisionByZero
        case .invalid("outside the function domain"): return .domain
        case .invalid("number overflow"), .limit("unit conversion"): return .range
        case .invalid("unit value"): return .number
        case .invalid("incompatible units"): return .units
        case .invalid("below absolute zero"): return .absoluteZero
        case .limit: return .limit
        default: return .invalid
        }
    }

    static func run(_ writer: StdoutWriter) {
        writer.writeLine(#"{"v":1,"op":"calculator","event":"ready"}"#)
        while true {
            var data = Data()
            while !data.contains(10) {
                let bytes = FileHandle.standardInput.availableData
                if bytes.isEmpty { return }
                data.append(bytes)
                guard data.count <= 8193 else { writer.writeLine(#"{"error":"invalid"}"#); return }
            }
            guard data.firstIndex(of: 10) == data.endIndex - 1 else {
                writer.writeLine(#"{"error":"invalid"}"#)
                return
            }
            do {
                let frame = try reply(data)
                guard frame.count < 65536 else { throw Failure.limit }
                writer.writeLine(String(decoding: frame, as: UTF8.self))
            } catch {
                writer.writeLine(#"{"error":"\#(failure(error).rawValue)"}"#)
            }
        }
    }
}
