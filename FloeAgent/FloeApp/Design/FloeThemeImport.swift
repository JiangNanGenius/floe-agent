// SPDX-License-Identifier: MPL-2.0
import Foundation
import ImageIO
import zlib
import Observation

nonisolated enum FloeThemeFailure: Error { case malformed, tooLarge, address, download, storage, changed }

// The format is deliberately smaller than arbitrary JSON. Check decoded keys before a
// dictionary can collapse duplicates, including keys written with Unicode escapes.
private nonisolated struct ThemeFields {
    var strings: [String: String] = [:]
    var numbers: [String: Int] = [:]

    mutating func text(_ key: String, fallback: String? = nil) throws -> String {
        guard let text = strings.removeValue(forKey: key) ?? fallback else { throw FloeThemeFailure.malformed }
        return text
    }

    mutating func number(_ key: String, _ range: ClosedRange<Int>, fallback: Int? = nil) throws -> Int {
        guard let value = numbers.removeValue(forKey: key) ?? fallback, range.contains(value)
        else { throw FloeThemeFailure.malformed }
        return value
    }

    mutating func color(_ key: String) throws -> FloeThemeColor {
        guard let c = FloeThemeColor(try text(key)) else { throw FloeThemeFailure.malformed }
        return c
    }

    mutating func label(_ key: String) throws -> String {
        let raw = try text(key)
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.utf8.count <= 96, !value.contains("<"), !value.contains(">"),
              !value.contains("://"), !value.lowercased().contains("javascript:"),
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { throw FloeThemeFailure.malformed }
        return value
    }

    mutating func choice(_ key: String, _ first: String, _ second: String) throws -> Bool {
        let result = try text(key, fallback: first)
        guard result == first || result == second else { throw FloeThemeFailure.malformed }
        return result == second
    }

    func finish() throws {
        guard numbers.isEmpty, strings.isEmpty else { throw FloeThemeFailure.malformed }
    }
}

private nonisolated struct ThemeJSON {
    let bytes: [UInt8]
    var position = 0
    var layers: [FloeThemeStyle.Layer] = []

    mutating func peek() -> UInt8? {
        while position < bytes.count && [9,10,13,32].contains(bytes[position]) { position += 1 }
        return position < bytes.count ? bytes[position] : nil
    }

    mutating func take(_ token: UInt8) -> Bool {
        guard peek() == token else { return false }
        position += 1
        return true
    }

    mutating func string() throws -> String {
        guard take(34) else { throw FloeThemeFailure.malformed }
        let start = position - 1
        while position < bytes.count {
            let c = bytes[position]
            position += 1
            if c == 92 { position += 1; continue }
            if c == 34 { return try JSONDecoder().decode(String.self, from: Data(bytes[start..<position])) }
        }
        throw FloeThemeFailure.malformed
    }

    mutating func fields(layer: Bool = false) throws -> ThemeFields {
        guard take(123) else { throw FloeThemeFailure.malformed }
        var fields = ThemeFields(), seen = Set<String>()
        repeat {
            let key = try string()
            guard seen.insert(key).inserted, seen.count <= 24, take(58) else { throw FloeThemeFailure.malformed }
            if key == "layers" && !layer {
                guard take(91) else { throw FloeThemeFailure.malformed }
                if !take(93) {
                    repeat {
                        guard layers.count < 8 else { throw FloeThemeFailure.malformed }
                        var f = try self.fields(layer: true)
                        guard let kind = FloeThemeStyle.LayerKind(rawValue: try f.text("kind"))
                        else { throw FloeThemeFailure.malformed }
                        let item = try FloeThemeStyle.Layer(kind: kind, x: f.number("x", 0...480), y: f.number("y", 0...72),
                            dx: f.number("dx", -80...80), dy: f.number("dy", -36...36), size: f.number("size", 2...64),
                            delay: f.number("delay", 0...70), color: f.color("color"))
                        try f.finish()
                        layers.append(item)
                    } while take(44)
                    guard take(93) else { throw FloeThemeFailure.malformed }
                }
            } else if peek() == 34 {
                fields.strings[key] = try string()
            } else {
                let start = position
                if peek() == 45 { position += 1 }
                let digits = position
                while position < bytes.count && (48...57).contains(bytes[position]) { position += 1 }
                guard position > digits, position - digits == 1 || bytes[digits] != 48,
                      let n = Int(String(decoding: bytes[start..<position], as: UTF8.self))
                else { throw FloeThemeFailure.malformed }
                fields.numbers[key] = n
            }
        } while take(44)
        guard take(125), layer || peek() == nil else { throw FloeThemeFailure.malformed }
        return fields
    }
}

