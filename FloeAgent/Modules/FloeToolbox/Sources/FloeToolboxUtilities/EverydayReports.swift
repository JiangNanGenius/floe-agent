// SPDX-License-Identifier: MPL-2.0
import Foundation

extension ToolboxTimekeepingArchive {
    /// Capture every row at one instant without advancing the live clock.
    public func csv(at now: ToolboxTimeSample) -> String {
        var rows = ["Kind,Name,SplitSeconds,ElapsedSeconds,DurationSeconds,RemainingSeconds,State"]
        rows.append("Stopwatch,,,\(stopwatch.elapsed(at: now)),,,\(stopwatch.running ? "running" : "paused")")
        for (index, lap) in stopwatch.laps.enumerated() {
            rows.append("Lap,\(index + 1),\(lap.split),\(lap.elapsed),,,")
        }
        for timer in timers {
            let remaining = timer.remaining(at: now)
            let phase = remaining <= 0 ? "finished" : timer.phase.rawValue
            rows.append("Timer,\(Self.labelCell(timer.label)),,,\(timer.duration),\(remaining),\(phase)")
        }
        return rows.joined(separator: "\r\n")
    }

    private static func labelCell(_ value: String) -> String {
        // Some spreadsheet readers strip leading whitespace and invisible marks.
        let cleaned = value.components(separatedBy: .controlCharacters).joined(separator: " ")
        let first = cleaned.unicodeScalars.first {
            !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint
        }
        let prefix = first.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } == true ? "'" : ""
        return "\"" + prefix + cleaned.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension PhotoMeasureStore {
    /// Values come from the same calibrated image coordinates used by the overlay.
    public func measurementCSV(mode: PhotoMeasureMode, unit: PhotoUnit) -> String? {
        guard let calibration, !vertices.isEmpty else { return nil }
        let values = PhotoMeasurementMath.readout(mode: mode, vertices: vertices, calibration: calibration)
        var rows = ["Kind,Index,Value,Unit,Pixels"]
        func add(_ kind: String, _ index: Int, _ value: Double, _ symbol: String, _ pixels: Double? = nil) -> Bool {
            guard value.isFinite, pixels?.isFinite != false else { return false }
            rows.append("\(kind),\(index),\(value),\(symbol),\(pixels.map { String($0) } ?? "")")
            return true
        }
        guard add("Reference", 1, unit.convert(calibration.lengthMeters), unit.symbol, calibration.pixelDistance) else { return nil }
        switch mode {
        case .length:
            guard vertices.count > 1, values.segmentLengths.count == vertices.count - 1,
                  values.segmentLengthsPixels.count == values.segmentLengths.count else { return nil }
            for (index, length) in values.segmentLengths.enumerated() {
                guard add("Segment", index + 1, unit.convert(length), unit.symbol, values.segmentLengthsPixels[index]) else { return nil }
            }
            guard add("Total", 1, unit.convert(values.total), unit.symbol, values.totalPixels) else { return nil }
        case .area:
            guard let area = values.area, let pixels = values.areaSquarePixels,
                  add("Area", 1, area / (unit.metersPerUnit * unit.metersPerUnit), unit.symbol + "²", pixels) else { return nil }
        case .angle:
            guard values.angles.count * 3 == vertices.count else { return nil }
            for (index, angle) in values.angles.enumerated() {
                guard add("Angle", index + 1, angle, "deg") else { return nil }
            }
        }
        return rows.joined(separator: "\r\n")
    }
}
