import XCTest
@testable import SwiftOBD2

/// Script the Bluetooth notifications through the production exchange and processor.
final class AdapterSetupRecoveryTests: XCTestCase {
    func testDelayedRetryCannotTakeOverAnotherAttemptOrAdapter() {
        let cx = UUID()
        func allowed(_ attempt: UInt64, _ id: UUID?, _ enabled: Bool) -> Bool {
            BLEManager.shouldResumeRetry(scheduledAttempt: 2, currentAttempt: attempt, scheduledID: cx,
                                         target: id, enabled: enabled)
        }
        XCTAssertTrue(allowed(2, cx, true))
        XCTAssertFalse(allowed(3, cx, true))
        XCTAssertFalse(allowed(2, UUID(), true))
        XCTAssertFalse(allowed(2, nil, true))
        XCTAssertFalse(allowed(2, cx, false))
    }

    private func link() -> RecoveryWireComm {
        RecoveryWireComm(gate: OEMAddressingGate(), adapter: UUID())
    }

    func testDelayedResetBannerRetriesOnlyEchoAndRequiresAnAcknowledgement() async throws {
        let comm = link()
        var first = true
        comm.wire.respond = { command in
            if command == "ATZ" { return "ELM327 v1.5\r>" }
            if command == "ATE0", first {
                first = false
                return "ELM327 v1.5\r>"
            }
            return "OK\r>"
        }
        try await ELM327(comm: comm).adapterInitialization()
        XCTAssertEqual(comm.wire.written, ["ATZ", "ATE0", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"])
    }

    func testRepeatedBadReplyReportsOnlySetupMetadataAndStopsBeforeTheCar() async throws {
        let comm = link()
        comm.wire.respond = { $0 == "ATH1" ? "PRIVATE-REPLY\r>" : "OK\r>" }
        do {
            try await ELM327(comm: comm).adapterInitialization()
            XCTFail("Unexpected success")
        } catch let detail as AdapterSetupFailure {
            XCTAssertEqual(detail.command, .headers)
            XCTAssertEqual(detail.attempt, 2)
            XCTAssertEqual(detail.reason, .unexpectedReply)
            XCTAssertGreaterThanOrEqual(detail.elapsedMilliseconds, 0)
            XCTAssertFalse(detail.localizedDescription.contains("PRIVATE"))
            let report = BLECompatibilityReport(binding: nil, stage: .failed, subscription: .confirmed,
                failure: .adapterConfigurationRejected, setupFailure: detail)
            let encoded = try JSONEncoder().encode(report)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("PRIVATE"))
            XCTAssertEqual(try JSONDecoder().decode(BLECompatibilityReport.self, from: encoded), report)
            XCTAssertEqual(BLEManager.compatibilityReportAfterDisconnect(report), report)
        }
        // The forced reset got no banner either, so nothing more was configured.
        XCTAssertEqual(comm.wire.written, ["ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATH1", "ATZ", "ATZ"])
    }

    func testWakingAdapterGetsOneNewResetAfterStoppedPrompt() async throws {
        let comm = link()
        var first = true
        comm.wire.respond = { command in
            if first {
                first = false
                return "STOPPED\r>"
            }
            return command == "ATZ" ? "ELM327 v1.5\r>" : "OK\r>"
        }
        try await ELM327(comm: comm).adapterInitialization()
        XCTAssertEqual(comm.wire.written, ["ATZ", "ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"])
    }

    func testSilentResetDoesNotLoop() async throws {
        let comm = link()
        do {
            try await ELM327(comm: comm).adapterInitialization()
            XCTFail("Unexpected success")
        } catch let detail as AdapterSetupFailure {
            XCTAssertEqual(detail.command, .reset)
            XCTAssertEqual(detail.reason, .timeout)
            XCTAssertEqual(detail.attempt, 1)
        }
        // One forced reset, written at most twice, and nothing after it.
        XCTAssertEqual(comm.wire.written, ["ATZ", "ATZ", "ATZ"])
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    /// An adapter that keeps sending the last connection's output and answers no probe until it
    /// is reset: the phone's 2,801 ms failure of 2026-12-30, where `ATZ` was never written.
    private func setUpOnFloodedLink(
        _ comm: RecoveryWireComm, flood: String, answers: @escaping (_ command: String, _ resets: Int) -> String?
    ) async throws {
        let resets = Counter()
        comm.wire.respond = { command in
            if command == "ATZ" { resets.increment() }
            return answers(command, resets.value)
        }
        comm.wire.deliver(flood)
        let sender = Task {
            while !Task.isCancelled, resets.value == 0 {
                comm.wire.deliver(flood)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
        defer { sender.cancel() }
        try await ELM327(comm: comm).adapterInitialization()
    }

    func testLeftoverOutputCannotKeepTheResetFromBeingSent() async throws {
        for flood in ["7E8 10 14 49 02 01 11 22 33\r", "SEARCHING...", "7E8 21 44 55 66\r>"] {
            let comm = link()
            try await setUpOnFloodedLink(comm, flood: flood) { command, resets in
                guard resets > 0 else { return nil }
                return command == "ATZ" ? "ELM327 v1.4b\r>" : "OK\r>"
            }
            XCTAssertEqual(Array(comm.wire.written.suffix(7)), ["ATZ", "ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"], flood)
        }
    }

    func testForcedResetIsSentAgainWhenTheFirstOnlyInterruptedTheAdapter() async throws {
        let comm = link()
        try await setUpOnFloodedLink(comm, flood: "7E8 10 14 49 02 01 11 22 33\r") { command, resets in
            switch resets {
            case 0: return nil
            case 1: return "STOPPED\r>"
            default: return command == "ATZ" ? "ELM327 v1.4b\r>" : "OK\r>"
            }
        }
        XCTAssertEqual(Array(comm.wire.written.suffix(8)), ["ATZ", "ATZ", "ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"])
    }

    func testLeftoverRepliesAreNeverTakenForTheForcedResetsAnswer() async throws {
        let comm = link()
        comm.wire.respond = { $0 == "ATZ" ? "7E8 03 41 0D 00\r>OK\r>14.1V\r>" : nil }
        comm.wire.deliver("7E8 10 14")
        do {
            try await ELM327(comm: comm).adapterInitialization()
            XCTFail("Unexpected success")
        } catch let detail as AdapterSetupFailure {
            XCTAssertEqual(detail.command, .reset)
            XCTAssertEqual(detail.afterForcedReset, true)
            XCTAssertGreaterThan(detail.receivedBytes ?? 0, 0)
            XCTAssertTrue(detail.localizedDescription.contains("after reset"))
        }
        XCTAssertFalse(comm.wire.written.contains("ATE0"))
    }

    /// The banner arrives in its own notification right behind a leftover, before the listener
    /// is armed again.
    func testBannerRightBehindALeftoverIsNotDropped() async throws {
        for _ in 0..<20 {
            let comm = link()
            comm.exchange.processor.markStreamDirty()
            comm.wire.onWrite = { _ in
                comm.wire.deliver("OK\r>")
                comm.wire.deliver("ELM327 v1.4b\r>")
            }
            _ = try await comm.forceAdapterReset()
            XCTAssertEqual(comm.wire.written, ["ATZ"])
            XCTAssertFalse(comm.exchange.isStreamDirty)
        }
    }

    /// A leftover `STOPPED` with the banner behind it: writing again would reset the adapter
    /// a second time and drop the answer it already gave.
    func testLeftoverStoppedDoesNotCauseASecondReset() async throws {
        for gap in [UInt64(0), 300_000_000] {
            let comm = link()
            comm.exchange.processor.markStreamDirty()
            comm.wire.onWrite = { _ in
                comm.wire.deliver("STOPPED\r>")
                Task {
                    try? await Task.sleep(nanoseconds: gap)
                    comm.wire.deliver("ELM327 v1.4b\r>")
                }
            }
            _ = try await comm.forceAdapterReset()
            XCTAssertEqual(comm.wire.written, ["ATZ"])
        }
    }

    /// The adapter is replaced in the pause after the forced reset, or later in the rerun: the
    /// replacement gets nothing from this setup.
    func testRecoveryStopsWhenTheAdapterIsReplaced() async throws {
        for (replacedAfter, expected) in [(1, ["ATZ"]), (4, ["ATZ", "ATZ", "ATE0", "ATL0"])] {
            let comm = link()
            comm.adapterConnection = OBDAdapterConnectionSnapshot(attempt: 1, peripheralID: comm.adapter)
            let resets = Counter(), written = Counter()
            comm.wire.respond = { command in
                if command == "ATZ" { resets.increment() }
                guard resets.value > 0 else { return nil }
                written.increment()
                if written.value == replacedAfter {
                    comm.adapterConnection = OBDAdapterConnectionSnapshot(attempt: 2, peripheralID: UUID())
                }
                return command == "ATZ" ? "ELM327 v1.4b\r>" : "OK\r>"
            }
            comm.exchange.processor.markStreamDirty()
            do {
                try await ELM327(comm: comm).adapterInitialization()
                XCTFail("Unexpected success")
            } catch is CancellationError {}
            XCTAssertEqual(comm.wire.written.filter { $0 != "ATRV" && $0 != "ATDPN" }, expected)
        }
    }

    /// A late `ATI` banner from the last connection looks like a reset. An adapter with
    /// unresolved addressing must still answer the ordinary reset before setup goes on.
    func testStaleBannerNeverAdvancesTheAddressingGate() async throws {
        let gate = OEMAddressingGate(), adapter = UUID()
        gate.markUnresolved(adapter, requiringStrictRecovery: true)
        let comm = RecoveryWireComm(gate: gate, adapter: adapter)
        comm.exchange.processor.markStreamDirty()
        comm.wire.lateBytes = ["ELM327 v1.4b\r>"]
        _ = try await comm.forceAdapterReset()
        XCTAssertEqual(gate.phase(of: adapter), .needsReset)
        do {
            try await ELM327(comm: comm).adapterInitialization()
            XCTFail("Unexpected success")
        } catch is AdapterSetupFailure {}
        XCTAssertEqual(gate.phase(of: adapter), .needsReset)
        XCTAssertFalse(comm.wire.written.contains("ATE0"))
    }

    func testForcedResetNeverReachesAnAdapterThatReplacedThisOne() async throws {
        let comm = link()
        comm.exchange.processor.markStreamDirty()
        var replaced = false
        comm.wire.respond = { _ in replaced = true; return "STOPPED\r>" }
        let target = comm.wire.target(comm.adapter) {
            if replaced { throw BLEMessageProcessorError.staleRequestToken }
        }
        do {
            try await comm.exchange.forceReset(target: target)
            XCTFail("Unexpected success")
        } catch BLEMessageProcessorError.staleRequestToken {}
        XCTAssertEqual(comm.wire.written, ["ATZ"])
    }

    func testLostLinkIsNotAnsweredWithAForcedReset() async throws {
        let comm = link()
        comm.wire.writeError = BLEManagerError.peripheralNotConnected
        do {
            try await ELM327(comm: comm).adapterInitialization()
            XCTFail("Unexpected success")
        } catch let detail as AdapterSetupFailure {
            XCTAssertEqual(detail.reason, .disconnected)
            XCTAssertNil(detail.afterForcedReset)
        }
        XCTAssertTrue(comm.wire.written.isEmpty)
    }

    func testSetupFailureSavedByAnOlderBuildStillDecodes() throws {
        let old = #"{"command":"ATZ","reason":"Timed out","elapsedMilliseconds":2801,"attempt":1}"#
        let detail = try JSONDecoder().decode(AdapterSetupFailure.self, from: Data(old.utf8))
        XCTAssertEqual(detail.localizedDescription, "ATZ setup failed (Timed out, attempt 1, 2801 ms)")
    }

    func testCancellationDuringResetStopsAllFurtherWrites() async throws {
        let comm = link()
        comm.wire.respond = { _ in "ELM327 v1.5\r>" }
        let reset = expectation(description: "Reset written")
        comm.wire.onWrite = { if $0 == "ATZ" { reset.fulfill() } }
        let task = Task { try await ELM327(comm: comm).adapterInitialization() }
        await fulfillment(of: [reset], timeout: 2)
        task.cancel()
        do {
            try await task.value
            XCTFail("Unexpected success")
        } catch is CancellationError {}
        XCTAssertEqual(comm.wire.written, ["ATZ"])
    }

    func testPreferredFailureActuallyNegotiatesAndChecksTheResult() async throws {
        let comm = link()
        var first = true
        comm.wire.respond = { command in
            switch command {
            case "ATSP0": return "OK\r>"
            case "ATDPN": return "A7\r>"
            case "0100":
                if first {
                    first = false
                    return "UNABLE TO CONNECT\r>"
                }
                return "18DAF110064100BE3FA813\r>"
            default: return "NO DATA\r>"
            }
        }
        let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
        XCTAssertEqual(info.obdProtocol, .protocol7)
        XCTAssertEqual(Array(comm.wire.written.prefix(5)), ["0100", "ATSP0", "0100", "ATDPN", "0100"])
    }

    func testNegativeCANResponseDoesNotStartAnotherProtocolSearch() async throws {
        let comm = link()
        comm.wire.respond = { _ in "7E8037F0111\r>" }
        do {
            _ = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
            XCTFail("Unexpected success")
        } catch ELM327Error.unsupportedDiagnosticDialect {}
        // Then only the J1979-2 question: here even its protocol commands aren't acknowledged.
        XCTAssertEqual(comm.wire.written, ["0100", "ATDPN", "ATSP6", "ATSP7"])
    }
}
