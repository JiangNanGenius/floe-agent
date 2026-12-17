// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import os
import Testing
import FloePersistence
import FloeToolboxCore
import FloeToolboxClients
import FloeToolboxUSBWire
import FloeToolboxUSBIOKit
@testable import FloeToolboxUSB
@testable import FloeApp

// Synthetic DriverKit user-client wire peer. Mirrors FloeUSBSerialDriver::Exchange
// (monotonic request IDs, generation binding, Stop() generation bump on unplug).
// Never touches native IOKit, a physical cable, networking or a model provider.
private actor Studio19WireDevice: USBUserClientChannel {
    let vendor: UInt16
    let product: UInt16
    let interfaceNumber: UInt8
    let controlInterface: UInt8
    let interfaceClass: UInt8
    let interfaceSubclass: UInt8
    let maximumPacketSize: UInt16
    private(set) var generation: UInt64 = 7
    private var lastRequestID: UInt64 = 0
    private(set) var attached = true
    private(set) var closed = false
    private(set) var controls: [USBControlRequest] = []
    private(set) var writeRequests: [Data] = []
    private(set) var writes: [Data] = []
    private(set) var readTimeouts: [UInt32] = []
    private(set) var emptyPolls = 0
    private var rx = Data()
    private var emptyPollsBeforeData = 0
    private var shortNextWrite = false
    private var corruptNextReply = false
    private var writeStatus: Int32?
    private var deviceVersion: UInt16 = 0x0100
    private var hxStatus: Int32 = 0
    func setProlificVersion(_ version: UInt16, probeStatus: Int32) {
        deviceVersion = version
        hxStatus = probeStatus
    }

    init(vendor: UInt16 = 0x10c4, product: UInt16 = 0xea60, interfaceNumber: UInt8 = 0,
         controlInterface: UInt8 = 0, interfaceClass: UInt8 = 255, interfaceSubclass: UInt8 = 0,
         maximumPacketSize: UInt16 = 64) {
        self.vendor = vendor; self.product = product; self.interfaceNumber = interfaceNumber
        self.controlInterface = controlInterface; self.interfaceClass = interfaceClass
        self.interfaceSubclass = interfaceSubclass; self.maximumPacketSize = maximumPacketSize
    }

    func setEmptyPollsBeforeData(_ count: Int) { emptyPollsBeforeData = max(0, count) }
    func failNextWrite(status: Int32) { writeStatus = status }
    func shortWriteOnce() { shortNextWrite = true }
    func corruptReplyOnce() { corruptNextReply = true }
    func queueRX(_ bytes: Data) { rx.append(bytes) }

    /// DriverKit Stop() marks the service inactive and increments generation.
    func unplug() { attached = false; generation &+= 1 }
    func close() { closed = true }

    private var isFTDI: Bool { vendor == 0x0403 }

    func exchange(_ bytes: Data, maximumReplyBytes: Int) throws -> Data {
        var request = FloeUSBRequest()
        guard bytes.withUnsafeBytes({ floe_usb_validate_request($0.baseAddress, $0.count, &request) }) else {
            throw USBClientError.invalidPacket
        }
        guard !closed else { throw USBClientError.detached }
        if request.operation != FLOE_USB_OP_INFO, request.requestID <= lastRequestID {
            throw USBClientError.invalidPacket
        }
        lastRequestID = request.requestID
        let payloadStart = MemoryLayout<FloeUSBRequest>.size
        let body = Data(bytes.dropFirst(payloadStart))
        var payload = Data(), actual: UInt32 = 0, status: Int32 = 0

        if !attached || (request.operation != FLOE_USB_OP_INFO && request.generation != generation) {
            // Exact DriverKit Stop() behavior: newer generation + kIOReturnNoDevice.
            status = Int32(bitPattern: 0xe00002c0)
        } else if request.operation == FLOE_USB_OP_INFO {
            var info = FloeUSBDeviceInfo()
            info.vendor = vendor; info.product = product; info.usbVersion = 0x0200; info.deviceVersion = deviceVersion
            info.deviceClass = 0; info.controlPacketSize = 64
            info.interfaceNumber = interfaceNumber; info.interfaceClass = interfaceClass
            info.interfaceSubclass = interfaceSubclass; info.controlInterface = controlInterface
            info.inputEndpoint = 0x81; info.outputEndpoint = 0x02; info.maximumPacketSize = maximumPacketSize
            payload = withUnsafeBytes(of: info) { Data($0) }; actual = UInt32(payload.count)
        } else if request.operation == FLOE_USB_OP_CONTROL {
            controls.append(try .init(requestType: request.requestType, request: request.request,
                value: request.value, index: request.index, payload: body,
                expectedReadBytes: UInt16(request.capacity)))
            if request.requestType == 0xc0, request.request == 1, request.value == 0x8080, hxStatus != 0 {
                status = hxStatus
            } else if request.requestType & 0x80 != 0 {
                payload = Data(repeating: 0, count: Int(request.capacity)); actual = request.capacity
            } else { actual = request.payloadSize }
        } else if request.operation == FLOE_USB_OP_WRITE {
            if let writeStatus {
                self.writeStatus = nil; status = writeStatus
            } else {
                writeRequests.append(body)
                actual = shortNextWrite ? max(0, request.payloadSize - 1) : request.payloadSize
                writes.append(Data(body.prefix(Int(actual))))
                shortNextWrite = false
            }
        } else if request.operation == FLOE_USB_OP_READ {
            readTimeouts.append(request.timeoutMS)
            if !rx.isEmpty, emptyPollsBeforeData > 0 {
                emptyPollsBeforeData -= 1; emptyPolls += 1; status = Int32(bitPattern: 0xe00002d6)
            } else if rx.isEmpty {
                emptyPolls += 1; status = Int32(bitPattern: 0xe00002d6)
            } else {
                let count = min(Int(request.capacity), rx.count)
                var chunk = Data(rx.prefix(count)); rx.removeFirst(count)
                if isFTDI {
                    // FTDI bulk IN packets carry a 2-byte modem-status prefix per packet.
                    var framed = Data()
                    while !chunk.isEmpty {
                        let part = min(Int(maximumPacketSize) - 2, chunk.count)
                        framed.append(contentsOf: [0x01, 0x60]); framed.append(chunk.prefix(part))
                        chunk.removeFirst(part)
                    }
                    chunk = framed
                }
                guard chunk.count <= Int(request.capacity) else { throw USBClientError.invalidPacket }
                payload = chunk; actual = UInt32(chunk.count)
            }
        } else { throw USBClientError.invalidPacket }

        var response = FloeUSBResponse()
        response.magic = corruptNextReply ? 0 : FLOE_USB_MAGIC
        corruptNextReply = false
        response.version = UInt16(FLOE_USB_VERSION); response.operation = request.operation
        response.requestID = request.requestID; response.generation = generation
        response.status = status; response.actual = status == 0 ? actual : 0
        let reply = withUnsafeBytes(of: response) { Data($0) } + payload
        guard reply.count <= maximumReplyBytes else { throw USBClientError.invalidPacket }
        return reply
    }
}