nonisolated struct FloeThemePackage: Sendable {
    static let limit = 256 * 1024
    let data: Data
    let style: FloeThemeStyle

    init(_ data: Data) throws {
        guard data.count <= Self.limit else { throw FloeThemeFailure.tooLarge }
        var parser = ThemeJSON(bytes: Array(data))
        var f = try parser.fields()
        guard try f.text("format") == "floe-theme", try f.number("version", 1...1) == 1 else { throw FloeThemeFailure.malformed }
        let id = try f.text("id")
        guard id.utf8.count <= 64, !id.hasPrefix("floe."), !id.hasPrefix("builtin."),
              id.split(separator: ".", omittingEmptySubsequences: false).count > 1,
              id.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ part in
                  guard let first = part.utf8.first, (97...122).contains(first) else { return false }
                  return part.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }
              }) else { throw FloeThemeFailure.malformed }
        let name = try f.label("name")
        let english = f.strings["nameEn"] == nil ? name : try f.label("nameEn")
        let light = try f.color("light"), dark = try f.color("dark")
        guard let base = FloeThemeColor("#14161A"), 1.05 / (light.luminance + 0.05) >= 4.5,
              (dark.luminance + 0.05) / (base.luminance + 0.05) >= 4.5,
              let motion = FloeThemeStyle.Motion(rawValue: try f.text("motion", fallback: "none")),
              motion != .none || parser.layers.isEmpty else { throw FloeThemeFailure.malformed }
        var item = try FloeThemeStyle(id: "user:" + id, name: name, nameEn: english, light: light, dark: dark,
                                     primary: f.color("primary"), secondary: f.color("secondary"), motion: motion)
        if f.strings["author"] != nil { item.author = try f.label("author") }
        item.glow = try f.choice("interaction", "none", "glow")
        item.compact = try f.choice("corners", "round", "compact")
        item.outline = try f.choice("surface", "soft", "outline")
        item.wash = try f.number("wash", 0...12, fallback: 6)
        item.duration = Double(try f.number("durationMs", 800...2400, fallback: 1600)) / 1000
        item.layers = parser.layers
        guard let ambient = FloeThemeStyle.Ambient(rawValue: try f.text("ambient", fallback: "none"))
        else { throw FloeThemeFailure.malformed }
        item.ambient = ambient
        item.density = try f.number("density", 1...3, fallback: 2)
        item.speed = try f.number("speed", 50...150, fallback: 100)
        item.wind = try f.number("wind", -100...100, fallback: 15)
        item.ribbon = try Self.png(f.strings.removeValue(forKey: "ribbonPNG"), 480, 72)
        item.badge = try Self.png(f.strings.removeValue(forKey: "badgePNG"), 128, 128)
        item.texture = try Self.png(f.strings.removeValue(forKey: "texturePNG"), 256, 256)
        try f.finish()
        self.data = data
        style = item
    }

    private static func png(_ value: String?, _ width: Int, _ height: Int) throws -> CGImage? {
        guard let value else { return nil }
        guard let data = Data(base64Encoded: value), data.base64EncodedString() == value,
              data.count > 45, data.starts(with: [137,80,78,71,13,10,26,10]) else { throw FloeThemeFailure.malformed }
        let bytes = [UInt8](data)
        func uint(_ i: Int) -> Int { bytes[i..<(i+4)].reduce(0) { $0 * 256 + Int($1) } }
        guard uint(8) == 13, uint(12) == 0x49484452, uint(16) == width, uint(20) == height,
              bytes[24...28].elementsEqual([8,6,0,0,0]) else { throw FloeThemeFailure.malformed }
        var i = 8, endedData = false, finished = false
        var compressed = [UInt8]()
        while i + 12 <= bytes.count {
            let length = uint(i), type = uint(i + 4)
            guard i + length + 12 <= bytes.count, !finished,
                  ![0x6163544C,0x6663544C,0x66644154].contains(type),
                  type != 0x49484452 || i == 8 else { throw FloeThemeFailure.malformed }
            let checksum = bytes.withUnsafeBufferPointer {
                crc32(0, $0.baseAddress?.advanced(by: i + 4), uInt(length + 4))
            }
            guard Int(checksum) == uint(i + 8 + length) else { throw FloeThemeFailure.malformed }
            if type == 0x49444154 {
                guard !endedData else { throw FloeThemeFailure.malformed }
                compressed.append(contentsOf: bytes[(i + 8)..<(i + 8 + length)])
            } else if !compressed.isEmpty { endedData = true }
            if type == 0x49454E44 {
                guard length == 0 else { throw FloeThemeFailure.malformed }
                finished = true
            }
            i += length + 12
        }
        guard finished, !compressed.isEmpty, i == bytes.count else { throw FloeThemeFailure.malformed }
        let rowSize = width * 4 + 1
        var pixels = [UInt8](repeating: 0, count: rowSize * height)
        var outputCount = uLongf(pixels.count), inputCount = uLong(compressed.count)
        let status = uncompress2(&pixels, &outputCount, compressed, &inputCount)
        guard status == Z_OK, outputCount == pixels.count, inputCount == compressed.count,
              (0..<height).allSatisfy({ pixels[$0 * rowSize] <= 4 }),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let result = FloeThemeImage.decode(src, width: width, height: height) else { throw FloeThemeFailure.malformed }
        return result
    }
}

