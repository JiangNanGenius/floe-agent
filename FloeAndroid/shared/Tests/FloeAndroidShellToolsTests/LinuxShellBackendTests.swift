// SPDX-License-Identifier: MPL-2.0
//
// Authored-only focused suite: the Android Linux shell backend
// (job-1bd4fcce5eca4856). NOT executed by the authoring job; host-runnable
// once Main adds the `FloeAndroidShellToolsTests` target. All engine
// interaction rides the synthetic `FakeLinuxShellTransport`; nothing here
// touches a device, the runtime component, files outside the test temporary
// directory, or any credential.
import XCTest
import Foundation
import FloeCore
import FloeTools
@testable import FloeAndroidShellTools

final class LinuxShellBackendTests: XCTestCase {

    private func makeBackend(qualified: Bool = true,
                             transport: FakeLinuxShellTransport = FakeLinuxShellTransport())
        -> (AndroidLinuxShellBackend, FakeLinuxShellTransport)
    {
        let configuration = AndroidLinuxShellBackend.Configuration(
            pollIntervalNanos: 1_000_000,
            releaseGrace: 0.2,
            stdinWriteRetries: 8,
            reconcileIntervalNanos: 5_000_000,
            reconcileObservation: 30
        )
        let backend = AndroidLinuxShellBackend(
            transport: transport,
            readiness: StaticLinuxShellReadiness(qualified: qualified),
            configuration: configuration)
        return (backend, transport)
    }

    /// Builds the backend over a forwarding transport that answers the CURRENT
    /// explicit-EOF protocol honestly (see `ExplicitEofAckShellTransport` at
    /// the bottom of this file). The shared fake stays available for scripts
    /// and start/poll evidence; only the `shellInput` replies differ.
    private func makeBackendWithExplicitEofAck(
        fake: FakeLinuxShellTransport = FakeLinuxShellTransport()
    ) -> (backend: AndroidLinuxShellBackend, fake: FakeLinuxShellTransport,
          eof: ExplicitEofAckShellTransport) {
        let configuration = AndroidLinuxShellBackend.Configuration(
            pollIntervalNanos: 1_000_000,
            releaseGrace: 0.2,
            stdinWriteRetries: 8,
            reconcileIntervalNanos: 5_000_000,
            reconcileObservation: 30
        )
        let ack = ExplicitEofAckShellTransport(fake)
        let backend = AndroidLinuxShellBackend(
            transport: ack,
            readiness: StaticLinuxShellReadiness(qualified: true),
            configuration: configuration)
        return (backend, fake, ack)
    }

    private func runRequest(root: URL,
                            runID: UUID? = UUID(),
                            conversationID: UUID? = nil,
                            environment: [String: String] = [:],
                            stdin: String? = nil,
                            timeout: TimeInterval = 1,
                            gateTimeout: TimeInterval = 0.5,
                            maxOutputBytes: Int = 64 * 1024) -> ShellRunRequest {
        ShellRunRequest(command: "echo test", cwd: ".", rootURL: root,
                        environment: environment, stdin: stdin,
                        timeout: timeout, gateTimeout: gateTimeout,
                        maxOutputBytes: maxOutputBytes,
                        sessionID: "run:unit-test:call-1",
                        runID: runID, toolEnvironment: nil,
                        conversationID: conversationID)
    }