private actor Studio19HotplugBackend: USBRegistryBackend {
    struct Port {
        let identity: USBRegistryIdentity
        let wire: Studio19WireDevice
    }
    private var ports: [UInt64: Port] = [:]
    private(set) var opened: [UInt64] = []
    private nonisolated let listener = OSAllocatedUnfairLock<AsyncStream<Void>.Continuation?>(initialState: nil)

    nonisolated func hotplugEvents() -> AsyncStream<Void> {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listener.withLock { $0 = pair.continuation }
        return pair.stream
    }

    @discardableResult func plug(service: UInt64, vendor: UInt16 = 0x10c4, product: UInt16 = 0xea60,
                                 interfaceClass: UInt8 = 255, subclass: UInt8 = 0, protocolID: UInt8 = 0,
                                 wire: Studio19WireDevice? = nil) throws -> Studio19WireDevice {
        let device = wire ?? Studio19WireDevice(vendor: vendor, product: product,
            interfaceClass: interfaceClass, interfaceSubclass: subclass)
        var raw = FloeUSBRegistryIdentity()
        raw.serviceID = service; raw.providerID = service &+ 1000; raw.deviceID = service &+ 2000
        raw.vendor = vendor; raw.product = product; raw.configuration = 1
        raw.interfaceNumber = 0; raw.interfaceClass = interfaceClass
        raw.interfaceSubclass = subclass; raw.interfaceProtocol = protocolID
        ports[service] = Port(identity: try USBRegistryIdentity(raw: raw), wire: device)
        _ = listener.withLock { $0 }?.yield()
        return device
    }

    func unplug(service: UInt64) async {
        let removed = ports.removeValue(forKey: service)
        await removed?.wire.unplug()
        _ = listener.withLock { $0 }?.yield()
    }

    func discover() throws -> [USBRegistryIdentity] { ports.values.map(\.identity).sorted { $0.serviceID < $1.serviceID } }
    func open(expected: USBRegistryIdentity) throws -> any USBUserClientChannel {
        guard let port = ports[expected.serviceID], port.identity == expected else { throw USBRegistryError.staleSelection }
        opened.append(expected.serviceID); return port.wire
    }
}

