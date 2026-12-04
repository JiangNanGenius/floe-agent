// SPDX-License-Identifier: MPL-2.0
import Foundation

public struct ToolboxSavedRoute: Codable, Hashable, Identifiable, Sendable {
    public let routeID: UUID
    public let id: UUID
    public let previousRevision: UUID?
    public let conversationID: UUID?
    public let name: String
    public let draft: ToolboxTripDraft
    public let modifiedAt: Date
    public let imported: Bool

    public init(routeID: UUID, id: UUID = UUID(), previousRevision: UUID? = nil, conversationID: UUID?,
                name: String, draft: ToolboxTripDraft, modifiedAt: Date = .now, imported: Bool = false) {
        self.routeID = routeID
        self.id = id
        self.previousRevision = previousRevision
        self.conversationID = conversationID
        self.name = name
        self.draft = draft
        self.modifiedAt = modifiedAt
        self.imported = imported
    }
}

public struct ToolboxRouteProposal: Codable, Identifiable, Sendable {
    public let id: UUID
    public let routeID: UUID
    public let runID: UUID
    public let conversationID: UUID?
    public let revision: UUID
    public let draft: ToolboxTripDraft
    public let published: Bool

    public init(id: UUID = UUID(), routeID: UUID? = nil, runID: UUID, conversationID: UUID?,
                revision: UUID = UUID(), draft: ToolboxTripDraft, published: Bool = false) {
        self.id = id
        self.routeID = routeID ?? id
        self.runID = runID
        self.conversationID = conversationID
        self.revision = revision
        self.draft = draft
        self.published = published
    }
}

public struct ToolboxRouteCheckpoint: Codable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable { case active, completed, ended }
    public let id: UUID
    public let routeID: UUID
    public let planRevision: UUID?
    public let conversationID: UUID?
    public let draft: ToolboxTripDraft
    public let progressRevision: UUID
    public let completedCount: Int
    public let waitingAtStop: Bool
    public let recording: Bool
    public let sequence: Int
    public let startedAt: Date
    public let updatedAt: Date
    public let state: State

    public init(id: UUID, routeID: UUID, planRevision: UUID?, conversationID: UUID?, draft: ToolboxTripDraft,
                progress: ToolboxTripProgress, recording: Bool, sequence: Int, startedAt: Date,
                updatedAt: Date = .now, state: State = .active) {
        self.id = id
        self.routeID = routeID
        self.planRevision = planRevision
        self.conversationID = conversationID
        self.draft = .init(origin: draft.origin?.savedReference, stops: progress.stops.map {
            .init(id: $0.id, place: $0.place.savedReference, behavior: $0.behavior)
        }, mode: draft.mode)
        progressRevision = progress.revision
        completedCount = progress.completedCount
        waitingAtStop = progress.waitingAtStop
        self.recording = recording
        self.sequence = sequence
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.state = state
    }

    public var progress: ToolboxTripProgress? {
        .init(stops: draft.stops, completedCount: completedCount, waitingAtStop: waitingAtStop, revision: progressRevision)
    }
}

public struct ToolboxTrackPoint: Codable, Hashable, Sendable {
    public let segment: UUID
    public let latitude: Double
    public let longitude: Double
    public let accuracy: Double
    public let timestamp: Date

    public var isValid: Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude) && (0...50).contains(accuracy)
            && accuracy > 0 && timestamp.timeIntervalSinceReferenceDate.isFinite
    }
}

public struct ToolboxTrackSampler: Sendable {
    private var segment = UUID()
    private var last: ToolboxTrackPoint?
    private var lastFixAt: Date?

    public init() {}

    public mutating func interrupt() {
        segment = UUID()
        last = nil
        lastFixAt = nil
    }

