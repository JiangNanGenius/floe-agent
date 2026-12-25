// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeToolboxUtilities

/// Metadata for one open toolbox. No filenames, image bytes, file access or history.
struct ScanDocumentSession {
    private enum Failure: String, Error { case invalid, stale, limit, unavailable }
    private enum Format: String, Codable { case png, pdf }

    private struct Event: Decodable {
        enum Op: String, Decodable { case read, append, move, remove, prepare, claim, cancel }
        let op: Op
        let revision, pageID, requestID: UUID?
        let width, height, bytesPerRow, inputBytes, delta: Int?
        let format: Format?

        func validate(_ data: Data) throws {
            var fields = ["op"]
            if op != .read { fields.append("revision") }
            switch op {
            case .read: break
            case .append: fields += ["width", "height", "bytesPerRow", "inputBytes"]
            case .move: fields += ["pageID", "delta"]
            case .remove: fields.append("pageID")
            case .prepare:
                fields.append("format")
                if format == .png { fields.append("pageID") }
            case .claim, .cancel: fields.append("requestID")
            }
            // Flat scalar frames only. None of the valid values contains a colon.
            guard data.lazy.filter({ $0 == 58 }).count == fields.count,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(obj.keys) == Set(fields), !obj.values.contains(where: { $0 is NSNull })
            else { throw Failure.invalid }
        }
    }

    private struct Page: Sendable, Identifiable, Encodable {
        let id = UUID()
        let width, height, bytesPerRow, inputBytes: Int
        let pageWidth, pageHeight: Double
        enum CodingKeys: String, CodingKey { case id, width, height, pageWidth, pageHeight }
        init(width: Int, height: Int, bytesPerRow: Int, inputBytes: Int) {
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.inputBytes = inputBytes
            (pageWidth, pageHeight) = OpticsPageLayout.mediaBox(width: width, height: height)
        }
    }
    private struct Export: Encodable {
        let requestID = UUID()
        let format: Format
        let pageIDs: [UUID]
    }
    private struct Frame: Encodable {
        let revision: UUID
        let pages: [Page]
        let export: Export?
    }
    private var document = OpticsPageOrder<Page> { ($0.width, $0.height, $0.bytesPerRow) }
    private var pending: Export?

    private mutating func handle(_ event: Event) throws -> Frame {
        let revision = document.revision
        if event.op != .read && event.revision != revision { throw Failure.stale }
        var result: Export?
        switch event.op {
        case .read: break
        case .append:
            guard let w = event.width, let h = event.height, let row = event.bytesPerRow,
                  let bytes = event.inputBytes, w > 0, h > 0, bytes > 0 else { throw Failure.invalid }
            guard w <= 4096, h <= 4096, w * h <= 8_000_000, bytes <= 12 << 20 else { throw Failure.limit }
            guard row >= w * 4 else { throw Failure.invalid }
            guard document.pages.reduce(0, { $0 + $1.inputBytes }) <= (64 << 20) - bytes,
                  document.pages.reduce(0, { $0 + $1.width * $1.height }) <= 32_000_000 - w * h,
                  document.append(Page(width: w, height: h, bytesPerRow: row, inputBytes: bytes))
            else { throw Failure.limit }
        case .move:
            guard let id = event.pageID, document.pages.contains(where: { $0.id == id }) else { throw Failure.stale }
            guard let delta = event.delta, document.move(id, by: delta) else { throw Failure.invalid }
        case .remove:
            guard let id = event.pageID, document.remove(id) else { throw Failure.stale }
        case .prepare:
            guard let format = event.format else { throw Failure.invalid }
            guard !document.pages.isEmpty else { throw Failure.unavailable }
            let ids = document.pages.map(\.id)
            if let id = event.pageID, !ids.contains(id) { throw Failure.stale }
            result = Export(format: format, pageIDs: event.pageID.map { [$0] } ?? ids)
            pending = result
        case .claim, .cancel:
            guard let ticket = pending, ticket.requestID == event.requestID else { throw Failure.stale }
            if event.op == .claim { result = ticket }
            pending = nil
        }
        if document.revision != revision { pending = nil }
        return Frame(revision: document.revision, pages: document.pages, export: result)
    }

    static func run(_ writer: StdoutWriter) {
        writer.writeLine(#"{"v":1,"op":"scanDocument","event":"ready"}"#)
        var session = Self()
        let invalid = #"{"error":"invalid"}"#
        while true {
            var data = Data()
            while !data.contains(10) {
                let bytes = FileHandle.standardInput.availableData
                if bytes.isEmpty { return }
                data.append(bytes)
                guard data.count <= 4097 else { writer.writeLine(invalid); return }
            }
            guard data.firstIndex(of: 10) == data.endIndex - 1 else { writer.writeLine(invalid); return }
            do {
                let event = try JSONDecoder().decode(Event.self, from: data)
                try event.validate(data)
                var candidate = session
                let reply = try JSONEncoder().encode(candidate.handle(event))
                guard reply.count < 65536 else { throw Failure.limit }
                session = candidate
                writer.writeLine(String(decoding: reply, as: UTF8.self))
            } catch let failure as Failure {
                writer.writeLine(#"{"error":"\#(failure.rawValue)"}"#)
            } catch { writer.writeLine(invalid) }
        }
    }
}