    func testSuccessfulProcessWithoutSavedWorkspaceIsFailure() async throws {
        for status in [nil, "conflict"] as [String?] {
            let root = try ShellTestRoot.make()
            let (backend, transport) = makeBackend()
            transport.pollScript = { session, cursor, _ in
                FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "process output",
                    state: .terminated, released: true, exit: 0, workspaceStatus: status)
            }
            let outcome = await backend.run(runRequest(root: root), cancellation: nil)
            guard case .failed(let message) = outcome else { return XCTFail("unsaved files must not be successful exit") }
            XCTAssertTrue(message.contains("not fully saved"))
            let busy = await backend.isEngineSlotBusy()
            XCTAssertFalse(busy, "actual process release is distinct from file outcome")
        }
    }

    // MARK: - Fail-closed authority

    func testMissingRunOwnerFailsClosedWithoutTouchingTransport() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        let outcome = await backend.run(runRequest(root: root, runID: nil), cancellation: nil)
        guard case .failed(let message) = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertTrue(message.contains("run owner"))
        XCTAssertEqual(transport.recordedStartCount, 0)
    }

    func testUnqualifiedReadinessFailsClosedWithoutTouchingTransport() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend(qualified: false)
        let outcome = await backend.run(runRequest(root: root), cancellation: nil)
        guard case .failed(let message) = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertTrue(message.contains("test-guidance"))
        XCTAssertEqual(transport.recordedStartCount, 0)
    }

    func testExplicitEnvIsCarriedUnchangedWithinEngineBounds() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "") }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                                                state: .terminated, released: true, exit: 0)
        }
        let outcome = await backend.run(runRequest(root: root, environment: ["BUILD_MODE": "debug"]), cancellation: nil)
        guard case .exited = outcome else { return XCTFail("expected exited, got \(outcome)") }
        XCTAssertEqual(transport.starts.first?.environment, ["BUILD_MODE": "debug"],
                       "the explicit caller env rides the typed start request unchanged")
    }

    func testAuthorityReservedEnvKeysFailClosedBeforeDispatch() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        let outcome = await backend.run(runRequest(root: root, environment: ["FLOE_TOKEN": "x"]), cancellation: nil)
        guard case .failed(let message) = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertTrue(message.contains("reserved"), message)
        XCTAssertEqual(transport.recordedStartCount, 0, "a reserved key never reaches the engine")
    }

    func testOverlongCommandRefusedLocally() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        var request = runRequest(root: root)
        request.command = String(repeating: "a", count: 17 * 1024)
        let outcome = await backend.run(request, cancellation: nil)
        guard case .failed = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertEqual(transport.recordedStartCount, 0)
    }

    // MARK: - Merged-output honesty

    func testTerminalWithoutProvenEofReportsCaptureLoss() async throws {
        let root = try ShellTestRoot.make()
        let (backend, transport, _) = makeBackendWithExplicitEofAck()
        transport.pollScript = { session, cursor, _ in
            var page = FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "partial",
                state: .terminated, released: true, exit: 0)
            page.capturedOutputTruncated = true
            return page
        }
        let result = await backend.run(runRequest(root: root), cancellation: nil)
        guard case .exited(0, let output, _, let cut, _, _) = result else { return XCTFail("expected exit") }
        XCTAssertTrue(cut)
        XCTAssertTrue(output.contains("partial"))
        XCTAssertEqual(transport.starts.count, 1)
    }

    func testReleasedBurstContinuesByCursorWithoutExecutingAgain() async throws {
        let root = try ShellTestRoot.make()
        let (backend, transport, _) = makeBackendWithExplicitEofAck()
        let text = "头部足够\n" + String(repeating: "甲乙🌊\n", count: 30_000) + "中段唯一\n"
            + String(repeating: "丙丁\n", count: 50_000) + "末尾唯一"
        let bytes = Data(text.utf8)
        transport.pollScript = { session, cursor, _ in
            let segment = bytes.dropFirst(Int(cursor)).prefix(16_384)
            var page = FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                state: .terminated, released: true, exit: 0)
            page.mergedOutput = Data(segment)
            page.cursor += UInt64(segment.count)
            page.more = page.cursor < UInt64(bytes.count)
            return page
        }
        let result = await backend.run(runRequest(root: root, maxOutputBytes: 1_048_576), cancellation: nil)
        guard case .exited(0, let output, _, let cut, _, _) = result else { return XCTFail("expected exit") }
        XCTAssertEqual(transport.starts.count, 1)
        XCTAssertEqual(Data(output.utf8), bytes)
        XCTAssertFalse(cut)
    }

    func testLostTerminalPageDoesNotRepeatCommandOrPretendComplete() async throws {
        let root = try ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            FakeLinuxShellTransport.page(session: session, cursor: cursor, text: nth == 1 ? "first" : "",
                more: nth == 1, state: .terminated, released: true, exit: 0)
        }
        let result = await backend.run(runRequest(root: root), cancellation: nil)
        guard case .exited(0, let output, _, let cut, _, _) = result else { return XCTFail("expected exit") }
        XCTAssertTrue(output.contains("terminal tail unavailable"))
        XCTAssertTrue(cut)
        XCTAssertEqual(transport.starts.count, 1)
        XCTAssertEqual(transport.pollCount, 2)
    }

    func testRunMapsMergedPTYOutputToExitedWithEmptyStderr() async {
        // Corrected against the CURRENT explicit-EOF protocol (private
        // postimage, job-cfeb544233f74be2). Original failure (attempt-02):
        // stderr carried "[metadata] stdin EOF unconfirmed (reply carried no
        // stdinEof state); no delivery was assumed" because the shared
        // FakeLinuxShellTransport predates the additive `stdinEof` field and
        // never acknowledges the one-shot EOF page. The merged-output
        // assertions below stay byte-for-byte; the fake host now gives the
        // genuine explicit "closed" acknowledgment, so the empty note channel
        // is proven for the right reason, never by ignoring unconfirmed
        // delivery (AndroidLinuxShellStdinEofTests keeps asserting that note
        // for a deliberately non-acknowledging transport).
        let root = try! ShellTestRoot.make()
        let (backend, transport, eof) = makeBackendWithExplicitEofAck()
        let conversation = UUID()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 {
                return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "merged line\n")
            }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor + 12, text: "",
                                                state: .terminated, released: true, exit: 0)
        }
        let outcome = await backend.run(runRequest(root: root, conversationID: conversation), cancellation: nil)
        guard case .exited(let code, let stdout, let stderr, let truncated, let stderrTruncated, let durationMs) = outcome else {
            return XCTFail("expected exited, got \(outcome)")
        }
        XCTAssertEqual(code, 0)
        XCTAssertEqual(stdout, "merged line\n")
        XCTAssertEqual(stderr, "", "no invented stdout/stderr split: merged bytes go to the output only")
        XCTAssertFalse(truncated)
        XCTAssertFalse(stderrTruncated)
        XCTAssertGreaterThanOrEqual(durationMs, 0)
        XCTAssertEqual(eof.operations, [.eofAcknowledged],
                       "a nil-stdin one-shot run sends exactly one separate empty EOF page command")
        XCTAssertTrue(transport.written.isEmpty, "nil stdin sends no data pages")
        // Engine start carried the exact owner identities unchanged.
        XCTAssertEqual(transport.starts.count, 1)
        XCTAssertEqual(transport.starts[0].conversationID, conversation)
        XCTAssertEqual(transport.starts[0].cwd, ".")
    }

    func testProjectIDIsStableForCanonicalRootAndNotRandom() async {
        let root = try! ShellTestRoot.make()
        let first = LinuxShellProjectMapping.projectID(forCanonicalCoreWorkspaceRoot: root)
        // A REAL alias of the SAME root (redundant "." component resolved by
        // standardization), not the parent directory: identical canonical
        // roots must map to one stable project UUID; parent/child identities
        // must stay distinct (asserted below).
        let sameRootAlias = root.appendingPathComponent(".").standardizedFileURL
        let second = LinuxShellProjectMapping.projectID(forCanonicalCoreWorkspaceRoot: sameRootAlias)
        XCTAssertEqual(first, second, "canonicalized identical roots map to one stable project UUID")
        let other = LinuxShellProjectMapping.projectID(forCanonicalCoreWorkspaceRoot: try! ShellTestRoot.make(name: "other"))
        XCTAssertNotEqual(first, other)
    }

    func testOutputCapTruncatesAndGapBytesAreHonest() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 {
                return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "0123456789", gap: 3)
            }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor + 10, text: "",
                                                state: .terminated, released: true, exit: 0)
        }
        let outcome = await backend.run(runRequest(root: root, maxOutputBytes: 4), cancellation: nil)
        guard case .exited(_, let stdout, _, let truncated, _, _) = outcome else {
            return XCTFail("expected exited, got \(outcome)")
        }
        XCTAssertEqual(stdout.utf8.count, 4)
        XCTAssertTrue(truncated, "both the caller cap AND engine gapBytes must surface as truncation")
    }

    func testSignalTerminatedWithoutFabricatedExit() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 {
                return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "partial")
            }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor + 7, text: "",
                                                state: .terminated, released: true, exit: nil, termSig: 9)
        }
        let outcome = await backend.run(runRequest(root: root), cancellation: nil)
        guard case .exited(let code, let stdout, _, _, _, _) = outcome else {
            return XCTFail("expected exited, got \(outcome)")
        }
        XCTAssertEqual(code, 128 + 9, "signalled terminal maps to the documented POSIX convention")
        XCTAssertEqual(stdout, "partial")
    }

    func testWaitErrnoIsNeverBenign() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, _ in
            var page = FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                                                    state: .terminated, released: true, exit: 0)
            page.waitErrno = 4
            return page
        }
        let outcome = await backend.run(runRequest(root: root), cancellation: nil)
        guard case .failed(let message) = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertTrue(message.contains("waitErrno=4"))
    }

    // MARK: - Timeouts, cancellation, gate

    func testRunTimeoutIsReportedHonestAndLeaseRetainedUntilRelease() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.releaseAfterCancel = false
        transport.pollScript = { session, cursor, _ in
            FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "still running", more: false)
        }
        let outcome = await backend.run(runRequest(root: root, timeout: 0.05), cancellation: nil)
        guard case .timedOut(let partialStdout, _, _) = outcome else {
            return XCTFail("expected timedOut, got \(outcome)")
        }
        XCTAssertTrue(partialStdout.contains("still running"))
        XCTAssertEqual(transport.recordedCancelCount, 1, "a timeout requests the engine stop exactly once")
        // EOF != exit: the local answer timedOut does NOT free the slot while
        // the engine lease is unreconciled.
        let busy = await backend.isEngineSlotBusy()
        XCTAssertTrue(busy)
        var unreconciled = await backend.unreconciledSessions()
        XCTAssertEqual(unreconciled.count, 1)
        // When the engine finally proves the release, reconciliation frees the gate.
        let sessionID = unreconciled[0].engineSessionID
        transport.pollScript = { session, cursor, _ in
            session == sessionID
                ? FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                                               state: .terminated, released: true, exit: nil, termSig: 15)
                : nil
        }
        let drained = await shellWaitUntil {
            let unreconciled = await backend.unreconciledSessions()
            let busy = await backend.isEngineSlotBusy()
            return unreconciled.isEmpty && !busy
        }
        XCTAssertTrue(drained, "the retained lease must settle exactly when the engine reports leaseReleased")
        unreconciled = await backend.unreconciledSessions()
        XCTAssertTrue(unreconciled.isEmpty)
    }

    func testEngineStopReasonTimeoutOutranksLocalIntent() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        // The engine's OWN deadline fires first (stopReason=timeout) while
        // the local wait still has budget left: the engine truth must win.
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "work") }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor + 4, text: "",
                                                state: .terminated, released: true,
                                                cancelled: true, stopReason: "timeout",
                                                exit: nil, termSig: 15)
        }
        let outcome = await backend.run(runRequest(root: root, timeout: 5), cancellation: nil)
        guard case .timedOut(let partialStdout, _, _) = outcome else {
            return XCTFail("expected timedOut from the engine stop reason, got \(outcome)")
        }
        XCTAssertTrue(partialStdout.contains("work"))
        let busy = await backend.isEngineSlotBusy()
        XCTAssertFalse(busy, "a released lease frees the slot exactly when proven")
    }

    func testRunCancellationRequestsRemoteStopAndWaitsForRealRelease() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        let token = CancellationToken()
        // Region-safe (Swift 6): the transport's OWN script must not capture
        // the transport instance. The pre-cancel phase is exactly the
        // default busy page, so no script is needed.
        transport.pollScript = nil
        // Build the request OUTSIDE the Task (region-safe: the test class is
        // not Sendable; the Task only captures the actor + value types).
        let request = runRequest(root: root, timeout: 5)
        let runTask = Task {
            await backend.run(request, cancellation: token)
        }
        // Let it start, then cancel the Core-side wait.
        while transport.recordedStartCount == 0 { try? await Task.sleep(nanoseconds: 1_000_000) }
        token.cancel()
        // The release proof arrives via the cancel-aware default poll.
        // The first poll after the flip answers the NONTERMINAL cancelling
        // page (still no release proof); every later poll falls back to the
        // transport's stop-driven default, which releases ONLY once the
        // engine actually saw the stop. The closure captures a small
        // counter box, never the transport itself (region-safe).
        let flipCounter = PollFlipCounter()
        transport.pollScript = { session, cursor, _ in
            if flipCounter.nextIsFirst() {
                return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                                                    state: .cancelling, released: false)
            }
            return nil
        }
        let outcome = await runTask.value
        guard case .cancelled = outcome else { return XCTFail("expected cancelled, got \(outcome)") }
        XCTAssertEqual(transport.recordedCancelCount, 1)
        let drained = await shellWaitUntil { !(await backend.isEngineSlotBusy()) }
        XCTAssertTrue(drained)
    }

    func testGateBusyReportsNotStartedNeverFakeTimeout() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        // G07.3A: occupy the AGENT role slot with an agent-role session. A
        // human interactive terminal no longer blocks the Agent command (role
        // slots are independent); the SAME role still refuses honestly.
        let open = ShellOpenRequest(cwd: ".", rootURL: root, sessionID: "session-held", runID: UUID(),
                                    leaseRole: .agent)
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            return nil
        }
        _ = try! await backend.openSession(open, cancellation: nil)
        transport.pollScript = nil
        let outcome = await backend.run(runRequest(root: root, gateTimeout: 0.05), cancellation: nil)
        guard case .notStarted(let reason) = outcome else { return XCTFail("expected notStarted, got \(outcome)") }
        XCTAssertTrue(reason.contains("slot is occupied"))
        XCTAssertEqual(transport.starts.count, 1, "the gated run never reached the engine")
    }

    // MARK: - Sessions

    // MARK: - Owned Agent interactive output after a proven exit

    private func ownedShell() throws -> (ShellSessionCenter, FakeLinuxShellTransport, ToolContext) {
        let (backend, transport) = makeBackend()
        let center = ShellSessionCenter(backend: backend, ownershipHook: { _ in
            LinuxShellSessionOwnership(settlement: { _ in })
        })
        let context = ToolContext(runID: UUID(), toolCallID: "call-open",
                                  workspaceRootURL: try ShellTestRoot.make(),
                                  cancellation: CancellationToken(), conversationID: UUID(),
                                  clientSessionID: "run:owner")
        return (center, transport, context)
    }

    private func ownedPrompt(_ center: ShellSessionCenter, _ context: ToolContext) async throws -> String {
        let opened = try await ShellOpenTool(center: center).execute(.init(), context: context)
        XCTAssertTrue(opened.summary.contains("alive=true"))
        let ids = await center.activeSessionIDs(runID: context.runID)
        return try XCTUnwrap(ids.first)
    }

    private static func burst(_ bytes: Data, session: String, cursor: UInt64, base: UInt64 = 0) -> LinuxShellPollReply {
        let chunk = Data(bytes.dropFirst(Int(cursor - base)).prefix(16_384))
        var page = FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                                                state: .terminated, released: true, exit: 0)
        page.mergedOutput = chunk
        page.cursor += UInt64(chunk.count)
        page.more = page.cursor - base < UInt64(bytes.count)
        return page
    }

    func testOwnedOpenRetainsSingleLongLineAcrossUTF8Pages() async throws {
        let (center, transport, context) = try ownedShell()
        let text = String(repeating: "甲乙🌊", count: 5_000) + "中段唯一"
            + String(repeating: "丙丁", count: 12_000) + "末尾唯一"
        let bytes = Data(text.utf8)
        transport.pollScript = { session, cursor, _ in
            Self.burst(bytes, session: session, cursor: cursor)
        }
        let result = try await ShellOpenTool(center: center).execute(.init(), context: context)
        XCTAssertTrue(result.summary.contains("alive=false"))
        XCTAssertTrue(result.summaryTruncated)
        XCTAssertTrue(try XCTUnwrap(result.capturedOutput).hasSuffix(text))
        XCTAssertFalse(result.capturedOutputTruncated)
        XCTAssertEqual(transport.recordedStartCount, 1)
        XCTAssertEqual(transport.recordedPollCount, (bytes.count + 16_383) / 16_384)
        XCTAssertTrue(transport.written.isEmpty)
        XCTAssertEqual(transport.recordedCancelCount, 0)
        let active = await center.activeSessionIDs(runID: context.runID)
        XCTAssertTrue(active.isEmpty)
    }

    func testOwnedExchangeDrainsOnlyOwnerOnceWithoutRewritingInput() async throws {
        let (center, transport, context) = try ownedShell()
        let text = String(repeating: "甲乙🌊", count: 5_000) + "尾段唯一"
        let bytes = Data(text.utf8)
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            return Self.burst(bytes, session: session, cursor: cursor, base: 2)
        }
        let id = try await ownedPrompt(center, context)
        let tool = ShellExchangeTool(center: center)
        var sibling = context
        sibling.clientSessionID = "child:other"
        let denied = try await tool.execute(.init(sessionID: id, input: "no\n"), context: sibling)
        XCTAssertEqual(denied.exitStatus, 126)
        let foreign = ToolContext(runID: UUID(), workspaceRootURL: context.workspaceRootURL,
                                  cancellation: CancellationToken(), clientSessionID: context.clientSessionID)
        do {
            _ = try await tool.execute(.init(sessionID: id, input: "no\n"), context: foreign)
            XCTFail("foreign run reached another session")
        } catch FloeError.notFound(_) {}
        XCTAssertEqual(transport.recordedPollCount, 1)
        XCTAssertTrue(transport.written.isEmpty)
        var owner = context
        owner.toolCallID = "call-exchange"
        let result = try await tool.execute(.init(sessionID: id, input: "once\n"), context: owner)
        XCTAssertTrue(result.summary.contains("alive=false exitCode=0"))
        XCTAssertTrue(result.summary.contains("bytesRead=\(bytes.count + 2)"))
        XCTAssertTrue(try XCTUnwrap(result.capturedOutput).hasSuffix(text))
        XCTAssertFalse(result.capturedOutputTruncated)
        XCTAssertEqual(transport.written.map { $0.bytes }, [Data("once\n".utf8)])
        XCTAssertEqual(transport.recordedStartCount, 1)
        XCTAssertEqual(transport.recordedCancelCount, 0)
        let active = await center.activeSessionIDs(runID: context.runID)
        XCTAssertTrue(active.isEmpty)
    }

    func testOwnedOpenRejectsMissingForeignAndStalledTail() async throws {
        for fault in ["missing", "foreign", "stalled", "changedExit", "gap", "noEOF"] {
            let (center, transport, context) = try ownedShell()
            transport.pollScript = { session, cursor, nth in
                var page = FakeLinuxShellTransport.page(session: session, cursor: cursor,
                    text: nth == 1 ? "first" : "unrelated", more: nth == 1,
                    state: .terminated, released: true, exit: 0)
                if nth == 1 { return page }
                switch fault {
                case "missing": page.mergedOutput = Data(); page.cursor = cursor
                case "foreign": page.sessionID = "foreign"
                case "stalled": page.cursor = cursor
                case "changedExit": page.exitCode = 2
                case "gap": page.gapBytes = 1
                default: page.mergedOutput = Data(); page.cursor = cursor; page.capturedOutputTruncated = true
                }
                return page
            }
            let result = try await ShellOpenTool(center: center).execute(.init(), context: context)
            XCTAssertTrue(result.capturedOutputTruncated, fault)
            XCTAssertTrue(result.summary.contains("outputIncomplete=true"), fault)
            XCTAssertTrue(result.summary.hasSuffix("first"), fault)
            XCTAssertEqual(transport.recordedPollCount, 2)
            XCTAssertEqual(transport.recordedStartCount, 1)
        }
    }

    func testOwnedExchangeStopsAtExplicitBudgetWithoutRetry() async throws {
        let (center, transport, context) = try ownedShell()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "abc",
                                                more: true, state: .terminated, released: true, exit: 0)
        }
        let id = try await ownedPrompt(center, context)
        let result = try await ShellExchangeTool(center: center).execute(
            .init(sessionID: id, input: "once\n", maxBytes: 6), context: context)
        XCTAssertTrue(result.summary.hasSuffix("abcabc"))
        XCTAssertTrue(result.capturedOutputTruncated)
        XCTAssertTrue(result.summary.contains("outputIncomplete=true"))
        XCTAssertEqual(transport.recordedPollCount, 3)
        XCTAssertEqual(transport.written.count, 1)
        XCTAssertEqual(transport.recordedCancelCount, 0)
    }

    func testOwnedExchangeCancellationDuringReleasedReadDropsLatePage() async throws {
        let (center, transport, context) = try ownedShell()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            if nth == 3 { context.cancellation.cancel() }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor,
                text: nth == 2 ? "first" : "late", more: nth == 2, state: .terminated, released: true, exit: 0)
        }
        let id = try await ownedPrompt(center, context)
        let result = try await ShellExchangeTool(center: center).execute(
            .init(sessionID: id, input: "once\n"), context: context)
        XCTAssertTrue(result.capturedOutputTruncated)
        XCTAssertTrue(result.summary.hasSuffix("first"))
        XCTAssertEqual(transport.recordedPollCount, 3)
        XCTAssertEqual(transport.written.count, 1)
        XCTAssertEqual(transport.recordedCancelCount, 0)
    }

    func testOwnedOpenOnlyReceiptOrStoppedPageIsIncomplete() async throws {
        for stopped in [true, false] {
            let (center, transport, context) = try ownedShell()
            transport.pollScript = { session, cursor, _ in
                var page = FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                    more: stopped, state: .terminated, released: true, cancelled: stopped, exit: 0)
                page.capturedOutputTruncated = !stopped
                return page
            }
            let result = try await ShellOpenTool(center: center).execute(.init(), context: context)
            XCTAssertTrue(result.capturedOutputTruncated)
            XCTAssertTrue(result.summary.contains("outputIncomplete=true"))
            XCTAssertEqual(transport.recordedPollCount, 1)
            XCTAssertEqual(transport.recordedCancelCount, 0)
        }
    }

    func testOwnedOpenRedactsAfterJoiningSplitPages() async throws {
        let (center, transport, context) = try ownedShell()
        transport.pollScript = { session, cursor, nth in
            FakeLinuxShellTransport.page(session: session, cursor: cursor,
                text: nth == 1 ? "Bea" : "rer synthetic_sample\n末尾", more: nth == 1,
                state: .terminated, released: true, exit: 0)
        }
        let result = try await ShellOpenTool(center: center).execute(.init(), context: context)
        XCTAssertFalse(result.capturedOutputTruncated)
        XCTAssertTrue(result.summary.hasSuffix("末尾"))
        XCTAssertFalse((result.capturedOutput ?? result.summary).contains("synthetic_sample"))
    }

    func testOpenSessionDrainsInitialPromptAndKeepsAlive() async throws {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "sh-5.1# ") }
            return nil
        }
        let result = try await backend.openSession(
            ShellOpenRequest(command: "exec /bin/sh", cwd: ".", rootURL: root,
                             sessionID: "sess-1", runID: UUID(), conversationID: UUID()),
            cancellation: nil)
        XCTAssertTrue(result.alive)
        XCTAssertEqual(result.initialOutput, "sh-5.1# ")
        XCTAssertEqual(result.sessionID, "sess-1")
    }

    func testExchangeWritesInputAndAdvancesCursor() async throws {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            if nth == 2 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "hi\r\n") }
            return nil
        }
        _ = try await backend.openSession(
            ShellOpenRequest(command: "", cwd: ".", rootURL: root, sessionID: "sess-2", runID: UUID()),
            cancellation: nil)
        let result = try await backend.exchangeSession(
            ShellExchangeRequest(sessionID: "sess-2", input: "echo hi\n", waitMs: 200, maxBytes: 64 * 1024),
            cancellation: nil)
        XCTAssertTrue(result.alive)
        XCTAssertEqual(result.output, "hi\r\n")
        XCTAssertGreaterThan(result.bytesRead, 0)
        XCTAssertEqual(transport.written.last?.bytes, Data("echo hi\n".utf8))
        XCTAssertGreaterThan(result.bytesWritten, 0)
    }

    func testSignalInterruptWritesCtrlCByteKillRequestsEngineStop() async throws {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            return nil
        }
        _ = try await backend.openSession(
            ShellOpenRequest(cwd: ".", rootURL: root, sessionID: "sess-3", runID: UUID()),
            cancellation: nil)
        await backend.signalSession(sessionID: "sess-3", signal: .interrupt)
        XCTAssertEqual(transport.written.last?.bytes, Data([0x03]))
        XCTAssertEqual(transport.recordedCancelCount, 0)
        await backend.signalSession(sessionID: "sess-3", signal: .kill)
        XCTAssertEqual(transport.recordedCancelCount, 1, "TERM/KILL both map to the single engine-owned stop")
    }

    func testCloseRetainsOwnershipUntilLeaseReleased() async throws {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.releaseAfterCancel = false
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            return nil
        }
        _ = try await backend.openSession(
            ShellOpenRequest(cwd: ".", rootURL: root, sessionID: "sess-4", runID: UUID()),
            cancellation: nil)
        await backend.closeSession(sessionID: "sess-4")
        XCTAssertEqual(transport.recordedCancelCount, 1)
        let unreconciled = await backend.unreconciledSessions()
        XCTAssertEqual(unreconciled.count, 1, "close is a stop REQUEST; ownership stays until release")
        // Engine proves the release.
        let engineID = unreconciled[0].engineSessionID
        transport.releaseAfterCancel = true
        transport.pollScript = nil
        _ = engineID
        let drained = await shellWaitUntil {
            let unreconciled = await backend.unreconciledSessions()
            let busy = await backend.isEngineSlotBusy()
            return unreconciled.isEmpty && !busy
        }
        XCTAssertTrue(drained)
    }

    func testResizePassesExactDimensions() async throws {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "$ ") }
            return nil
        }
        _ = try await backend.openSession(
            ShellOpenRequest(cwd: ".", rootURL: root, sessionID: "sess-5", runID: UUID()),
            cancellation: nil)
        await backend.resizeSession(sessionID: "sess-5", columns: 120, rows: 40)
        XCTAssertEqual(transport.resizes.last?.columns, 120)
        XCTAssertEqual(transport.resizes.last?.rows, 40)
    }

    func testStdinOneShotWritesThenEot() async throws {
        // Corrected against the CURRENT explicit-EOF protocol (private
        // postimage, job-cfeb544233f74be2). Original failure (attempt-02):
        // "8 bytes" != "9 bytes" — this fixture still expected the pre-EOF
        // in-band PTY 0x04 EOT byte. The current protocol never invents a
        // trailing control byte: the payload rides shell.input data pages and
        // ONE separate EMPTY page commands the close, acknowledged by the
        // engine with stdinEof == "closed" (AndroidLinuxShellStdinEofTests
        // proves the same contract independently). Method name kept stable
        // for case identity; the assertion now covers payload + separate EOF.
        let root = try! ShellTestRoot.make()
        let (backend, transport, eof) = makeBackendWithExplicitEofAck()
        transport.pollScript = { session, cursor, nth in
            if nth == 1 { return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "") }
            return FakeLinuxShellTransport.page(session: session, cursor: cursor, text: "",
                                                state: .terminated, released: true, exit: 0)
        }
        let outcome = await backend.run(runRequest(root: root, stdin: "feed me\n"), cancellation: nil)
        guard case .exited = outcome else { return XCTFail("expected exited, got \(outcome)") }
        XCTAssertEqual(eof.operations, [.payload(Data("feed me\n".utf8)), .eofAcknowledged],
                       "payload page first, then exactly one separate empty EOF page — no invented EOT byte")
        XCTAssertEqual(eof.eofPageCount, 1, "exactly one EOF command operation")
        XCTAssertEqual(transport.written.map(\.bytes).reduce(Data(), +), Data("feed me\n".utf8),
                       "the engine records data pages only; EOF is a separate zero-byte command")
    }

    func testTransportFailureSurfacesFailedWithoutAssumingAnything() async {
        let root = try! ShellTestRoot.make()
        let (backend, transport) = makeBackend()
        transport.startError = LinuxShellTransportError.notBound
        let outcome = await backend.run(runRequest(root: root), cancellation: nil)
        guard case .failed(let message) = outcome else { return XCTFail("expected failed, got \(outcome)") }
        XCTAssertTrue(message.contains("not bound"))
        let busy = await backend.isEngineSlotBusy()
        XCTAssertFalse(busy, "a refused start must not keep the gate")
    }
}

