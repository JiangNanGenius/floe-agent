// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit
import ImageIO

/// Page coordinates run down from the top left, building millimetres run up.
/// Anchor A is fixed in the building when the scale changes.
struct BuildingPlanUnderlay: Codable, Equatable, Sendable {
    let digest: String
    let page: Int
    let pixelsWide: Int
    let pixelsHigh: Int
    var a = CGPoint(x: 0.2, y: 0.5)
    var b = CGPoint(x: 0.8, y: 0.5)
    var distanceMM: Double = 0
    var origin = CGPoint.zero
    var opacity = 0.55
    var visible = true

    var width: Double {
        distanceMM / hypot(b.x - a.x, (b.y - a.y) * Double(pixelsHigh) / Double(pixelsWide))
    }
    var height: Double { width * Double(pixelsHigh) / Double(pixelsWide) }
    var isValid: Bool {
        guard page > 0, (1...3072).contains(pixelsWide), (1...3072).contains(pixelsHigh),
              (0.1...1).contains(opacity), (1...200_000).contains(distanceMM),
              [a.x, a.y, b.x, b.y].allSatisfy({ (0...1).contains($0) }),
              abs(origin.x) <= 200_000, abs(origin.y) <= 200_000,
              hypot((b.x-a.x) * Double(pixelsWide), (b.y-a.y) * Double(pixelsHigh)) >= 4 else { return false }
        return (1...500_000).contains(width) && (1...500_000).contains(height)
    }
    var corners: [[Double]] {
        let left = origin.x - a.x * width, top = origin.y + a.y * height
        return [[left, top], [left + width, top - height]]
    }
    var file: String { Self.filename(digest) }
    static func filename(_ digest: String) -> String { "floe-plan-" + digest + ".image" }

    static func decode(_ data: Data, page: Int) throws -> (BuildingPlanUnderlay, CGImage) {
        guard !data.isEmpty, data.count <= 4 * 1024 * 1024, page > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, ["public.jpeg", "public.png"].contains(type),
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...3072).contains(w), (1...3072).contains(h),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == w, image.height == h else { throw CocoaError(.fileReadCorruptFile) }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (.init(digest: digest, page: page, pixelsWide: w, pixelsHigh: h), image)
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > 0, size <= limit else { throw CocoaError(.fileReadTooLarge) }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var data = Data()
        while let part = try stream.read(upToCount: min(256 * 1024, limit + 1 - data.count)), !part.isEmpty {
            try Task.checkCancellation()
            data.append(part)
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
        guard data.count == size else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    func load(at root: URL, inserting bytes: Data? = nil) throws -> CGImage {
        guard isValid, digest.count == 64, digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let url = root.appendingPathComponent(file)
        if let bytes, !FileManager.default.fileExists(atPath: url.path) {
            guard bytes.count <= 4 * 1024 * 1024,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try bytes.write(to: url, options: .withoutOverwriting)
        }
        let (stored, image) = try Self.decode(Self.read(url, limit: 4 * 1024 * 1024), page: page)
        guard stored.digest == digest, stored.pixelsWide == pixelsWide, stored.pixelsHigh == pixelsHigh else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }
}
