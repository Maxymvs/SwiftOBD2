//
//  OEMCatalog.swift
//  SwiftOBD2
//
//  The manufacturer (OEM) live-data catalog: which modules a vehicle has, which read requests
//  each module answers, and how every signal in a reply is decoded. The catalog is
//  adapted from OBDb (CC BY-SA 4.0) by the catalog pipeline; this side only loads it, strictly.
//
//  Instances come only from `OEMCatalog(data:)`, so every value the transport ever sees went
//  through the loader's checks. The memberwise initializers stay internal for tests.
//

import Foundation

/// A loaded manufacturer live-data catalog.
public struct OEMCatalog: Sendable {
    public let formatVersion: Int
    public let license: String
    public let licenseURL: String
    public let attribution: String
    public let changes: String
    public let vehicles: [OEMCatalogVehicle]
    /// Commands the loader refused, with the reason. Never sent, never decoded.
    public let rejectedCommands: [OEMCatalogRejection]

    /// The vehicle with `id`, if the catalog has it.
    public func vehicle(id: String) -> OEMCatalogVehicle? {
        vehicles.first { $0.id == id }
    }
}

/// One vehicle (make, model, model year) and the modules and commands it supports.
public struct OEMCatalogVehicle: Sendable, Equatable {
    public let id: String
    public let make: String
    public let model: String
    public let modelYear: Int
    public let source: OEMCatalogSource
    public let modules: [OEMCatalogModule]
    public let commands: [OEMCatalogCommand]

    public func module(id: String) -> OEMCatalogModule? {
        modules.first { $0.id == id }
    }

    public func commands(inModule moduleID: String) -> [OEMCatalogCommand] {
        commands.filter { $0.moduleID == moduleID }
    }
}

/// Where a vehicle's definitions came from upstream, for attribution and audit.
public struct OEMCatalogSource: Sendable, Equatable {
    public let repository: String
    public let commit: String
    public let url: String
    public let signalset: String
    public let support: String
}

/// A diagnostic module and how the adapter reaches it.
public struct OEMCatalogModule: Sendable, Equatable {
    public let id: String
    public let name: String
    /// Whether the app reads this module without the user asking for it.
    public let servedByDefault: Bool
    /// A known limitation worth telling the user (e.g. catalog names that don't fit the car).
    public let caveat: String?
    public let target: OEMTarget
}

/// How a module is addressed on a classic CAN bus.
public enum OEMTarget: Hashable, Sendable {
    /// Physical 11-bit addressing: requests on `request`, replies on `response` (e.g. 7E0 → 7E8).
    case standard11Bit(request: UInt16, response: UInt16)
    /// Normal fixed 29-bit physical addressing, with no extra address byte in the data.
    case standard29Bit(request: UInt32, response: UInt32)
    /// BMW ISO-TP extended addressing: requests on 6F1 with the module address as the first data
    /// byte; replies on `0x600 | address` with F1 as the first data byte.
    case bmwExtended(address: UInt8)
    /// Downloaded BMW engine reads on 6F1/12 → 612/F1, with a measured current-link qualification.
    case qualifiedBMWExtended

    /// The CAN id the module answers on.
    var responseID: UInt32 {
        switch self {
        case let .standard11Bit(_, response): return UInt32(response)
        case let .standard29Bit(_, response): return response
        case let .bmwExtended(address): return 0x600 | UInt32(address)
        case .qualifiedBMWExtended: return 0x600 | UInt32(Self.bmwEngineAddress)
        }
    }

    var is29Bit: Bool {
        if case .standard29Bit = self { return true }
        return false
    }

    var requiresQualification: Bool { is29Bit || self == .qualifiedBMWExtended }

    func supportsProtocol(_ value: PROTOCOL?) -> Bool {
        is29Bit ? (value == .protocol7 || value == .protocol9) : (value == .protocol6 || value == .protocol8)
    }

    /// The extended-address byte every reply frame starts with, when the target uses one.
    var replyExtendedAddress: UInt8? {
        switch self {
        case .standard11Bit, .standard29Bit: return nil
        case .bmwExtended, .qualifiedBMWExtended: return Self.bmwTesterAddress
        }
    }