/// Lock-guarded one-shot marker for the post-cancel poll flip (test-only,
/// region-isolation-safe: the transport script captures THIS, not the
/// transport instance).
private final class PollFlipCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0
    func nextIsFirst() -> Bool {
        lock.lock(); defer { lock.unlock() }
        seen += 1
        return seen == 1
    }
}

/// Forwarding fake host for the CURRENT explicit-EOF protocol (private
/// postimage, job-cfeb544233f74be2, G05-R3 native-qualification90).
///
/// Why this exists: `FakeLinuxShellTransport.shellInput` predates the additive
/// `stdinEof` reply field, so it never acknowledges the one-shot EOF command
/// page. `AndroidLinuxShellBackend.sendStdinEof` honestly treats a reply with
/// no `stdinEof` state as UNCONFIRMED and composes a stdinFailureNote — which
/// is the correct production behaviour (never invent a delivery success). Two
/// pre-EOF fixtures therefore failed on the frozen tree for reasons unrelated
/// to the terminal batch: the merged-output fixture saw the note in stderr,
/// and the one-shot stdin fixture still expected an invented in-band 0x04 EOT
/// byte that the current protocol never sends.
///
/// This transport behaves exactly like the wrapped fake for every other call.
/// A zero-byte `shell.input` page (the EOF command) is answered with the
/// genuine engine acknowledgment `stdinEof == "closed"` and recorded as its
/// own ordered operation; payload pages forward unchanged. Nothing here
/// widens a gate, skips a note or rewrites terminal evidence.
private final class ExplicitEofAckShellTransport: LinuxShellTransport, @unchecked Sendable {
    enum Operation: Equatable {
        case payload(Data)
        case eofAcknowledged
    }

