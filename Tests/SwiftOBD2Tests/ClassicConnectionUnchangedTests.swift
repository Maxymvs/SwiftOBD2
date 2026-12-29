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
}
