// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLaTeXCore

public enum LaTeXLogParser {
    public static func diagnostics(_ log: String, defaultPath: String) -> [LaTeXDiagnostic] {
        let lines=log.split(separator:"\n",omittingEmptySubsequences:false).map(String.init)
        var result=[LaTeXDiagnostic](),pending:String?,current=defaultPath
        var fileStack=[defaultPath]
        let location=try? NSRegularExpression(pattern:#"^(.+\.(?:tex|sty|cls|bib|ltx)):(\d+)(?::(\d+))?:\s*(.+)$"#)
        let sourceLine=try? NSRegularExpression(pattern:#"^l\.(\d+)\s*(.*)$"#)
        let inputLine=try? NSRegularExpression(pattern:#"\bon input line (\d+)"#)
        let lineRange=try? NSRegularExpression(pattern:#"\bat lines? (\d+)(?:--(\d+))?"#)
        let openFile=try? NSRegularExpression(pattern:#"\((\.?/?[A-Za-z0-9_+.,@()\-/\\]+\.(?:tex|sty|cls|bib|ltx|def|cfg|fd))"#)
        func normalized(_ raw: String) -> String {
            var value = raw.replacingOccurrences(of: "\\", with: "/")
            while value.hasPrefix("./") { value.removeFirst(2) }
            if let range = value.range(of: #"(?:^|/)Snapshots/[0-9A-Fa-f-]{36}/(.+)$"#, options: .regularExpression) {
                value = String(value[range]).split(separator: "/").dropFirst(2).joined(separator: "/")
            } else if value.hasPrefix("/") {
                // Keep only the suffix after known project directories when present.
                for marker in ["/Source/", "/Output/"] {
                    if let r = value.range(of: marker, options: .backwards) { value = String(value[r.upperBound...]); break }
                }
            }
            return value
        }
        func firstCapture(_ regex: NSRegularExpression?, in text: String, group: Int = 1) -> String? {
            guard let regex, let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: group), in: text) else { return nil }
            return String(text[range])
        }
        for line in lines.prefix(100000) {
            // Track TeX file-open/close parentheses anywhere on the line so
            // diagnostics after a nested \input returns to its parent file.
            if !line.hasPrefix("!"), !line.contains("Warning:"), !line.contains("Overfull "), !line.contains("Underfull ") {
                for match in openFile?.matches(in: line, range: NSRange(line.startIndex..., in: line)) ?? [] {
                    if let range = Range(match.range(at: 1), in: line) {
                        let opened = normalized(String(line[range]))
                        fileStack.append(opened); current = opened
                    }
                }
                let closes = line.filter { $0 == ")" }.count
                if closes > 0, fileStack.count > 1 {
                    fileStack.removeLast(min(closes, fileStack.count - 1))
                    current = fileStack.last ?? defaultPath
                }
            }
            if let match=location?.firstMatch(in:line,range:NSRange(line.startIndex...,in:line)),
               let p=Range(match.range(at:1),in:line),let l=Range(match.range(at:2),in:line),let m=Range(match.range(at:4),in:line) {
                let path=normalized(String(line[p]))
                let column = Range(match.range(at:3), in: line).flatMap { Int(line[$0]) }
                result.append(.init(severity:line.localizedCaseInsensitiveContains("warning") ? .warning : .error,
                                    message:String(line[m]),path:path,line:Int(line[l]),column:column));continue
            }
            if line.hasPrefix("! ") { pending=String(line.dropFirst(2));continue }
            if let message=pending,let match=sourceLine?.firstMatch(in:line,range:NSRange(line.startIndex...,in:line)),let range=Range(match.range(at:1),in:line) {
                result.append(.init(severity:.error,message:message,path:current,line:Int(line[range])));pending=nil;continue
            }
            if line.contains("Warning:") || line.contains("Overfull ") || line.contains("Underfull ") {
                let warningLine = firstCapture(inputLine, in: line).flatMap(Int.init)
                    ?? firstCapture(lineRange, in: line).flatMap(Int.init)
                result.append(.init(severity:.warning,message:String(line.prefix(4096)),path:current,line:warningLine))
            }
            if result.count >= 2000 { break }
        }
        if let pending { result.append(.init(severity:.error,message:pending,path:current)) }
        var seen=Set<String>()
        return result.filter { seen.insert("\($0.path ?? ""):\($0.line ?? 0):\($0.column ?? 0):\($0.message)").inserted }
    }
}

/// Maps a parsed log diagnostic back to an exact project file and UTF-16
/// selection range for the native source editor.
public enum LaTeXDiagnosticLocator {
    public static func resolvePath(_ raw: String?, in manifest: LaTeXProjectManifest) -> String? {
        guard let raw, !raw.isEmpty else { return manifest.mainFile }
        var value = raw.replacingOccurrences(of: "\\", with: "/")
        while value.hasPrefix("./") { value.removeFirst(2) }
        let paths = manifest.files.map(\.path)
        if paths.contains(value) { return value }
        if let range = value.range(of: #"(?:^|/)Snapshots/[0-9A-Fa-f-]{36}/(.+)$"#, options: .regularExpression) {
            let suffix = String(value[range]).split(separator: "/").dropFirst(2).joined(separator: "/")
            if paths.contains(suffix) { return suffix }
        }
        let suffixMatches = paths.filter { value.hasSuffix("/" + $0) }
        if suffixMatches.count == 1 { return suffixMatches[0] }
        if (value as NSString).pathExtension.isEmpty {
            let withTex = value + ".tex"
            if paths.contains(withTex) { return withTex }
            let nested = paths.filter { $0.hasSuffix("/" + withTex) }
            if nested.count == 1 { return nested[0] }
        }
        return nil
    }

    /// UTF-16 range of the diagnostic's line/column in `text` (1-based line and column).
    public static func utf16Range(in text: String, line: Int?, column: Int? = nil) -> NSRange? {
        let ns = text as NSString
        guard let line, line >= 1 else { return NSRange(location: 0, length: 0) }
        var location = 0, current = 1
        while current < line, location < ns.length {
            let next = ns.range(of: "\n", options: [], range: NSRange(location: location, length: ns.length - location))
            if next.location == NSNotFound { location = ns.length; break }
            location = next.location + 1; current += 1
        }
        let lineEnd: Int
        if location < ns.length {
            let next = ns.range(of: "\n", options: [], range: NSRange(location: location, length: ns.length - location))
            lineEnd = next.location == NSNotFound ? ns.length : next.location
        } else { lineEnd = location }
        guard let column, column >= 1 else { return NSRange(location: location, length: 0) }
        // Clamp before adding an untrusted column. UIKit must never receive
        // a caret in the middle of a surrogate pair or combined character.
        let caret = location + min(column - 1, lineEnd - location)
        guard caret < lineEnd else { return NSRange(location: caret, length: 0) }
        return NSRange(location: ns.rangeOfComposedCharacterSequence(at: caret).location, length: 0)
    }
}

public struct LaTeXLineChange: Sendable, Identifiable {
    public enum Kind: Sendable { case equal, inserted, removed }
    public var id: Int; public var kind:Kind;public var text:String
}
public enum LaTeXTextDiff {
    public static func lines(before:String,after:String) -> [LaTeXLineChange] {
        let old=before.components(separatedBy:"\n"),new=after.components(separatedBy:"\n")
        // Keep comparison bounded for imported generated sources.
        guard old.count+new.count <= 20000 else { return [.init(id:0,kind:.removed,text:before),.init(id:1,kind:.inserted,text:after)] }
        let difference=new.difference(from:old)
        var removed=Set<Int>(),inserted=Set<Int>()
        for change in difference { switch change {case .remove(let offset,_,_):removed.insert(offset);case .insert(let offset,_,_):inserted.insert(offset)} }
        var output=[LaTeXLineChange](),a=0,b=0
        func append(_ kind:LaTeXLineChange.Kind,_ text:String) {output.append(.init(id:output.count,kind:kind,text:text))}
        while a<old.count || b<new.count {
            if a<old.count,removed.contains(a) {append(.removed,old[a]);a+=1}
            else if b<new.count,inserted.contains(b) {append(.inserted,new[b]);b+=1}
            else if a<old.count,b<new.count {append(.equal,new[b]);a+=1;b+=1}
            else if a<old.count {append(.removed,old[a]);a+=1}
            else {append(.inserted,new[b]);b+=1}
        }
        return output
    }
}
