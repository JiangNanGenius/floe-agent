// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeDeviceLink

/// One negotiated, authenticated route. A dropped mutation is never replayed
/// by this transport. The caller must query its original operationID.
public final class DeviceNetworkChannel: Sendable {
    let connection: FloeDeviceLinkConnection
    public let supportsTasks: Bool
    public let supportsNetwork: Bool
    public let peerID: String
    public init(_ connection: FloeDeviceLinkConnection) async throws {
        let reply = try await DeviceHistorySync.request(.init(operation: .offers), on: connection)
        guard reply.offers != nil else { throw DeviceHistorySyncError.invalidResponse }
        self.connection = connection
        self.peerID = connection.peerEndpointID
        supportsTasks = reply.taskVersion == 2
        supportsNetwork = reply.networkVersion == 2
    }
    public func close() { try? connection.close() }
    deinit { close() }

    private func send(_ operation: DeviceHistorySync.Request.Operation, _ data: Data) async throws -> Data {
        guard data.count <= 720 * 1024 else { throw DeviceHistorySyncError.tooLarge }
        let reply = try await DeviceHistorySync.request(.init(operation: operation, remotePayload: data), on: connection)
        guard let payload = reply.remotePayload, payload.count <= 720 * 1024 else {
            throw DeviceHistorySyncError.invalidResponse
        }
        return payload
    }

    public func task(_ request: DeviceTaskRequest) async throws -> DeviceTaskReply {
        guard supportsTasks else { throw DeviceHistorySyncError.unsupportedVersion }
        try request.validate()
        let data = try await send(.deviceTask, deviceCanonical(request))
        let reply = try JSONDecoder().decode(DeviceTaskReply.self, from: data)
        try reply.validate(for: request)
        return reply
    }
    public func network(_ request: DeviceNetworkMessage) async throws -> DeviceNetworkMessage {
        guard supportsNetwork else { throw DeviceHistorySyncError.unsupportedVersion }
        let data = try await send(.deviceNetwork, JSONEncoder().encode(request))
        let reply = try JSONDecoder().decode(DeviceNetworkMessage.self, from: data)
        try reply.checkReply(to: request)
        return reply
    }
}

extension DeviceHistorySync {
    public func openDeviceChannel(to address: FloeDeviceLinkAddress) async throws -> DeviceNetworkChannel {
        let connection = try await openRemoteControlConnection(to: address)
        do {
            let channel = try await DeviceNetworkChannel(connection)
            try Task.checkCancellation()
            return channel
        } catch {
            try? connection.close()
            throw error
        }
    }
}

extension DeviceNetworkChannel {
    public func verifiedResult(project: DeviceTaskProject, conversationID: UUID, runID: UUID,
                               path: String? = nil, maximumBytes: Int = 32 * 1024 * 1024) async throws -> Data {
        var output = Data()
        var expected: (Int, String)?
        while true {
            try Task.checkCancellation()
            let page = try await task(.result(project: project, conversationID: conversationID, runID: runID,
                                              offset: output.count, path: path))
            guard let bytes = page.bytes, let size = page.size, let digest = page.digest, size <= maximumBytes
            else { throw DeviceHistorySyncError.tooLarge }
            if let expected, expected != (size, digest) { throw DeviceHistorySyncError.conflict }
            expected = (size, digest)
            output.append(bytes)
            if page.hasMore == false {
                guard output.count == size, deviceDigest(output) == digest else { throw DeviceHistorySyncError.conflict }
                return output
            }
        }
    }
}