@MainActor private func studio19USBDevices(backend: Studio19HotplugBackend) throws -> ToolboxUSBDevices {
    let match = USBDriverInterfaceMatch(vendorID: 0x10c4, productID: 0xea60, configurationValue: 1,
        interfaceNumber: 0, interfaceClass: 255, interfaceSubclass: 0, interfaceProtocol: 0)
    let ftdi = USBDriverInterfaceMatch(vendorID: 0x0403, productID: 0x6001, configurationValue: 1,
        interfaceNumber: 0, interfaceClass: 255, interfaceSubclass: 255, interfaceProtocol: 255)
    let package = USBDriverPackageInspection.bundledUnverified(.init(bundleIdentifier: USBDriverPackage.bundleIdentifier,
        minimumDriverKitVersion: "25.0", wireVersion: Int(FLOE_USB_VERSION), matches: [match, ftdi]))
    let host = try USBRegistryHost(matches: [match, ftdi], backend: backend)
    return ToolboxUSBDevices(inspect: { package }, makeSource: { _ in NativeToolboxUSBSource(host: host) })
}

private func studio19Wait(_ condition: @MainActor @escaping () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await condition())
}

@MainActor private func studio19RemoveCapture(_ environment: AppEnvironment, captureID: UUID, ownerID: UUID) async {
    try? await environment.database.writer { db in
        try db.execute(sql: "DELETE FROM toolbox_captures WHERE capture_id=? AND owner_id=?", arguments: [captureID.uuidString, ownerID.uuidString])
        try db.execute(sql: "DELETE FROM toolbox_capture_index WHERE capture_id=? AND owner_id=?", arguments: [captureID.uuidString, ownerID.uuidString])
    }
}

@Suite("Studio 1.9 USB serial assistant", .serialized, .timeLimit(.minutes(2)))
@MainActor struct Studio19SerialTests {
    @Test func driverKitRequiresAnMSeriesIPad() {
        for id in ["iPad13,4", "iPad13,17", "iPad14,6", "iPad14,11", "iPad15,3",
                   "iPad16,3", "iPad16,6", "iPad16,11", "iPad17,4"] {
            #expect(USBDriverPackage.supportsDriverKit(machine: id))
        }
        for id in ["iPhone18,2", "iPad13,2", "iPad13,18", "iPad14,1", "iPad15,7",
                   "iPad16,2", "iPad19,2", "iPad17,99", "iPad16,3 ", "arm64", "Mac16,1", ""] {
            #expect(!USBDriverPackage.supportsDriverKit(machine: id))
        }
    }

