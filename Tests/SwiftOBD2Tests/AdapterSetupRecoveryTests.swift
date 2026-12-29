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
        XCTAssertEqual(comm.wire.written, ["ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATH1"])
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
        XCTAssertEqual(comm.wire.written, ["ATZ"])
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
            case "ATSP0", "ATSP6", "ATSP7": return "OK\r>"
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
        // Between the failed `0100` and the automatic search, the car is asked whether it speaks J1979-2.
        XCTAssertEqual(Array(comm.wire.written.prefix(9)), [
            "0100", "ATSP6", "22F810", "ATSP7", "22F810", "ATSP0", "0100", "ATDPN", "0100",
        ])
    }

    func testNegativeCANResponseDoesNotStartAnotherProtocolSearch() async throws {
        let comm = link()
        comm.wire.respond = { _ in "7E8037F0111\r>" }
        do {
            _ = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
            XCTFail("Unexpected success")
        } catch ELM327Error.unsupportedDiagnosticDialect {}
        // `ATDPN` asks the adapter only; its answer here names no protocol, so both CAN widths are tried.
        XCTAssertFalse(comm.wire.written.contains("ATSP0"))
    }
}
