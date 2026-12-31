import XCTest
@testable import SwiftOBD2

/// What a classic car is sent while connecting, through the production exchange and processor.
/// The expected lists were recorded from the library before J1979-2 support (19643b7): asking a car
/// about J1979-2 must never come before, or take anything from, a classic connection that works.
final class ClassicConnectionUnchangedTests: XCTestCase {
    /// VIN and supported data, the same once the protocol is known.
    private static let rest = ["0902", "0100", "0120", "0140", "0600", "0620", "0640", "0660", "0680", "06A0", "0900"]

    private func assertConnects(
        _ respond: @escaping (String) -> String?, preferred: PROTOCOL? = .protocol6,
        as found: PROTOCOL, sending expected: [String], line: UInt = #line
    ) async throws {
        let comm = RecoveryWireComm(gate: OEMAddressingGate(), adapter: UUID())
        comm.wire.respond = respond
        let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: preferred)
        XCTAssertEqual(info.obdProtocol, found, line: line)
        XCTAssertEqual(comm.wire.written, expected, line: line)
    }

    /// The same classic writes and the same error; anything after them only asks about J1979-2.
    private func assertFails(
        _ respond: @escaping (String) -> String?, with expectedError: String, sending expected: [String], line: UInt = #line
    ) async {
        let comm = RecoveryWireComm(gate: OEMAddressingGate(), adapter: UUID())
        comm.wire.respond = respond
        do {
            _ = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
            XCTFail("Unexpected success", line: line)
        } catch {
            XCTAssertEqual(String(describing: error), expectedError, line: line)
        }
        XCTAssertEqual(Array(comm.wire.written.prefix(expected.count)), expected, line: line)
        let extra = Set(comm.wire.written.dropFirst(expected.count))
        XCTAssertTrue(extra.isSubset(of: ["ATDPN", "ATSP6", "ATSP7", "22F810", "ATRV"]), "\(extra)", line: line)
    }

    /// Answers `0100` with `failures` first. Service 22 stays without any reply, not even a prompt.
    private func car(failures: [String], then reply: String, number: String) -> (String) -> String? {
        var left = failures
        return { command in
            if command.hasPrefix("22") { return nil }
            switch command {
            case "ATSP0": return "OK\r>"
            case "ATDPN": return "\(number)\r>"
            case "ATRV": return "?\r>"
            case "0100": return (left.isEmpty ? reply : left.removeFirst()) + "\r>"
            default: return "NO DATA\r>"
            }
        }
    }

    func testCarThatAnswersAtOnce() async throws {
        try await assertConnects(
            car(failures: [], then: "7E8064100BE3FA812", number: "A6"), as: .protocol6, sending: ["0100"] + Self.rest)
    }

    func testCarFoundByTheAutomaticSearch() async throws {
        try await assertConnects(
            car(failures: ["UNABLE TO CONNECT"], then: "7E8064100BE3FA812", number: "06"), as: .protocol6, sending: ["0100", "ATSP0", "0100", "ATDPN", "0100"] + Self.rest)
        try await assertConnects(
            car(failures: ["NO DATA", "NO DATA", "NO DATA"], then: "18DAF110064100BE3FA812", number: "A7"), as: .protocol7, sending: ["0100", "0100", "0100", "ATSP0", "0100", "ATDPN", "0100"] + Self.rest)
    }

    func testCarOnAnOlderBus() async throws {
        try await assertConnects(
            car(failures: ["BUS INIT: ERROR"], then: "486B104100BE3FA812C1", number: "A3"), as: .protocol3, sending: ["0100", "ATSP0", "0100", "ATDPN", "0100"] + Self.rest)
    }

    func testIgnitionOff() async {
        await assertFails(car(failures: [], then: "NO DATA", number: "A0"), with: "Error: No Data", sending: ["0100", "0100", "0100", "ATSP0", "0100"])
    }

    func testCarThatRefusesModeOne() async {
        await assertFails(car(failures: [], then: "7E8037F0111", number: "A6"), with: "unsupportedDiagnosticDialect", sending: ["0100"])
    }

    /// The cars in the garage are known to be classic: a failed connection sends exactly what it
    /// did before J1979-2 support, and ends with the same error.
    func testKnownClassicCarIsNeverAskedAboutJ1979Dash2() async {
        let refused = car(failures: [], then: "7E8037F0111", number: "A6")
        let silent = car(failures: [], then: "NO DATA", number: "A0")
        for (respond, expected, sent) in [
            (refused, "unsupportedDiagnosticDialect", ["0100"]),
            (silent, "Error: No Data", ["0100", "0100", "0100", "ATSP0", "0100"]),
        ] {
            let comm = RecoveryWireComm(gate: OEMAddressingGate(), adapter: UUID())
            comm.wire.respond = respond
            let sut = ELM327(comm: comm)
            do {
                _ = try await sut.setupVehicle(preferredProtocol: .protocol6, mayAskOnUDS: false)
                XCTFail("Unexpected success")
            } catch { XCTAssertEqual(String(describing: error), expected) }
            XCTAssertEqual(comm.wire.written.filter { $0 != "ATRV" }, sent)
            XCTAssertFalse(sut.isTryingOnUDS)
        }
    }

    // MARK: What is kept of a reply nobody expected

    func testRefusedReplyIsKeptUntilTheNextSetup() async throws {
        let comm = RecoveryWireComm(gate: OEMAddressingGate(), adapter: UUID())
        comm.wire.respond = car(failures: ["7E8037F0111"], then: "7E8064100BE3FA812", number: "A6")
        let sut = ELM327(comm: comm)
        _ = try? await sut.setupVehicle(preferredProtocol: .protocol6, mayAskOnUDS: false)
        XCTAssertEqual(sut.refusedProbeReply, "7E8 037F0111")
        _ = try await sut.setupVehicle(preferredProtocol: .protocol6, mayAskOnUDS: false)
        XCTAssertNil(sut.refusedProbeReply)
    }

    func testOutlineNeverHoldsAVIN() {
        func outline(_ lines: [String]) -> String { OBDReplyLogText.outline(lines, redactionHeld: false) }
        XCTAssertEqual(outline(["7E8 03 7F 01 12"]), "7E8 037F0112")
        XCTAssertEqual(outline(["18DAF110037F0112"]), "18DAF110 037F0112")
        XCTAssertEqual(outline(["SEARCHING...", "7E80641000011223344"]), "SEARCHING, 7E8 06410000…")
        for unknown in ["1FMCU0GX0AUA12345", "ABCDEFGH", "7E8", "7E80", "7E80641", "7E8F43553047583041", "48 6B 10 41 00 BE 3F"] {
            XCTAssertEqual(outline([unknown]), "other data", unknown)
        }
        XCTAssertEqual(outline(Array(repeating: "7E8037F0112", count: 6)).suffix(6), "2 more")

        // A made-up VIN, whole and as continuation lines whose first line was lost.
        let whole = ["7E8101449020131464D", "7E82143553047583041", "7E82255413132333435"]
        XCTAssertEqual(outline(whole), "3 reply lines")
        XCTAssertEqual(outline(Array(whole.dropFirst())), "7E8 21…, 7E8 22…")
        // The same lines from an adapter that left the headers out.
        XCTAssertEqual(outline(["2143553047583041", "2255413132333435", "1: 43 55 30"]),
                       Array(repeating: "other data", count: 3).joined(separator: ", "))
        XCTAssertEqual(OBDReplyLogText.outline(["7E8037F0112"], redactionHeld: true), "1 reply line")
    }
}