    /// BMW's tester (diagnostic tool) address: requests go out on 0x600 | F1.
    static let bmwTesterAddress: UInt8 = 0xF1
    static let bmwEngineAddress: UInt8 = 0x12
}

/// How much evidence backs a command.
public enum OEMEvidence: String, Sendable, Equatable {
    /// We read it from a real car of this model.
    case captured
    /// Upstream says a real car of this model answered it; we haven't seen it ourselves.
    case catalog
}

/// One read-only manufacturer request, with its identifier width fixed by its service.
public enum OEMReadRequest: Hashable, Sendable {
    case service21(pid: UInt8)
    case service22(did: UInt16)

    /// The identifier as uppercase hex, including any leading zeros.
    public var identifierHex: String {
        switch self {
        case let .service21(pid): return String(format: "%02X", pid)
        case let .service22(did): return String(format: "%04X", did)
        }
    }

    var serviceID: UInt8 {
        switch self {
        case .service21: return 0x21
        case .service22: return 0x22
        }
    }

    var positiveEcho: [UInt8] {
        switch self {
        case let .service21(pid): return [serviceID + 0x40, pid]
        case let .service22(did): return [serviceID + 0x40, UInt8(did >> 8), UInt8(did & 0xFF)]
        }
    }
}

/// One read on one module, and the signals packed in its reply.
public struct OEMCatalogCommand: Sendable, Equatable {
    public let id: String
    public let moduleID: String
    public let request: OEMReadRequest
    /// Numeric identifier retained for existing callers. Use `request` to distinguish PID and DID.
    public var dataIdentifier: UInt16 {
        switch request {
        case let .service21(pid): return UInt16(pid)
        case let .service22(did): return did
        }
    }
    /// Upstream's suggested poll period, in seconds.
    public let frequency: Double
    /// Upstream's `fcm1`: the reply may need explicit flow control.
    public let usesFlowControl: Bool
    public let evidence: OEMEvidence
    /// Payload byte counts after the service and identifier echo. Legacy 11-bit service 22
    /// definitions may leave this empty when the exact length is unknown.
    public let replyLengths: [Int]
    public let signals: [OEMCatalogSignal]
}

/// One value inside a command's reply.
public struct OEMCatalogSignal: Sendable, Equatable {
    public let id: String
    public let name: String
    public let path: String
    public let description: String?
    public let suggestedMetric: String?
    public let format: OEMSignalFormat
}

/// OBDb's `fmt` object: where a signal's bits are and how to scale them.
public struct OEMSignalFormat: Sendable, Equatable {
    /// `bix`: first bit, counted MSB-first from the start of the payload.
    public let bitOffset: Int
    /// `len`: number of bits, 1...64.
    public let bitLength: Int
    /// `blsb`: the value's bytes are little-endian (only applied when `bitLength > 8`).
    public let isLittleEndian: Bool
    /// `sign`: two's complement.
    public let isSigned: Bool
    public let multiplier: Double
    public let divisor: Double
    public let offset: Double
    public let minimum: Double
    public let maximum: Double
    public let unit: String
    /// `nullmin` / `nullmax`: values at or past these mean "no value".
    public let nullMinimum: Double?
    public let nullMaximum: Double?
    /// `map`: raw value → named state. When present the signal is an enumeration.
    public let enumeration: [UInt64: OEMEnumerationValue]?
}

/// A named state of an enumerated signal.
public struct OEMEnumerationValue: Sendable, Equatable {
    public let value: String
    public let description: String?
}

/// A command the loader refused.
public struct OEMCatalogRejection: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case unknownCommandKey(String)
        case unknownSignalKey(String)
        case unknownFormatKey(String)
        /// A required field is missing or has the wrong type or value.
        case invalidField(String)
        case invalidDataIdentifier
        case deniedDataIdentifier
        case invalidBitLayout
        case zeroDivisor
        case unknownModule
        case noSignals
        case missingMaximum
        case missingUnit
        case duplicateCommand
        case duplicateSignal
    }

    public let vehicleID: String
    public let commandID: String
    public let reason: Reason
}

/// Why the catalog as a whole couldn't be loaded.
public enum OEMCatalogError: Error, Equatable {
    case notJSONObject
    case unsupportedFormatVersion
    /// A top-level, vehicle, source, module or target field is missing, mistyped or unknown.
    case malformed(String)
}
