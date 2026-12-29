//
//  J1979Dash2Request.swift
//  SwiftOBD2
//
//  The requests a SAE J1979-2 (OBDonUDS) car is sent. Sources for every request and reply layout
//  are in the app repo, docs/explanation/j1979-2-plan.md.
//
//  The enum is the allowlist: every case is a read, no case takes raw bytes, and nothing else in
//  the library builds a J1979-2 request. Clearing (service 14) is not here on purpose: it stays
//  off until a real car's answer has been recorded.
//

import Foundation

/// Which diagnostic language the connected car proved it speaks.
public enum OBDDialect: String, Codable, Hashable, Sendable {
    /// SAE J1979: Modes 01–0A.
    case classic
    /// SAE J1979-2 (OBDonUDS): services 22, 19 and 14. Only claimed after `62 F8 10 01`.
    case onUDS

    /// Whether codes can be cleared over this dialect.
    public var supportsClearing: Bool { self == .classic }

    /// Modules answer J1979-2 on the standard OBD response ids only.
    static func isDiagnosticResponder(_ address: ECUAddress, family: DTCProtocolFamily) -> Bool {
        switch family {
        case .can11: return (0x7E8 ... 0x7EF).contains(address.raw)
        case .can29: return address.raw >> 8 == 0x18DAF1
        case .legacy, .unsupportedAddressing: return false
        }
    }
}

/// A trouble code as J1979-2 carries it: the two bytes of the familiar five-character code and
/// the failure type byte.
struct J1979Dash2Code: Hashable, Sendable {
    let bytes: [UInt8]

    /// From a five-character code ("P0420") and its failure type.
    init?(code: String, failureType: UInt8) {
        let characters = Array(code.uppercased())
        guard characters.count == 5, let system = ["P", "C", "B", "U"].firstIndex(of: String(characters[0])),
              let value = UInt16(String(characters[1...]), radix: 16), value <= 0x3FFF else { return nil }
        let word = UInt16(system) << 14 | value
        guard word != 0 || failureType != 0 else { return nil }
        bytes = [UInt8(word >> 8), UInt8(word & 0xFF), failureType]
    }
}

/// The two freeze frames a J1979-2 module keeps per code.
public enum J1979Dash2FreezeFrameRecord: UInt8, Sendable, CaseIterable {
    /// Saved when the fault was first detected.
    case first = 0x00
    /// Updated when the fault was detected again.
    case latest = 0xF0

    /// The request for this frame of one code, for the app's capture script; nil for a code that
    /// isn't a trouble code.
    public func request(code: String, failureType: UInt8) -> String? {
        J1979Dash2Code(code: code, failureType: failureType).map { J1979Dash2Request.freezeFrame($0, self).wire }
    }
}

enum J1979Dash2Request: Hashable, Sendable {
    /// `22 F8 10`: which OBD protocol the car implements.
    case protocolIdentification
    /// `22 F4 pp`: a Mode 01 PID, or a supported-PIDs page for 00, 20, 40…
    case currentData(pid: UInt8)
    /// `22 F8 02`
    case vin
    /// `19 42` confirmed or pending, `19 55` permanent; always the emissions group.
    case codes(DTCService)
    /// `19 04`: one freeze frame of one code.
    case freezeFrame(J1979Dash2Code, J1979Dash2FreezeFrameRecord)

    /// Functional group 33: emissions-related systems.
    static let emissionsGroup: UInt8 = 0x33
    /// Severity class A, the class emissions codes are filed under.
    static let emissionsSeverity: UInt8 = 0x02

    var bytes: [UInt8] {
        switch self {
        case .protocolIdentification: return [0x22, 0xF8, 0x10]
        case let .currentData(pid): return [0x22, 0xF4, pid]
        case .vin: return [0x22, 0xF8, 0x02]
        case .codes(.stored), .codes(.pending):
            return [0x19, 0x42, Self.emissionsGroup, statusBit ?? 0, Self.emissionsSeverity]
        case .codes(.permanent): return [0x19, 0x55, Self.emissionsGroup]
        case let .freezeFrame(code, record): return [0x19, 0x04] + code.bytes + [record.rawValue]
        }
    }

    var wire: String { bytes.map { String(format: "%02X", $0) }.joined() }

    var service: UInt8 { bytes[0] }

    /// What a positive reply must start with.
    var positiveHead: [UInt8] {
        let echoed: Int
        switch self {
        case .protocolIdentification, .currentData, .vin, .codes: echoed = 2
        case .freezeFrame: echoed = 4
        }
        return [service + 0x40] + bytes[1 ... echoed]
    }

    /// The status bit a confirmed or pending read filters on.
    var statusBit: UInt8? {
        switch self {
        case .codes(.stored): return 0x08
        case .codes(.pending): return 0x04
        default: return nil
        }
    }
}

extension OBDCommand {
    /// Mode 01 numbers never read through `F4xx`: monitor status (01, 41) and the freeze-frame
    /// code (02). No public source shows a J1979-2 car using the classic layout for them.
    static let notMirroredOnUDS: Set<UInt8> = [0x01, 0x02, 0x41]

    /// The PID of a Mode 01 command; nil for every other command.
    var mode01PID: UInt8? {
        guard case .mode1 = self, let request = OBDResponseOwnership.request(properties.command) else { return nil }
        return request.pid
    }

    /// How many value bytes a Mode 01 PID may carry. Some fuel trims add a byte for a second bank.
    static func mode01ValueLengths(_ command: OBDCommand) -> Set<Int> {
        let length = command.properties.bytes - 1
        guard length > 0 else { return [] }
        return command.hasOptionalTrimByte ? [length, length + 1] : [length]
    }

    var hasOptionalTrimByte: Bool {
        switch self {
        case .mode1(.shortFuelTrim1), .mode1(.longFuelTrim1), .mode1(.shortFuelTrim2), .mode1(.longFuelTrim2),
             .mode1(.shortO2TrimB1), .mode1(.longO2TrimB1), .mode1(.shortO2TrimB2), .mode1(.longO2TrimB2):
            return true
        default:
            return false
        }
    }
}
