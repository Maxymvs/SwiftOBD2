//
//  OBDService+OEM.swift
//  SwiftOBD2
//
//  The public entry point for manufacturer live data. The only way in is a typed
//  `OEMReadBatch` built from catalog definitions; there is no raw request here.
//

import Foundation

/// Transport-level reasons a batch can't run.
enum OEMTransportError: Error, Equatable {
    /// The transport can't hold its command channel for a whole batch.
    case unsupportedTransport
    /// The batch's deadline passed while waiting for the command channel. Nothing was sent.
    case deadlineExpired
}

/// Positive qualification binds the actual vehicle link, adapter and connection epoch, and
/// exact selected protocol. It cannot be applied after disconnect or to another setup.
struct OEMQualifiedSession: Equatable, Sendable {
    let target: OEMTarget
    let vehicleLinkID: UUID
    let adapterConnection: OBDAdapterConnectionSnapshot
    let obdProtocol: PROTOCOL

    init?(_ connection: OBDService.ManufacturerDataConnection, target: OEMTarget) {
        let stamp = connection.adapterConnection
        guard let peripheralID = stamp.peripheralID, connection.link.adapterID == peripheralID,
              stamp.epoch != nil, let obdProtocol = connection.obdProtocol,
              target.requiresQualification, target.supportsProtocol(obdProtocol) else { return nil }
        self.target = target
        self.vehicleLinkID = connection.link.id
        self.adapterConnection = stamp
        self.obdProtocol = obdProtocol
    }
}

typealias OEMSessionQualifier = @Sendable (OEMQualifiedSession) -> OEMSessionQualification?

struct OEMSessionQualification: Sendable {
    let session: OEMQualifiedSession

    /// The live rule is deliberately empty until a measured adapter/firmware record is
    /// available. Identity banners and generic 29-bit OBD operation are insufficient.
    /// Tests can inject a positive record through the internal service initializer.
    static let measured: OEMSessionQualifier = { _ in nil }
}

extension OBDService {
    /// Whether this exact vehicle link has a measured 29-bit manufacturer-read qualification.
    /// This is a snapshot of the current setup and transport epoch. It sends no commands and
    /// takes no command channel. A batch checks the qualification again once it holds the channel.
    @MainActor
    public func isManufacturer29BitQualified(on link: OBDVehicleLink) -> Bool {
        isManufacturerQualified(for: OEMRequestPolicy.honda29Bit, on: link)
    }

    /// Whether this exact current link has a measured BMW extended Service 22 qualification.
    /// This preflight sends no commands. The batch repeats it under the exclusive channel.
    @MainActor
    public func isManufacturerBMWExtendedQualified(on link: OBDVehicleLink) -> Bool {
        isManufacturerQualified(for: .qualifiedBMWExtended, on: link)
    }

    @MainActor
    private func isManufacturerQualified(for target: OEMTarget, on link: OBDVehicleLink) -> Bool {
        guard connectionState == .connectedToVehicle, let connection = manufacturerDataConnection,
              connection.dialect == .classic, connection.link == link, qualifiedSession(for: target, on: connection) != nil else { return false }
        return vehicleLink == link
    }

    private func qualifiedSession(for target: OEMTarget, on connection: ManufacturerDataConnection) -> OEMQualifiedSession? {
        guard let session = OEMQualifiedSession(connection, target: target),
              let peripheralID = session.adapterConnection.peripheralID,
              !OEMAddressingGate.shared.isUnresolved(peripheralID),
              qualifyOEMSession(session)?.session == session else { return nil }
        return session
    }

    /// Whether the adapter with this Bluetooth peripheral id is unresolved **right now**: a
    /// manufacturer batch left its addressing unverified and no verified recovery (reset,
    /// re-initialization, functional probe) has completed on it since. The transport refuses
    /// vehicle requests to it while this is true.
    ///
    /// A batch result that says "unresolved" describes the moment the batch ended. Ask this
    /// before acting on such a result later: the adapter may have recovered in between.
    public func isManufacturerAddressingUnresolved(adapterID: UUID) -> Bool {
        OEMAddressingGate.shared.isUnresolved(adapterID)
    }

