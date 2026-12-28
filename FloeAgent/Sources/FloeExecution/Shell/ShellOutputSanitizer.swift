// FloeExecution — Shell output sanitizer.
// Command output can contain ANSI escapes, control bytes, or extremely long
// single lines. The sanitizer keeps stdout/stderr safe for the transcript
// while preserving newlines and tabs.

import Foundation

public enum ShellOutputSanitizer {
    public static let maximumLineBytes = 32 * 1024
    public static let maximumTotalBytes = 512 * 1024

    /// Removes ANSI escape sequences and non-printing control characters
    /// (except `\n` and `\t`), collapses runs of more than two newlines, and
    /// bounds each line to `maximumLineBytes`.
    public static func sanitize(_ text: String) -> String {
        sanitizeReportingTruncation(text).text
    }

    /// Same sanitization as `sanitize`, plus whether the sanitizer itself had
    /// to cut content (a line beyond `maximumLineBytes`, or the total beyond
    /// `maximumTotalBytes`). A producer that retains this text as its captured
    /// output must propagate `truncated` into its capture completeness instead
    /// of presenting the bounded text as the command's whole output. The text
    /// itself is byte-identical to `sanitize`.
    public static func sanitizeReportingTruncation(_ text: String) -> (text: String, truncated: Bool) {
        clean(text, lineLimit: maximumLineBytes, totalLimit: maximumTotalBytes)
    }

    /// A command receipt may be a single long JSON/CSV record. Transcript
    /// layout limits must not remove its middle or tail from the capture.
    static func sanitizeCapture(_ text: String) -> (text: String, truncated: Bool) {
        clean(text, lineLimit: nil, totalLimit: 1_048_576)
    }

    private static func clean(_ text: String, lineLimit: Int?, totalLimit: Int) -> (text: String, truncated: Bool) {
        var output = String()
        output.reserveCapacity(min(text.utf8.count, 64 * 1024))
        var lineBytes = 0, newlineRun = 0
        var truncated = false
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            scalars.formIndex(after: &index)
            if scalar == "\u{1B}" {
                skipEscapeSequence(text, &index)
                continue
            }
            if scalar == "\n" {
                lineBytes = 0
                newlineRun += 1
                if newlineRun > 2 && lineLimit != nil { continue }
            } else {
                if (scalar.value < 0x20 && scalar != "\t") || scalar.value == 0x7F { continue }
                newlineRun = 0
                lineBytes += scalar.utf8.count
                if let lineLimit, lineBytes > lineLimit {
                    output += "\n[line truncated]"
                    truncated = true
                    while index < scalars.endIndex, scalars[index] != "\n" { scalars.formIndex(after: &index) }
                    continue
                }
            }
            if output.utf8.count + scalar.utf8.count > totalLimit {
                output += "\n[output truncated]"
                truncated = true
                break
            }
            output.unicodeScalars.append(scalar)
        }
        return (output, truncated)
    }

    private static func skipEscapeSequence(_ input: String, _ index: inout String.Index) {
        let text = input.unicodeScalars
        guard index < text.endIndex else { return }
        if text[index] == "[" {
            index = text.index(after: index)
            while index < text.endIndex {
                let next = text[index]
                index = text.index(after: index)
                if next.value >= 0x40, next.value <= 0x7E {
                    return
                }
            }
            return
        }
        if text[index] == "]" {
            // OSC … terminated by BEL or ST (ESC \).
            index = text.index(after: index)
            while index < text.endIndex {
                let next = text[index]
                index = text.index(after: index)
                if next == "\u{07}" { return }
                if next == "\u{1B}" {
                    if index < text.endIndex, text[index] == "\\" { index = text.index(after: index) }
                    return
                }
            }
            return
        }
        // Two-character escape: consume one more scalar.
        if index < text.endIndex { index = text.index(after: index) }
    }
}
