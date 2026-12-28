import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import FloeToolboxCore

public enum ToolboxJSONStyle: Sendable { case pretty, compact, sorted }
public enum ToolboxJSON {
    public struct Position: Error, Sendable, Equatable {
        public let line: Int
        public let column: Int

        init(input: String, offset: Int) {
            // Foundation's index is a UTF-8 byte offset. Count displayed characters, including CRLF.
            let prefix = String(decoding: input.utf8.prefix(max(0, offset)), as: UTF8.self)
            var row = 1, col = 1
            for character in prefix {
                if character.isNewline { row += 1; col = 1 } else { col += 1 }
            }
            line = row
            column = col
        }
    }

    public static func format(_ input: String, style: ToolboxJSONStyle = .pretty,
                              maximumBytes: Int = 1024*1024, maximumDepth: Int = 128) throws -> String {
        do { return try formatWithPosition(input, style: style, maximumBytes: maximumBytes, maximumDepth: maximumDepth) }
        catch is Position { throw ToolboxError.invalid("JSON syntax") }
    }

    public static func formatWithPosition(_ input: String, style: ToolboxJSONStyle,
                                          maximumBytes: Int = 1024*1024, maximumDepth: Int = 128) throws -> String {
        guard maximumBytes > 0, maximumBytes <= 4*1024*1024, (1...128).contains(maximumDepth),
              input.utf8.count <= maximumBytes else { throw ToolboxError.limit("JSON input") }
        var quoted = false, escaped = false, depth = 0, expanded = input.utf8.count
        for (index, byte) in input.utf8.enumerated() {
            if index.isMultiple(of: 16384) { try Task.checkCancellation() }
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            if byte == 34 { quoted = true; continue }
            if byte == 123 || byte == 91 { depth += 1; guard depth <= maximumDepth else { throw ToolboxError.limit("JSON depth") }; expanded += depth*2+1 }
            if byte == 125 || byte == 93 { depth -= 1; guard depth >= 0 else { throw Position(input: input, offset: index) }; expanded += depth*2+1 }
            if byte == 44 { expanded += depth*2+1 }
            if byte == 58 { expanded += 1 }
            guard expanded <= 8*1024*1024 else { throw ToolboxError.limit("JSON output") }
        }
        try Task.checkCancellation()
        let value: Any
        do { value = try JSONSerialization.jsonObject(with:Data(input.utf8),options:.fragmentsAllowed) }
        catch {
            if let offset = (error as NSError).userInfo["NSJSONSerializationErrorIndex"] as? Int,
               (0...input.utf8.count).contains(offset) {
                throw Position(input: input, offset: offset)
            }
            if quoted || depth != 0 { throw Position(input: input, offset: input.utf8.count) }
            throw ToolboxError.invalid("JSON syntax")
        }
        try Task.checkCancellation()
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed,.withoutEscapingSlashes]
        if style == .pretty { options.insert(.prettyPrinted) }
        if style == .sorted { options.insert(.sortedKeys) }
        let result = try JSONSerialization.data(withJSONObject:value,options:options)
        guard result.count <= 8*1024*1024, let text = String(data:result,encoding:.utf8) else { throw ToolboxError.limit("JSON output") }
        return text
    }
}
public enum ToolboxTextEncoding {
    public static func base64Encode(_ input: String) throws -> String {
        guard input.utf8.count <= 1024*1024 else { throw ToolboxError.limit("text input") }
        return Data(input.utf8).base64EncodedString()
    }
    public static func base64Decode(_ input: String) throws -> String {
        guard input.utf8.count <= 2*1024*1024 else { throw ToolboxError.limit("Base64 input") }
        guard let bytes = Data(base64Encoded:input), bytes.count <= 1024*1024, let text = String(data:bytes,encoding:.utf8) else { throw ToolboxError.invalid("Base64 or UTF-8") }
        return text
    }
    /// Encodes a component, not an entire URL. Reserved path/query separators are escaped.
    public static func urlEncode(_ input: String) throws -> String {
        guard input.utf8.count <= 1024*1024 else { throw ToolboxError.limit("text input") }
        let allowed = CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let text = input.addingPercentEncoding(withAllowedCharacters:allowed) else { throw ToolboxError.invalid("URL component") }; return text
    }
    public static func urlDecode(_ input: String) throws -> String {
        guard input.utf8.count <= 3*1024*1024 else { throw ToolboxError.limit("URL input") }
        guard let text = input.removingPercentEncoding, text.utf8.count <= 1024*1024 else { throw ToolboxError.invalid("percent encoding or UTF-8") }; return text
    }
}

public enum ToolboxQR {
    public enum Correction: String, CaseIterable, Sendable { case low = "L", medium = "M", quartile = "Q", high = "H" }
    public static func png(text: String, correction: Correction = .medium, scale: Int = 8) throws -> Data {
        guard !text.isEmpty, text.utf8.count <= 1024, (1...64).contains(scale),
              let filter = CIFilter(name:"CIQRCodeGenerator") else { throw ToolboxError.invalid("QR input") }
        filter.setValue(Data(text.utf8),forKey:"inputMessage"); filter.setValue(correction.rawValue,forKey:"inputCorrectionLevel")
        guard let code = filter.outputImage else { throw ToolboxError.invalid("QR capacity") }
        let bounds = code.extent.integral.insetBy(dx:-4,dy:-4)
        guard bounds.width*Double(scale) <= 4096, bounds.height*Double(scale) <= 4096 else { throw ToolboxError.limit("QR image") }
        let background = CIImage(color:CIColor(red:1,green:1,blue:1)).cropped(to:bounds)
        let result = code.composited(over:background).transformed(by:CGAffineTransform(scaleX:Double(scale),y:Double(scale)))
        let context = CIContext(options:[.useSoftwareRenderer:true])
        guard let image = context.createCGImage(result,from:result.extent) else { throw ToolboxError.invalid("QR render") }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes as CFMutableData,UTType.png.identifier as CFString,1,nil) else { throw ToolboxError.invalid("PNG encoder") }
        CGImageDestinationAddImage(destination,image,nil)
        guard CGImageDestinationFinalize(destination) else { throw ToolboxError.invalid("PNG encoder") }
        return bytes as Data
    }
    public static func read(imageData: Data) throws -> [String] {
        guard imageData.count <= 16*1024*1024,
              let source = CGImageSourceCreateWithData(imageData as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue.isFinite, height.doubleValue.isFinite,
              width.doubleValue > 0, height.doubleValue > 0, width.doubleValue <= 16384, height.doubleValue <= 16384,
              width.doubleValue*height.doubleValue <= 16*1024*1024,
              let image = CGImageSourceCreateImageAtIndex(source,0,nil) else { throw ToolboxError.invalid("QR image bounds") }
        let context = CIContext(options:[.useSoftwareRenderer:true])
        guard let detector = CIDetector(ofType:CIDetectorTypeQRCode,context:context,options:[CIDetectorAccuracy:CIDetectorAccuracyHigh]) else { throw ToolboxError.unsupported("QR detector") }
        let features = detector.features(in:CIImage(cgImage:image))
        guard features.count <= 64 else { throw ToolboxError.limit("QR count") }
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.filter { $0.utf8.count <= 8192 }
    }
}