nonisolated enum FloeThemeSource {
    static func github(_ input: String) throws -> URL {
        let value = input
        guard value.utf8.count <= 2048, value.hasPrefix("https://") else { throw FloeThemeFailure.address }
        var parts = value.dropFirst(8).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3 else { throw FloeThemeFailure.address }
        let host = parts.removeFirst()
        if host == "github.com" && parts.count == 3 && parts.last == "" { parts.removeLast() }
        guard parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,46,95].contains($0)
            }
        }) else { throw FloeThemeFailure.address }
        if host == "github.com" {
            if parts.count == 2 { parts += ["HEAD", "floe-theme.json"] }
            else {
                guard parts.count >= 5, parts[2] == "blob" else { throw FloeThemeFailure.address }
                parts.remove(at: 2)
            }
        } else if host != "raw.githubusercontent.com" { throw FloeThemeFailure.address }
        guard parts.count >= 4, let file = parts.last, validName(file),
              let url = URL(string: "https://raw.githubusercontent.com/" + parts.joined(separator: "/"))
        else { throw FloeThemeFailure.address }
        return url
    }

    private static func validName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "json" || ext == "floetheme"
    }

    static func read(_ file: URL) throws -> FloeThemePackage {
        guard file.isFileURL, validName(file.lastPathComponent) else { throw FloeThemeFailure.malformed }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FloeThemeFailure.malformed }
        guard (values.fileSize ?? 0) <= FloeThemePackage.limit else { throw FloeThemeFailure.tooLarge }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try FloeThemePackage(handle.read(upToCount: FloeThemePackage.limit + 1) ?? Data())
    }

    static func download(_ input: String) async throws -> FloeThemePackage {
        let url = try github(input)
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: PublicThemeDownload(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200 else { throw FloeThemeFailure.download }
        guard http.expectedContentLength <= FloeThemePackage.limit else { throw FloeThemeFailure.tooLarge }
        var data = Data()
        for try await byte in stream {
            guard data.count < FloeThemePackage.limit else { throw FloeThemeFailure.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try FloeThemePackage(data)
    }
}

private nonisolated final class PublicThemeDownload: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

@MainActor @Observable final class FloeThemeLibrary {
    static let shared = FloeThemeLibrary(root: URL.applicationSupportDirectory.appending(path: "FloeThemes", directoryHint: .isDirectory))
    nonisolated static let selectionKey = "floe.theme.selectedKey"
    private let root: URL
    let defaults: UserDefaults
    private(set) var installed: [FloeThemeStyle] = []
    private(set) var loaded = false
    private(set) var revision = 0
    private var loading: Task<[FloeThemeStyle], Never>?

    init(root: URL, defaults: UserDefaults = .standard) {
        self.root = root
        self.defaults = defaults
    }

    func load() async {
        guard !loaded else { return }
        let task = loading ?? Task.detached(priority: .utility) { [root] in
            let paths = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles)) ?? []
            return paths.sorted { $0.path < $1.path }.compactMap { file -> FloeThemeStyle? in
                guard let item = try? FloeThemeSource.read(file).style,
                      file.lastPathComponent == item.id.dropFirst(5) + ".floeTheme" else { return nil }
                return item
            }
        }
        loading = task
        let items = await task.value
        guard !loaded else { return }
        installed = items
        loaded = true
        loading = nil
    }

    func select(_ id: String, overridingHoliday: Bool) {
        defaults.set(id, forKey: Self.selectionKey)
        if overridingHoliday { defaults.set(false, forKey: FloeHolidayEffects.enabledKey) }
    }

    func apply(_ package: FloeThemePackage, revision expected: Int, overridingHoliday: Bool) throws {
        try Task.checkCancellation()
        guard loaded, expected == revision else { throw FloeThemeFailure.changed }
        let item = package.style
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent(String(item.id.dropFirst(5)) + ".floeTheme")
        try package.data.write(to: target, options: .atomic)
        installed.removeAll { $0.id == item.id }
        installed.append(item)
        revision &+= 1
        select(item.id, overridingHoliday: overridingHoliday)
    }

    func remove(_ id: String) throws {
        guard let item = installed.first(where: { $0.id == id && id.hasPrefix("user:") }) else { throw FloeThemeFailure.changed }
        try FileManager.default.removeItem(at: root.appendingPathComponent(String(item.id.dropFirst(5)) + ".floeTheme"))
        installed.removeAll { $0.id == id }
        revision &+= 1
        if defaults.string(forKey: Self.selectionKey) == id { defaults.set("floe", forKey: Self.selectionKey) }
    }
}