    public mutating func sample(latitude: Double, longitude: Double, accuracy: Double, at timestamp: Date) -> ToolboxTrackPoint? {
        if let lastFixAt {
            let delta = timestamp.timeIntervalSince(lastFixAt)
            guard delta > 0 else { return nil }
            if delta >= 30 { interrupt() }
        }
        let point = ToolboxTrackPoint(segment: segment, latitude: latitude, longitude: longitude, accuracy: accuracy, timestamp: timestamp)
        guard point.isValid else { return nil }
        lastFixAt = timestamp
        if let last {
            let interval = timestamp.timeIntervalSince(last.timestamp)
            guard interval >= 4 else { return nil }
            let meanLatitude = (latitude + last.latitude) * .pi / 360
            let dx = (longitude - last.longitude).remainder(dividingBy: 360) * cos(meanLatitude)
            let distance = hypot(latitude - last.latitude, dx) * 111_195
            guard distance >= max(4, min(accuracy, last.accuracy) * 0.65) else { return nil }
        }
        last = point
        return point
    }
}

/// Separate from conversation history and app backups. Each plan revision,
/// activity checkpoint, and batch of observed positions is an atomic record.
public actor ToolboxRouteArchive {
    public enum Issue: Error, Equatable { case invalid, stale, activeTripExists, unavailable }

    private let directory: URL
    private let files = FileManager.default
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var incoming = [UUID: IncomingPlan]()

    public init(directory: URL) { self.directory = directory }

    public func save(_ route: ToolboxSavedRoute) throws -> ToolboxSavedRoute {
        let owner = linked(route.conversationID)
        let clean = ToolboxSavedRoute(routeID: route.routeID, id: route.id, previousRevision: route.previousRevision,
            conversationID: owner, name: route.name.trimmingCharacters(in: .whitespacesAndNewlines),
            draft: route.draft.savedReferences, modifiedAt: route.modifiedAt, imported: route.imported)
        guard clean.draft.isValid, clean.draft.baseRevision == nil, clean.previousRevision != clean.id,
              !clean.name.isEmpty, clean.name.utf8.count <= 400, clean.modifiedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw Issue.invalid
        }
        let url = record("routes", clean.id)
        if let existing: ToolboxSavedRoute = try read(url) {
            guard existing.routeID == clean.routeID, linked(existing.conversationID) == owner,
                  existing.draft == clean.draft, existing.name == clean.name, existing.previousRevision == clean.previousRevision else {
                throw Issue.stale
            }
            return existing
        }
        if let parent = clean.previousRevision, let known: ToolboxSavedRoute = try read(record("routes", parent)) {
            guard known.routeID == clean.routeID, linked(known.conversationID) == clean.conversationID else { throw Issue.stale }
        }
        try write(clean, to: url)
        return clean
    }

    public func routes(conversationID: UUID? = nil, exporting: Bool = false) throws -> [ToolboxSavedRoute] {
        let values: [ToolboxSavedRoute] = try list("routes")
        // Match within the origin conversation. A deleted conversation can
        // disappear from the router without removing independently saved data.
        let eligible = values.filter { (conversationID == nil || $0.conversationID == conversationID) && (!exporting || !$0.imported) }
        // A version can legitimately be received after its child or fork.
        let superseded = Set(eligible.compactMap(\.previousRevision))
        return eligible.filter { !superseded.contains($0.id) }.map { route in
            guard linked(route.conversationID) != route.conversationID else { return route }
            return .init(routeID: route.routeID, id: route.id, previousRevision: route.previousRevision,
                         conversationID: nil, name: route.name, draft: route.draft, modifiedAt: route.modifiedAt, imported: route.imported)
        }.filter { conversationID == nil || $0.conversationID == conversationID }.sorted {
            $0.modifiedAt == $1.modifiedAt ? $0.id.uuidString < $1.id.uuidString : $0.modifiedAt > $1.modifiedAt
        }
    }

    public func preferredRoute(_ routeID: UUID, conversationID: UUID) throws -> ToolboxSavedRoute? {
        let matches = try routes(conversationID: conversationID).filter { $0.routeID == routeID }
        return matches.first { !$0.imported } ?? matches.first
    }

    public func deleteRoute(_ route: ToolboxSavedRoute) throws {
        let values: [ToolboxSavedRoute] = try list("routes")
        let liveHeads = Set(try routes().map(\.id))
        guard liveHeads.contains(route.id) else { throw Issue.stale }
        // Delete only this branch up to a common ancestor. A deliberately
        // deleted revision must not make an older version reappear.
        var removals: [UUID] = []
        var revision: UUID? = route.id
        while let current = revision, !removals.contains(current),
              let value = values.first(where: { $0.id == current && $0.routeID == route.routeID }) {
            if values.contains(where: { $0.previousRevision == current && !removals.contains($0.id) }) { break }
            removals.append(current)
            revision = value.previousRevision
        }
        for id in removals.reversed() { try remove(record("routes", id)) }
    }

    public func createProposal(_ value: ToolboxRouteProposal) throws -> ToolboxRouteProposal {
        guard linked(value.conversationID) == value.conversationID else { throw Issue.unavailable }
        guard value.draft.isValid else { throw Issue.invalid }
        let url = record("proposals", value.id)
        guard try read(url, as: ToolboxRouteProposal.self) == nil else { throw Issue.stale }
        let clean = storedProposal(value, draft: value.draft, published: value.published, revision: value.revision)
        guard clean.draft.isValid else { throw Issue.invalid }
        try write(clean, to: url)
        return clean
    }

    public func ownedProposal(_ id: UUID, runID: UUID, conversationID: UUID?) throws -> ToolboxRouteProposal {
        guard linked(conversationID) == conversationID, let proposal: ToolboxRouteProposal = try read(record("proposals", id)),
              proposal.runID == runID, proposal.conversationID == conversationID else { throw Issue.unavailable }
        return proposal
    }

    public func displayedProposal(_ id: UUID, conversationID: UUID) throws -> ToolboxRouteProposal? {
        guard linked(conversationID) != nil, let proposal: ToolboxRouteProposal = try read(record("proposals", id)),
              proposal.published, proposal.conversationID == conversationID else { return nil }
        return proposal
    }

    public func updateProposal(_ prior: ToolboxRouteProposal, draft: ToolboxTripDraft, publish: Bool) throws -> ToolboxRouteProposal {
        let current = try ownedProposal(prior.id, runID: prior.runID, conversationID: prior.conversationID)
        guard current.revision == prior.revision, !current.published, draft.baseRevision == current.draft.baseRevision else { throw Issue.stale }
        let next = storedProposal(current, draft: draft, published: publish, revision: UUID())
        guard draft.isValid, next.draft.isValid else { throw Issue.invalid }
        try write(next, to: record("proposals", next.id))
        return next
    }

    public func discardProposals(for conversationID: UUID) throws {
        try write(true, to: record("unlinked", conversationID))
        incoming.removeValue(forKey: conversationID)
        for proposal in try list("proposals") as [ToolboxRouteProposal] where proposal.conversationID == conversationID {
            try remove(record("proposals", proposal.id))
        }
    }

    private struct PlanHeader: Codable, Equatable {
        let version: Int
        let routeID: UUID
        let revision: UUID
        let previousRevision: UUID?
        let conversationID: UUID
        let name: String
        let origin: ToolboxMapPlace?
        let mode: ToolboxTravelMode
        let total: Int
        let modifiedAt: Date
    }

    private struct PlanPage: Codable {
        let plan: PlanHeader
        let offset: Int
        let stops: [ToolboxTripStop]
    }

    private struct IncomingPlan {
        let plan: PlanHeader
        var stops: [ToolboxTripStop]
    }

    /// A cursor pins the exact saved revision while its stations are paged.
    /// Superseded versions are still readable during an in-flight transfer.
    public func routePlanPage(conversationID: UUID, after cursor: String?) throws -> (data: Data?, next: String?) {
        guard !files.fileExists(atPath: record("unlinked", conversationID).path) else { throw Issue.unavailable }
        let heads = try routes(conversationID: conversationID, exporting: true).sorted { $0.id.uuidString < $1.id.uuidString }
        let selected: ToolboxSavedRoute?
        let offset: Int
        if let cursor {
            let fields = cursor.split(separator: ":")
            guard fields.count == 2, let id = UUID(uuidString: String(fields[0])), let position = Int(fields[1]),
                  let value: ToolboxSavedRoute = try read(record("routes", id)), !value.imported,
                  value.conversationID == conversationID, (0...value.draft.stops.count).contains(position) else { throw Issue.stale }
            selected = position == value.draft.stops.count ? heads.first { $0.id.uuidString > id.uuidString } : value
            offset = position == value.draft.stops.count ? 0 : position
        } else {
            selected = heads.first
            offset = 0
        }
        guard let route = selected else { return (nil, nil) }
        var done = min(offset + 16, route.draft.stops.count)
        let plan = PlanHeader(version: 1, routeID: route.routeID, revision: route.id, previousRevision: route.previousRevision,
            conversationID: conversationID, name: route.name, origin: route.draft.origin, mode: route.draft.mode,
            total: route.draft.stops.count, modifiedAt: route.modifiedAt)
        var bytes = try encoder.encode(PlanPage(plan: plan, offset: offset, stops: Array(route.draft.stops[offset..<done])))
        while bytes.count > 64 * 1_024, done - offset > 1 {
            done = offset + (done - offset) / 2
            bytes = try encoder.encode(PlanPage(plan: plan, offset: offset, stops: Array(route.draft.stops[offset..<done])))
        }
        guard bytes.count <= 64 * 1_024 else { throw Issue.invalid }
        let more = done < plan.total || heads.contains { $0.id.uuidString > route.id.uuidString }
        return (bytes, more ? "\(route.id.uuidString):\(done)" : nil)
    }

    /// No partially received plan is exposed to the library. Route data has a
    /// separate shape from checkpoints and observations at the wire boundary.
    @discardableResult
    public func importRoutePage(_ data: Data, conversationID: UUID) throws -> Bool {
        guard data.count <= 64 * 1_024,
              !files.fileExists(atPath: record("unlinked", conversationID).path) else { throw Issue.invalid }
        let page = try decoder.decode(PlanPage.self, from: data)
        let header = page.plan
        guard header.version == 1, header.conversationID == conversationID,
              header.total > 0, header.name.utf8.count <= 400,
              (1...16).contains(page.stops.count), (0..<header.total).contains(page.offset),
              page.stops.count <= header.total - page.offset,
              header.origin.map({ $0.isValid && $0 == $0.savedReference }) != false,
              page.stops.allSatisfy({ $0.place.isValid && $0.place == $0.place.savedReference }) else {
            throw Issue.invalid
        }
        if page.offset == 0 { incoming[conversationID] = IncomingPlan(plan: header, stops: []) }
        guard var prior = incoming.removeValue(forKey: conversationID),
              prior.plan == header, prior.stops.count == page.offset else { throw Issue.stale }
        prior.stops.append(contentsOf: page.stops)
        if prior.stops.count < header.total {
            incoming[conversationID] = prior
            return false
        }
        _ = try save(.init(routeID: header.routeID, id: header.revision, previousRevision: header.previousRevision,
            conversationID: conversationID, name: header.name, draft: .init(origin: header.origin, stops: prior.stops, mode: header.mode),
            modifiedAt: header.modifiedAt, imported: true))
        return true
    }

    public func active() throws -> ToolboxRouteCheckpoint? {
        guard let value: ToolboxRouteCheckpoint = try read(activeURL),
              !files.fileExists(atPath: record("activities", value.id).path) else { return nil }
        guard value.draft.isValid, let progress = value.progress, value.sequence >= 0, value.state == .active else { throw Issue.invalid }
        let owner = linked(value.conversationID)
        if owner == value.conversationID { return value }
        return .init(id: value.id, routeID: value.routeID, planRevision: value.planRevision, conversationID: owner,
            draft: value.draft, progress: progress, recording: value.recording, sequence: value.sequence,
            startedAt: value.startedAt, updatedAt: value.updatedAt)
    }

    @discardableResult
    public func writeCheckpoint(_ value: ToolboxRouteCheckpoint, starting: Bool = false) throws -> Bool {
        guard value.draft.isValid, value.progress != nil, value.sequence >= 0 else { throw Issue.invalid }
        let current = try active()
        if starting {
            guard current == nil, value.state == .active, value.sequence == 0,
                  !files.fileExists(atPath: record("activities", value.id).path) else { throw Issue.activeTripExists }
        } else {
            guard current?.id == value.id, current?.routeID == value.routeID,
                  value.sequence > (current?.sequence ?? -1) else { return false }
        }
        if value.state == .active {
            try write(value, to: activeURL)
        } else {
            try write(value, to: record("activities", value.id))
            try remove(activeURL)
        }
        return true
    }

    public func activities() throws -> [ToolboxRouteCheckpoint] {
        let values: [ToolboxRouteCheckpoint] = try list("activities")
        return values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func appendTrack(_ points: [ToolboxTrackPoint], activityID: UUID, batch: UUID) throws {
        guard !points.isEmpty, points.allSatisfy(\.isValid),
              zip(points, points.dropFirst()).allSatisfy({ $0.0.timestamp < $0.1.timestamp }),
              try active()?.id == activityID || files.fileExists(atPath: record("activities", activityID).path) else { throw Issue.invalid }
        let url = record("tracks/\(activityID.uuidString)", batch)
        if files.fileExists(atPath: url.path) { return }
        try write(points, to: url)
    }

    public func track(_ activityID: UUID) throws -> [[ToolboxTrackPoint]] {
        let batches: [[ToolboxTrackPoint]] = try list("tracks/\(activityID.uuidString)")
        let grouped = Dictionary(grouping: batches.flatMap { $0 }, by: \.segment)
        return grouped.values.map { $0.sorted { $0.timestamp < $1.timestamp } }.sorted {
            ($0.first?.timestamp ?? .distantPast) < ($1.first?.timestamp ?? .distantPast)
        }
    }

    public func deleteTrack(_ activityID: UUID) throws {
        guard try active()?.id != activityID else { throw Issue.activeTripExists }
        try remove(directory.appendingPathComponent("tracks/\(activityID.uuidString)", isDirectory: true))
    }

    private var activeURL: URL { directory.appendingPathComponent("active.json") }

    private func linked(_ owner: UUID?) -> UUID? {
        guard let owner, !files.fileExists(atPath: record("unlinked", owner).path) else { return nil }
        return owner
    }

    private func storedProposal(_ prior: ToolboxRouteProposal, draft: ToolboxTripDraft, published: Bool, revision: UUID) -> ToolboxRouteProposal {
        .init(id: prior.id, routeID: prior.routeID, runID: prior.runID, conversationID: prior.conversationID,
              revision: revision, draft: draft.savedReferences, published: published)
    }

    private func record(_ folder: String, _ id: UUID) -> URL {
        directory.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(id.uuidString + ".json")
    }

    private func list<Value: Decodable>(_ folder: String) throws -> [Value] {
        let url = directory.appendingPathComponent(folder, isDirectory: true)
        guard files.fileExists(atPath: url.path) else { return [] }
        return try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension == "json" }.compactMap { try read($0) }
    }

    private func read<Value: Decodable>(_ url: URL, as type: Value.Type = Value.self) throws -> Value? {
        do { return try decoder.decode(type, from: Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        let data = try encoder.encode(value)
        #if os(iOS)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        #endif
    }

    private func remove(_ url: URL) throws {
        do { try files.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }
}
