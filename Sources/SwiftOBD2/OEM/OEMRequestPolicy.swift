//
//  OEMRequestPolicy.swift
//  SwiftOBD2
//
//  The read-only allowlist for manufacturer requests, and the typed batch it is applied to.
//
//  Default deny over the complete typed request: service `21` reads one local identifier on
//  standard physical CAN, and service `22` reads one data identifier on the supported targets.
//

import Foundation

public enum OEMRequestPolicy {
    public static let maximumReadsPerBatch = 4
    /// Hard budget for one batch's configuration and reads. Restoring the adapter afterwards is
    /// outside it (see `OEMBatchExecutor`).
    public static let maximumBudget: TimeInterval = 2.0

    /// Standard physical engine (7E0 → 7E8) and controller (7E1 → 7E9) targets.
    public static let allowedService21Targets: Set<OEMTarget> = [
        .standard11Bit(request: 0x7E0, response: 0x7E8),
        .standard11Bit(request: 0x7E1, response: 0x7E9),
    ]

    /// Normal fixed physical engine addressing for the Honda and Acura catalog.
    static let honda29Bit = OEMTarget.standard29Bit(request: 0x18DA10F1, response: 0x18DAF110)

    /// Service 22 adds the supported BMW and 29-bit engine targets.
    public static let allowedTargets: Set<OEMTarget> = allowedService21Targets.union([
        .bmwExtended(address: 0x12),
        .bmwExtended(address: 0x18),
        honda29Bit,
        .qualifiedBMWExtended,
    ])

    /// Identifiers never read through this path. F190 and F802 (J1979-2) are the VIN, which is personal data and is
    /// read (once, functionally) by connection setup instead.
    public static let deniedDataIdentifiers: Set<UInt16> = [0xF190, 0xF802]

    /// Throws unless every request in the batch is allowed. Order of checks: shape, target,
    /// identifiers.
    static func validate(target: OEMTarget, dataIdentifiers: [UInt16]) throws {
        try validate(target: target, requests: dataIdentifiers.map { .service22(did: $0) })
    }

    static func validate(target: OEMTarget, requests: [OEMReadRequest]) throws {
        guard !requests.isEmpty else { throw OEMPolicyViolation.emptyBatch }
        guard requests.count <= maximumReadsPerBatch else { throw OEMPolicyViolation.tooManyReads }
        guard Set(requests).count == requests.count else { throw OEMPolicyViolation.duplicateCommand }
        guard requests.allSatisfy({ allowsTarget(target, for: $0) }) else { throw OEMPolicyViolation.targetNotAllowed }
        for case let .service22(did) in requests where deniedDataIdentifiers.contains(did) {
            throw OEMPolicyViolation.identifierDenied(did)
        }
        if target == .qualifiedBMWExtended {
            for case let .service22(did) in requests where bmwEngineReads[did] == nil {
                throw OEMPolicyViolation.identifierDenied(did)
            }
        }
    }

    static func allowsTarget(_ target: OEMTarget, for request: OEMReadRequest) -> Bool {
        switch request {
        case .service21: return allowedService21Targets.contains(target)
        case .service22: return allowedTargets.contains(target)
        }
    }

    // Exact MY2024 M2 engine evidence. Keep only the one selected numeric field per reply.
    private struct BMWEngineRead {
        let signalID: String
        let byteCount: Int
        let bitOffset: Int
    }

    private static let bmwEngineReads: [UInt16: BMWEngineRead] = [
        0x4300: .init(signalID: "M2_ET", byteCount: 2, bitOffset: 0),
        0x4AB1: .init(signalID: "M2_VSS2", byteCount: 2, bitOffset: 0),
        0x4C5B: .init(signalID: "M2_EGT_CALC", byteCount: 56, bitOffset: 16),
        0x57C3: .init(signalID: "M2_OIL_TEMP_ALT", byteCount: 2, bitOffset: 0),
        0x586F: .init(signalID: "M2_EOP", byteCount: 2, bitOffset: 0),
    ]