    /// Reads up to four manufacturer identifiers from one module, under one exclusive
    /// acquisition of the adapter: configure, read, restore functional addressing, verify.
    ///
    /// Never throws. Every read gets a typed outcome; `failure` says why a batch stopped early or
    /// never started; `adapterState == .unresolved` means the adapter needs a verified recovery
    /// before vehicle requests work again (the transport refuses them until then).
    ///
    /// The batch's budget is one absolute deadline that starts here: waiting for the adapter,
    /// setup, every write and every answer all spend it. Cancelling the calling task stops the
    /// reads; only the restore is shielded.
    ///
    /// - Parameter admission: Asked once the adapter is held and again before every read. Return
    ///   `false` when the caller no longer owns this work (its request ended, the link or the car
    ///   changed, the module is no longer served); the batch then stops and restores.
    ///   A qualified BMW batch also checks before returning readings.
    public func readManufacturerData(
        _ batch: OEMReadBatch,
        admission: OEMBatchAdmission? = nil
    ) async -> OEMBatchResult {
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + batch.budget
        func notStarted(_ failure: OEMBatchFailure, state: OEMAdapterState = .functional) -> OEMBatchResult {
            let reason: OEMSkipReason
            switch failure {
            case .cancelled: reason = .cancelled
            case .linkLost: reason = .linkLost
            default: reason = .batchNotStarted
            }
            return OEMBatchResult(
                reads: batch.commands.map { OEMReadResult(commandID: $0.id, outcome: .notAttempted(reason)) },
                adapterState: state,
                failure: failure,
                elapsed: ProcessInfo.processInfo.systemUptime - started
            )
        }

        guard connectionState == .connectedToVehicle,
              let connection = manufacturerDataConnection else { return notStarted(.notConnected) }
        let target = batch.module.target
        // A batch ends by proving the adapter restored with `0100`, which a J1979-2 car doesn't answer.
        guard connection.dialect == .classic, target.supportsProtocol(connection.obdProtocol) else {
            return notStarted(.unsupportedProtocol)
        }
        // The batch was validated when it was built; check again at the point of sending.
        do {
            try OEMRequestPolicy.validate(target: target, commands: batch.commands)
        } catch let violation as OEMPolicyViolation {
            return notStarted(.policy(violation))
        } catch {
            return notStarted(.policy(.targetNotAllowed))
        }
        if Task.isCancelled { return notStarted(.cancelled) }

        let executor = OEMBatchExecutor(batch: batch)
        do {
            return try await connection.transport.withExclusiveCommandChannel(deadline: deadline) { channel in
                let verifiedProtocol: PROTOCOL?
                if target.requiresQualification {
                    try connection.authorization.check()
                    guard self.vehicleLink == connection.link else { return notStarted(.linkLost) }
                    guard let session = self.qualifiedSession(for: target, on: connection) else {
                        return notStarted(.unsupportedTransport)
                    }
                    channel.requireWholePrompts()
                    verifiedProtocol = session.obdProtocol
                } else {
                    verifiedProtocol = nil
                }
                return await executor.run(
                    on: channel, deadline: deadline, admission: admission,
                    isLinkCurrent: { self.vehicleLink == connection.link },
                    requiredProtocol: verifiedProtocol,
                    authorization: target.requiresQualification ? connection.authorization : nil
                )
            }
        } catch OEMTransportError.unsupportedTransport {
            return notStarted(.unsupportedTransport)
        } catch OEMTransportError.deadlineExpired {
            return notStarted(.deadlineExpired)
        } catch OEMAddressingGateError.addressingUnresolved {
            return notStarted(.adapterUnresolved, state: .unresolved)
        } catch is CancellationError {
            return notStarted(.cancelled)
        } catch {
            return notStarted(.linkLost)
        }
    }
}