    let inner: FakeLinuxShellTransport
    private let lock = NSLock()
    private var _operations: [Operation] = []

    init(_ inner: FakeLinuxShellTransport) { self.inner = inner }

    /// Sync helper: NSLock is unavailable directly from async contexts.
    private func record(_ operation: Operation) {
        lock.lock(); defer { lock.unlock() }
        _operations.append(operation)
    }

    var operations: [Operation] {
        lock.lock(); defer { lock.unlock() }
        return _operations
    }
    var eofPageCount: Int { operations.filter { $0 == .eofAcknowledged }.count }
    var payloadBytes: Data {
        operations.reduce(Data()) { acc, op in
            if case .payload(let d) = op { return acc + d }
            return acc
        }
    }

    func shellStart(_ request: LinuxShellStartRequest) async throws -> LinuxShellStartReply {
        try await inner.shellStart(request)
    }
    func shellPoll(_ request: LinuxShellPollRequest) async throws -> LinuxShellPollReply {
        try await inner.shellPoll(request)
    }
    func shellResize(_ request: LinuxShellResizeRequest) async throws -> LinuxShellResizeReply {
        try await inner.shellResize(request)
    }
    func shellCancel(_ request: LinuxShellCancelRequest) async throws -> LinuxShellCancelReply {
        try await inner.shellCancel(request)
    }
    func shellInput(_ request: LinuxShellInputRequest) async throws -> LinuxShellInputReply {
        if request.bytes.isEmpty {
            // The EOF command page: exactly the engine's explicit close
            // acknowledgment, never bundled with data acceptance. NSLock is
            // unavailable from async contexts, so record through a sync helper.
            record(.eofAcknowledged)
            return LinuxShellInputReply(acceptedBytes: 0, stdinEof: "closed")
        }
        record(.payload(request.bytes))
        return try await inner.shellInput(request)
    }
}
