// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation

nonisolated struct StudioDeliveryFinding: Codable, Hashable, Sendable, Identifiable {
    enum Severity: String, Codable, Sendable { case blocker, warning }
    let code: String
    let severity: Severity
    let area: String
    let objectID: UUID?
    let zh: String
    let en: String
    let repair: String?

    init(_ code: String, _ severity: Severity, _ area: String, _ objectID: UUID?, _ zh: String, _ en: String, repair: String? = nil) {
        self.code = code
        self.severity = severity
        self.area = area
        self.objectID = objectID
        self.zh = String(zh.prefix(320))
        self.en = String(en.prefix(320))
        self.repair = repair
    }
    var id: String { [area, code, objectID?.uuidString ?? "", zh, en].joined(separator: "/") }
}
#endif