    static func validateBMWEngineRead(_ command: OEMCatalogCommand) throws {
        guard case let .service22(did) = command.request, let read = bmwEngineReads[did] else {
            throw OEMPolicyViolation.targetNotAllowed
        }
        guard command.usesFlowControl else { throw OEMPolicyViolation.unsupportedFlowControl }
        guard command.replyLengths == [read.byteCount] else { throw OEMPolicyViolation.missingReplyLengthEvidence }
        let sourceID = "6F1.612.22" + command.request.identifierHex + "|e=12,fc=1" + (did == 0x4300 ? ",f=2019-" : "")
        guard command.id == sourceID, command.evidence == .catalog, command.moduleID == "engine",
              command.signals.count == 1,
              let signal = command.signals.first, signal.id == read.signalID,
              signal.format.bitOffset == read.bitOffset, signal.format.bitLength == 16,
              !signal.format.isLittleEndian, !signal.format.isSigned, signal.format.enumeration == nil else {
            throw OEMPolicyViolation.commandNotInVehicle
        }
    }

    static func has29BitReplyEvidence(_ lengths: [Int]) -> Bool {
        // Classic ISO-TP's 12-bit length includes the three-byte positive service/DID echo.
        !lengths.isEmpty && lengths.allSatisfy { (1...4092).contains($0) }
    }

    static func validate(target: OEMTarget, commands: [OEMCatalogCommand]) throws {
        try validate(target: target, requests: commands.map(\.request))
        if target.is29Bit {
            guard commands.allSatisfy({ !$0.usesFlowControl }) else { throw OEMPolicyViolation.unsupportedFlowControl }
            guard commands.allSatisfy({ has29BitReplyEvidence($0.replyLengths) }) else {
                throw OEMPolicyViolation.missingReplyLengthEvidence
            }
        } else if target == .qualifiedBMWExtended {
            for command in commands {
                try validateBMWEngineRead(command)
            }
        }
    }

    /// The wire form of one read. This and the `0100` verification constant are the only places
    /// the OEM path produces a vehicle request.
    static func wireRequest(for request: OEMReadRequest) -> String {
        String(format: "%02X", request.serviceID) + request.identifierHex
    }

    static func wireRequest(for dataIdentifier: UInt16) -> String {
        wireRequest(for: .service22(did: dataIdentifier))
    }
}

public enum OEMPolicyViolation: Error, Equatable, Sendable {
    case emptyBatch
    case tooManyReads
    case duplicateCommand
    case mixedModules
    case commandNotInVehicle
    case targetNotAllowed
    case identifierDenied(UInt16)
    case unsupportedFlowControl
    case missingReplyLengthEvidence
}

/// Up to four reads from one module of one catalog vehicle, validated against the allowlist.
public struct OEMReadBatch: Sendable {
    public let vehicleID: String
    public let module: OEMCatalogModule
    public let commands: [OEMCatalogCommand]
    /// Clamped to `(0, OEMRequestPolicy.maximumBudget]`.
    public let budget: TimeInterval

    /// Commands must be 1...4, distinct, all in the same module of `vehicle`, and allowed by
    /// `OEMRequestPolicy`. Throws `OEMPolicyViolation` otherwise.
    public init(
        vehicle: OEMCatalogVehicle,
        commands: [OEMCatalogCommand],
        budget: TimeInterval = OEMRequestPolicy.maximumBudget
    ) throws {
        guard let first = commands.first else { throw OEMPolicyViolation.emptyBatch }
        guard commands.count <= OEMRequestPolicy.maximumReadsPerBatch else { throw OEMPolicyViolation.tooManyReads }
        guard Set(commands.map(\.id)).count == commands.count else { throw OEMPolicyViolation.duplicateCommand }
        guard commands.allSatisfy({ $0.moduleID == first.moduleID }) else { throw OEMPolicyViolation.mixedModules }
        // Only the vehicle's own, loader-checked definitions: a command that merely shares an id
        // with one of them isn't enough.
        guard commands.allSatisfy({ command in vehicle.commands.contains(command) }),
              let module = vehicle.module(id: first.moduleID)
        else {
            throw OEMPolicyViolation.commandNotInVehicle
        }
        try OEMRequestPolicy.validate(target: module.target, commands: commands)

        self.vehicleID = vehicle.id
        self.module = module
        self.commands = commands
        self.budget = Self.clampedBudget(budget)
    }

    static func clampedBudget(_ budget: TimeInterval) -> TimeInterval {
        // A non-positive (or NaN) budget still has to land inside (0, max]: it becomes a sliver too
        // small for any read, so the batch reports every read as out of budget without touching
        // the adapter.
        guard budget > 0 else { return 0.001 }
        return Swift.min(budget, OEMRequestPolicy.maximumBudget)
    }
}