    @Test func prolificProbeDistinguishesStallFromInterruptedConnection() async throws {
        for version: UInt16 in [0x0300, 0x0500] {
            for status: UInt32 in [0, 0xe0005000, 0xe00002d6, 0xe00002c0, 0xe00002e2] {
                let device = Studio19WireDevice(vendor: 0x067b, product: 0x2303)
                await device.setProlificVersion(version, probeStatus: Int32(bitPattern: status))
                if status == 0 || status == 0xe0005000 {
                    let connection = try await USBSerialClient.connect(channel: device, settings: USBSerialSettings())
                    let controls = await device.controls
                    #expect(controls.first?.value == 0x8080)
                    #expect(controls.dropFirst().first?.request == (status == 0 ? 1 : 0x80))
                    try await connection.send(Data([65, 66]))
                    #expect(await device.writes == [Data([65, 66])])
                    await connection.close()
                } else {
                    let expected: USBClientError = status == 0xe00002c0 ? .detached : .io(Int32(bitPattern: status))
                    await #expect(throws: expected) {
                        _ = try await USBSerialClient.connect(channel: device, settings: USBSerialSettings())
                    }
                    #expect(await device.controls.count == 1)
                    #expect(await device.writes.isEmpty)
                }
                #expect(await device.closed)
            }
        }
    }

    @Test func usbSettingsRespectSelectedAdapterAndReset() async throws {
        let backend = Studio19HotplugBackend()
        try await backend.plug(service: 790, vendor: 0x0403, product: 0x6001,
            interfaceClass: 255, subclass: 255, protocolID: 255)
        let devices = try studio19USBDevices(backend: backend)
        await devices.refresh().value
        devices.select(790)
        var setup = ToolboxConnectionSetup()
        setup.serial.connection = .usb
        #expect(devices.configurationIssue(setup) == nil)
        setup.usbDataBits = 6
        #expect(devices.configurationIssue(setup) != nil)
        setup.usbDataBits = 8
        setup.usbBaud = "50"
        #expect(devices.configurationIssue(setup) != nil)
        setup.usbBaud = "115200"
        let pending = try devices.request(settings: setup.usbSettings())
        devices.reset()
        #expect(throws: ToolboxUSBFailure.changedDevice) { try pending.validate() }
        #expect(await backend.opened.isEmpty)
    }

    @Test func driverKit25PackageGateAndUnsupportedPlatformFallback() throws {
        #expect(USBDriverPackage.minimumDriverKitVersion == "25.0")
        #if targetEnvironment(simulator) || os(macOS)
        #expect(!USBDriverPackage.isPlatformSupported)
        #expect(!ToolboxConnection.includesUSBSerialDriver)
        #endif
        // TCP/UDP/Bluetooth fallback remains valid without a USB driver.
        var network = ToolboxConnectionSetup()
        network.address = "127.0.0.1"; network.port = "502"
        #expect(network.inputIssues(for: .serialAssistant).isEmpty)
        network.serial.connection = .udp
        #expect(network.inputIssues(for: .serialAssistant).isEmpty)

        var usb = ToolboxConnectionSetup()
        usb.serial.connection = .usb
        for invalid in ["", "0", "49", "3500001", "abc", "115200.5"] {
            usb.usbBaud = invalid
            let issues = usb.inputIssues(for: .serialAssistant)
            #expect(issues == [.invalidUSBSettings])
            #expect(issues.first?.field == .usb)
            #expect(issues.first?.errorDescription?.isEmpty == false)
        }
        usb.usbBaud = "921600"; usb.usbDataBits = 7; usb.usbParity = 2; usb.usbStopBits = 2
        #expect(usb.inputIssues(for: .serialAssistant).isEmpty)
        let settings = try usb.usbSettings()
        #expect(settings.baud == 921600 && settings.dataBits == 7 && settings.parity == .even && settings.stopBits == 2)

        // Exact DriverKit 25.0 manifest is accepted; the old 27.0 manifest is rejected.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-dext-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appendingPathComponent(USBDriverPackage.payloadRelativePath)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        func writeManifest(_ minimum: String) throws {
            let info: [String: Any] = [
                "CFBundleIdentifier": USBDriverPackage.bundleIdentifier,
                "CFBundlePackageType": "DEXT", "CFBundleExecutable": USBDriverPackage.serviceClass,
                "FloeUSBMinimumDriverKitVersion": minimum, "FloeUSBWireVersion": 1,
                "IOKitPersonalities": ["CP210x": [
                    "CFBundleIdentifier": USBDriverPackage.bundleIdentifier,
                    "CFBundleIdentifierKernel": "com.apple.kpi.iokit",
                    "IOProviderClass": "IOUSBHostInterface", "IOClass": "IOUserService",
                    "IOUserClass": USBDriverPackage.serviceClass, "IOUserServerName": USBDriverPackage.bundleIdentifier,
                    "FloeUSBUserClientProperties": ["IOClass": "IOUserUserClient", "IOUserClass": USBDriverPackage.userClientClass],
                    "idVendor": 0x10c4, "idProduct": 0xea60, "bConfigurationValue": 1,
                    "bInterfaceNumber": 0, "bInterfaceClass": 255, "bInterfaceSubClass": 0, "bInterfaceProtocol": 0,
                ]],
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: payload.appendingPathComponent("Info.plist"))
            try Data([0xcf, 0xfa, 0xed, 0xfe]).write(to: payload.appendingPathComponent(USBDriverPackage.serviceClass))
        }
        try writeManifest("25.0")
        guard case .bundledUnverified = USBDriverPackage.inspect(in: root) else {
            Issue.record("DriverKit 25.0 manifest was not accepted"); return
        }
        try writeManifest("27.0")
        guard case .invalid = USBDriverPackage.inspect(in: root) else {
            Issue.record("Stale DriverKit 27.0 manifest was accepted"); return
        }
    }

    @Test func discoverySelectionAndChipConfigurationUseExactWireIdentity() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let backend = Studio19HotplugBackend()
        let first = try await backend.plug(service: 201)
        let second = try await backend.plug(service: 202)
        // Same driver server/class but an unapproved interface protocol stays unmatched.
        try await backend.plug(service: 203, protocolID: 1)
        let devices = try studio19USBDevices(backend: backend)
        devices.scanIfNeeded()
        try await studio19Wait { devices.devices.count == 2 }
        #expect(devices.devices.map(\.id) == [201, 202])
        if case .result(let snapshot) = devices.state { #expect(snapshot.unmatchedOwnServiceCount == 1) }
        else { Issue.record("Expected discovery result") }
        #expect(throws: ToolboxUSBFailure.chooseDevice) { _ = try devices.request(settings: USBSerialSettings()) }

        devices.select(202)
        var setup = ToolboxConnectionSetup()
        setup.serial.connection = .usb
        setup.usbBaud = "57600"; setup.usbDataBits = 8; setup.usbParity = 2; setup.usbStopBits = 2
        setup.usbRequest = try devices.request(settings: setup.usbSettings())
        let connection = try await ToolboxConnection.open(tool: .serialAssistant, setup: setup,
            environment: environment, workbenchModels: false, usbDevices: devices)
        let captureID = connection.lease.sessionID, ownerID = connection.id
        do {
            #expect(await backend.opened == [202])
            #expect(await first.controls.isEmpty)
            #expect(await second.controls.map(\.request) == [0x00, 0x1e, 0x03, 0x07])
            let baudPayload = try #require(await second.controls.first(where: { $0.request == 0x1e })?.payload)
            #expect(baudPayload == Data([0x00, 0xe1, 0x00, 0x00])) // 57600 little-endian
            #expect(await second.controls.first(where: { $0.request == 0x03 })?.value == ((8 << 8) | (2 << 4) | 2))
            #expect(connection.serial?.endpoint.transport == .usb)
            #expect(connection.serial?.endpoint.usbVendorID == 0x10c4)
            #expect(connection.usbSummary == "USB · 57600 baud · 8E2")
            await connection.close()
            #expect(await second.closed)
            await studio19RemoveCapture(environment, captureID: captureID, ownerID: ownerID)
        } catch {
            await connection.close()
            await studio19RemoveCapture(environment, captureID: captureID, ownerID: ownerID)
            throw error
        }
    }

    @Test func fullDuplexTxRxSkipsIdlePollsAndKeepsCaptureClean() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let backend = Studio19HotplugBackend()
        let wire = try await backend.plug(service: 310, vendor: 0x0403, product: 0x6001, subclass: 255, protocolID: 255)
        let devices = try studio19USBDevices(backend: backend)
        await devices.refresh().value; devices.select(310)
        var setup = ToolboxConnectionSetup()
        setup.serial.connection = .usb
        setup.usbRequest = try devices.request(settings: setup.usbSettings())
        let connection = try await ToolboxConnection.open(tool: .serialAssistant, setup: setup, environment: environment, usbDevices: devices)
        let captureID = connection.lease.sessionID, ownerID = connection.id
        func cleanup() async {
            await connection.close()
            await studio19RemoveCapture(environment, captureID: captureID, ownerID: ownerID)
        }
        do {
            let model = try #require(connection.serialModel)
            // Let the RX pump cross multiple 200 ms idle poll timeouts before any traffic.
            try await Task.sleep(for: .milliseconds(550))
            #expect(await wire.emptyPolls >= 2)
            #expect(await wire.readTimeouts.allSatisfy { $0 == 200 })
            let idleRecords = await connection.journal.snapshot().records
            #expect(idleRecords.count == 1) // Only the connection observation; zero empty RX rows.
            await model.refresh()
            #expect(model.visibleRecords.count == 1)

            await wire.queueRX(Data("PONG\r\n".utf8))
            model.input = "PING"; model.lineEnding = .crlf
            await model.send()
            try await studio19Wait { await connection.journal.snapshot().records.contains { $0.direction == .received && !$0.bytes.isEmpty } }
            #expect(await wire.writes == [Data("PING\r\n".utf8)])
            let records = await connection.journal.snapshot().records
            #expect(records.filter { $0.direction == .received }.map(\.bytes) == [Data("PONG\r\n".utf8)])
            #expect(records.filter { $0.direction == .sent }.map(\.bytes) == [Data("PING\r\n".utf8)])
            #expect(!records.contains { $0.direction == .received && $0.bytes.isEmpty })
            await cleanup()
        } catch { await cleanup(); throw error }
    }

    @Test func modbusRTUOverUSBSurvivesIdleReadTimeouts() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let backend = Studio19HotplugBackend()
        let wire = try await backend.plug(service: 320)
        await wire.setEmptyPollsBeforeData(3)
        let devices = try studio19USBDevices(backend: backend)
        await devices.refresh().value; devices.select(320)
        var setup = ToolboxConnectionSetup()
        setup.serial.connection = .usb; setup.serial.protocolType = .modbus; setup.serial.modbusFraming = .rtu
        setup.usbRequest = try devices.request(settings: setup.usbSettings())
        let connection = try await ToolboxConnection.open(tool: .serialAssistant, setup: setup, environment: environment, usbDevices: devices)
        let captureID = connection.lease.sessionID, ownerID = connection.id
        func cleanup() async {
            await connection.close()
            await studio19RemoveCapture(environment, captureID: captureID, ownerID: ownerID)
        }
        do {
            let workbench = try #require(connection.modbusModel)
            #expect(connection.serialModel == nil)
            workbench.draft = ModbusOperationDraft(kind: .readHoldingRegisters, unitText: "1",
                addressText: "40001", quantityText: "2", readBack: false)
            await workbench.refreshPreview()
            let request = try #require(workbench.requestPreview)
            #expect(request.count == 8)
            // Device answers only after 3 empty USB poll timeouts.
            let reply = try ModbusCodec.encode(unit: 1, pdu: Data([3, 4, 0x12, 0x34, 0xab, 0xcd]), framing: .rtu)
            await wire.queueRX(reply)
            await workbench.execute(workbench.draft)
            #expect(workbench.issue == nil)
            #expect(await wire.emptyPolls >= 3)
            #expect(workbench.result?.report?.fields["registerValues"] == "4660,43981")
            #expect(connection.active)
            await cleanup()
        } catch { await cleanup(); throw error }
    }

    @Test func hotplugArrivalDepartureAndActiveSessionUnplugRecovery() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let backend = Studio19HotplugBackend()
        let devices = try studio19USBDevices(backend: backend)
        await devices.refresh().value
        #expect(devices.devices.isEmpty)

        // Hotplug arrival is discovered without another manual scan.
        try await backend.plug(service: 401)
        try await studio19Wait { devices.devices.map(\.id) == [401] }
        devices.select(401)
        let stale = try devices.request(settings: USBSerialSettings())
        await backend.unplug(service: 401)
        try await studio19Wait { devices.selectedID == nil && devices.devices.isEmpty }
        #expect(throws: ToolboxUSBFailure.changedDevice) { try stale.validate() }
        #expect(throws: ToolboxUSBFailure.chooseDevice) { _ = try devices.request(settings: USBSerialSettings()) }

        // Plug in a replacement adapter and connect through the real center.
        let replacement = try await backend.plug(service: 402)
        try await studio19Wait { devices.devices.map(\.id) == [402] }
        devices.select(402)
        let center = ToolboxCenter(environment: environment, usbDevices: devices)
        var setup = ToolboxConnectionSetup()
        setup.serial.connection = .usb
        setup.usbRequest = try devices.request(settings: setup.usbSettings())
        center.connect(.serialAssistant, setup: setup)
        try await studio19Wait { center.connections[.serialAssistant]?.active == true }
        let oldSession = try #require(center.connections[.serialAssistant]?.serial)

        // Cable removal while connected fences the session and reports a clear disconnect.
        await backend.unplug(service: 402)
        try await studio19Wait { center.connections[.serialAssistant] == nil && !center.connecting.contains(.serialAssistant) }
        #expect(center.failures[.serialAssistant] == ToolboxUSBFailure.closed.errorDescription)
        #expect(center.failureDetails[.serialAssistant] == nil)
        await #expect(throws: ToolboxError.staleSession) { try await oldSession.send(Data([1]), expected: oldSession.lease) }
        #expect(await replacement.writes.isEmpty) // Failed/unplugged traffic is never replayed.

        // A newly attached adapter is rediscovered and reconnects on a fresh generation.
        let fresh = try await backend.plug(service: 403)
        try await studio19Wait { devices.devices.map(\.id) == [403] }
        devices.select(403)
        var reconnect = ToolboxConnectionSetup()
        reconnect.serial.connection = .usb
        reconnect.usbRequest = try devices.request(settings: reconnect.usbSettings())
        center.connect(.serialAssistant, setup: reconnect)
        try await studio19Wait { center.connections[.serialAssistant]?.active == true }
        let live = try #require(center.connections[.serialAssistant])
        try await live.serial?.send(Data([0x55, 0xaa]), expected: live.lease)
        #expect(await fresh.writes == [Data([0x55, 0xaa])])
        let captureID = live.lease.sessionID, ownerID = live.id
        await center.disconnect(.serialAssistant)
        await studio19RemoveCapture(environment, captureID: captureID, ownerID: ownerID)
    }

    @Test func faultInjectionPermissionBusyCorruptShortWriteAndStopGenerationFailClosed() async throws {
        #expect(ToolboxUSBFailure.from(USBClientError.io(Int32(bitPattern: 0xe00002e2))) == .permissionDenied)
        #expect(ToolboxUSBFailure.from(USBClientError.io(Int32(bitPattern: 0xe00002d5))) == .busy)
        #expect(ToolboxUSBFailure.from(USBClientError.io(Int32(bitPattern: 0xe00002c5))) == .busy)
        #expect(ToolboxUSBFailure.from(USBClientError.io(Int32(bitPattern: 0xe00002c0))) == .closed)
        #expect(ToolboxUSBFailure.from(USBClientError.detached) == .closed)
        // Preserve the existing diagnostic mapping for kIOReturnNotPrivileged.
        #expect(ToolboxUSBFailure.from(USBRegistryError.io(-536870207)) == .system(-536870207))
        #expect(ToolboxUSBFailure.permissionDenied.errorDescription?.contains("权限") == true)
        #expect(ToolboxUSBFailure.closed.errorDescription?.contains("断开") == true)

        // Short bulk write fails without replaying the unconfirmed tail.
        let shortWire = Studio19WireDevice()
        let shortConnection = try await USBSerialClient.connect(channel: shortWire, settings: USBSerialSettings())
        await shortWire.shortWriteOnce()
        await #expect(throws: ToolboxError.self) { try await shortConnection.send(Data([1, 2, 3, 4])) }
        #expect(await shortWire.writeRequests == [Data([1, 2, 3, 4])])
        #expect(await shortWire.writes == [Data([1, 2, 3])])
        await shortConnection.close()

        // Corrupt reply magic fails closed and closes the channel.
        let corruptWire = Studio19WireDevice()
        let corruptConnection = try await USBSerialClient.connect(channel: corruptWire, settings: USBSerialSettings())
        await corruptWire.corruptReplyOnce()
        await #expect(throws: USBClientError.invalidPacket) { try await corruptConnection.send(Data([9])) }
        #expect(await corruptWire.closed)

        // Exact DriverKit Stop() generation-bumped kIOReturnNoDevice is a disconnect, not a bad packet.
        let stoppedWire = Studio19WireDevice()
        let stoppedConnection = try await USBSerialClient.connect(channel: stoppedWire, settings: USBSerialSettings())
        await stoppedWire.failNextWrite(status: Int32(bitPattern: 0xe00002c0))
        await stoppedWire.unplug()
        await #expect(throws: USBClientError.detached) { try await stoppedConnection.send(Data([7])) }
        #expect(ToolboxUSBFailure.from(USBClientError.detached) == .closed)
        #expect(await stoppedWire.closed)
        #expect(await stoppedWire.writes.isEmpty)
    }

    @Test func nonEmptySerialProjectEditedAndReopened() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-serial-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("floe.sqlite")
        let historyURL = root.appendingPathComponent("Toolbox/History/recent.json")
        let exportRoot = root.appendingPathComponent("Exports", isDirectory: true)
        let backend = Studio19HotplugBackend()
        let match = USBDriverInterfaceMatch(vendorID: 0x10c4, productID: 0xea60, configurationValue: 1,
            interfaceNumber: 0, interfaceClass: 255, interfaceSubclass: 0, interfaceProtocol: 0)

        let database = try DatabaseManager(path: databaseURL); try await database.migrate()
        let store = ToolboxCaptureStore(database: database, exportRoot: exportRoot)
        let ownerID = UUID(), lease = SessionLease(ownerID: ownerID)
        let journal = try await CaptureJournal(ownerID: ownerID, captureID: lease.sessionID,
            repository: store, limits: CaptureLimits(), redactor: CaptureRedactor(knownSecrets: [Data("s3cr3t".utf8)]))
        try await store.describe(captureID: lease.sessionID, ownerID: ownerID, title: "USB 串口 1", kind: "serialAssistant")

        let host = try USBRegistryHost(matches: [match], backend: backend)
        let wire = try await backend.plug(service: 501)
        let snapshot = try await host.discover()
        let connection = try await host.connect(selection: snapshot.select(registryEntryID: 501),
            settings: USBSerialSettings(baud: 115200, dataBits: 8, stopBits: 1, parity: .none))
        let transport = ToolboxUSBTransport(connection: connection)
        let endpoint = try SerialEndpoint(title: "USB 串口 1", transport: .usb, wireProtocol: .raw,
            usbVendorID: 0x10c4, usbProductID: 0xea60)
        let session = try SerialSession(lease: lease, endpoint: endpoint, journal: journal,
            connection: ToolboxUSBDataConnection(transport: transport), redactor: CaptureRedactor(knownSecrets: [Data("s3cr3t".utf8)]),
            maximumExchangeBytes: 65_536, authorize: { _ in true })
        try await session.send(Data("AT+VER\r\n".utf8), expected: lease)
        await wire.queueRX(Data("FLOE-1.9\r\n".utf8))
        #expect(try await session.receive(expected: lease) == Data("FLOE-1.9\r\n".utf8))
        try await session.send(Data("token=s3cr3t\r\n".utf8), expected: lease)
        let beforeClose = await journal.snapshot()
        #expect(beforeClose.records.contains { $0.direction == .received && $0.bytes == Data("FLOE-1.9\r\n".utf8) })
        #expect(beforeClose.records.contains { $0.direction == .sent && $0.redacted && $0.bytes.isEmpty })
        let snapshotURL = try await journal.saveSnapshot()

        // Edit non-default USB parameters and persist the project history.
        var edited = ToolboxConnectionSetup()
        edited.serial.connection = .usb; edited.usbBaud = "921600"
        edited.usbDataBits = 7; edited.usbParity = 2; edited.usbStopBits = 2
        let history = ToolboxHistoryStore(fileURL: historyURL)
        let attempt = UUID()
        try #require(history.begin(.connection(tool: .serialAssistant, setup: edited), attemptID: attempt) != nil)
        history.finish(attempt, outcome: .ready)
        #expect(!history.persistenceFailed)
        await session.close()
        try await database.close()

        // Reopen from disk: edited settings and non-empty capture survive intact.
        let reopenedHistory = ToolboxHistoryStore(fileURL: historyURL)
        #expect(!reopenedHistory.persistenceFailed)
        let entry = try #require(reopenedHistory.records(for: .serialAssistant).first)
        #expect(entry.outcome == .ready)
        #expect(entry.configuration.label == "USB · 921600 · 7E2")
        let restoredSetup = try #require(entry.configuration.connectionSetup())
        #expect(restoredSetup.usbRequest == nil) // Reopening never auto-connects a USB target.
        let expectedSettings = try USBSerialSettings(baud: 921600, dataBits: 7, stopBits: 2, parity: .even)
        #expect(try restoredSetup.usbSettings() == expectedSettings)

        let reopenedDB = try DatabaseManager(path: databaseURL)
        let reopenedStore = ToolboxCaptureStore(database: reopenedDB, exportRoot: exportRoot)
        let summaries = try await reopenedStore.summaries()
        #expect(summaries.contains { $0.id == lease.sessionID && $0.ownerID == ownerID && $0.title == "USB 串口 1" })
        let restored = try #require(await reopenedStore.load(captureID: lease.sessionID, ownerID: ownerID))
        #expect(restored == beforeClose)
        await #expect(throws: ToolboxError.denied) { _ = try await reopenedStore.load(captureID: lease.sessionID, ownerID: UUID()) }
        let snapshotData = try Data(contentsOf: snapshotURL)
        #expect(try JSONDecoder().decode(CaptureState.self, from: snapshotData) == beforeClose)

        // Continue editing the reopened project with a fresh wire session.
        let reopenedJournal = try await CaptureJournal(ownerID: ownerID, captureID: lease.sessionID,
            repository: reopenedStore, limits: CaptureLimits(), redactor: CaptureRedactor())
        #expect(await reopenedJournal.snapshot() == beforeClose)
        let freshWire = try await backend.plug(service: 502)
        let freshHost = try USBRegistryHost(matches: [match], backend: backend)
        let freshSnapshot = try await freshHost.discover()
        let freshConnection = try await freshHost.connect(selection: freshSnapshot.select(registryEntryID: 502),
            settings: try restoredSetup.usbSettings())
        let freshSession = try SerialSession(lease: lease, endpoint: endpoint, journal: reopenedJournal,
            connection: ToolboxUSBDataConnection(transport: ToolboxUSBTransport(connection: freshConnection)),
            maximumExchangeBytes: 65_536, authorize: { _ in true })
        await freshWire.queueRX(Data("AFTER-REOPEN".utf8))
        #expect(try await freshSession.receive(expected: lease) == Data("AFTER-REOPEN".utf8))
        let after = await reopenedJournal.snapshot()
        #expect(after.revision == beforeClose.revision + 1)
        #expect(after.records.last?.bytes == Data("AFTER-REOPEN".utf8))
        #expect(after.records.count == beforeClose.records.count + 1)
        await freshSession.close()
        try await reopenedDB.close()
    }
}
#endif
