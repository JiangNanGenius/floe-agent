#if canImport(CQRRead)
// SPDX-License-Identifier: MPL-2.0
import Foundation
import CQRRead

enum QRReadSession {
    private struct Begin: Decodable {
        let op: String
        let width, height: Int
    }

    private static func decode(_ pixels: Data, width: Int, height: Int) throws -> [String] {
        guard (1...4096).contains(width), (1...4096).contains(height),
              pixels.count == width * height, pixels.count <= 8_000_000 else { throw ToolboxInput.Failure.limit }
        var lengths = [UInt16](repeating: 0, count: Int(FloeQRItems))
        var output = [UInt8](repeating: 0, count: lengths.count * Int(FloeQRBytes))
        let count = pixels.withUnsafeBytes { buffer in
            output.withUnsafeMutableBufferPointer { bytes in
                lengths.withUnsafeMutableBufferPointer { sizes in
                    floeReadQR(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, Int32(width), Int32(height),
                               bytes.baseAddress, bytes.count, sizes.baseAddress, sizes.count)
                }
            }
        }
        guard count >= 0, Int(count) <= lengths.count else {
            throw count == FloeQRLimit ? ToolboxInput.Failure.limit : ToolboxInput.Failure.unavailable
        }
        var results: [String] = []
        var offset = 0
        for size in lengths.prefix(Int(count)) {
            let end = offset + Int(size)
            guard end <= output.count, Int(size) <= Int(FloeQRBytes) else { throw ToolboxInput.Failure.unavailable }
            if let text = String(bytes: output[offset..<end], encoding: .utf8) {
                results.append(text)
            }
            offset = end
        }
        return results
    }

    static func run(_ writer: StdoutWriter) {
        writer.writeLine(#"{"v":1,"op":"qrRead","event":"ready"}"#)
        do {
            guard let (line, keys) = try ToolboxInput.next() else { return }
            let image = try JSONDecoder().decode(Begin.self, from: line)
            guard keys == 3, image.op == "begin" else { throw ToolboxInput.Failure.invalid }
            guard (1...4096).contains(image.width), (1...4096).contains(image.height),
                  image.width * image.height <= 8_000_000 else { throw ToolboxInput.Failure.limit }
            let size = image.width * image.height
            var pixels = Data(capacity: size)
            while true {
                let count = min(size - pixels.count, 65536)
                let block = try ToolboxInput.chunk(writer, offset: UInt64(pixels.count), maximum: count)
                if count == 0 { break }
                pixels.append(block)
            }
            let values = try decode(pixels, width: image.width, height: image.height)
            let result = try JSONEncoder().encode(["results": values])
            writer.writeLine(String(decoding: result, as: UTF8.self))
        } catch {
            let failure = (error as? ToolboxInput.Failure) ?? .invalid
            writer.writeLine(#"{"error":"\#(failure == .changed ? "invalid" : failure.rawValue)"}"#)
        }
    }
}
#endif
