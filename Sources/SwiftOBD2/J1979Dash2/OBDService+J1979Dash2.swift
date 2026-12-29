//
//  OBDService+J1979Dash2.swift
//  SwiftOBD2
//
//  Live data and freeze frames on a J1979-2 car.
//

import Foundation

/// A raw command that isn't a read was refused on a J1979-2 car. Nothing was sent.
public struct OBDRawCommandRefusedError: Error, Sendable {}

extension OBDService {
    /// How long one live value may take after "busy" or "pending". The app polls six values one by
    /// one and treats a round of 8 seconds as a stalled adapter.
    private static let liveBudget: TimeInterval = 0.6

    /// The adapter questions the app asks raw; none changes a setting.
    private static let rawAdapterQuestions: Set<String> = ["ATI", "AT@1", "STI", "ATDPN", "ATRV"]

    /// Raw commands stay available for captures, but on a J1979-2 car only adapter questions,
    /// `0100`, one identifier of service 22 and the reads of service 19 may go out. One identifier,
    /// because the log only recognizes a VIN reply it can match to its own request.
    func checkRawCommandOnUDS(_ message: String) throws {
        guard elm327.dialect == .onUDS else { return }
        let compact = message.uppercased().filter { $0 != " " }
        let isHex = compact.utf8.allSatisfy { (0x30 ... 0x39).contains($0) || (0x41 ... 0x46).contains($0) }
        let isRead = isHex && (compact.hasPrefix("22") && compact.count == 6 || compact.hasPrefix("19"))
        guard isRead || compact == "0100" || Self.rawAdapterQuestions.contains(compact) else {
            throw OBDServiceError.commandFailed(command: message, error: OBDRawCommandRefusedError())
        }
    }

    /// `requestPIDs` on a J1979-2 car: one identifier per request, because the short reply of a
    /// single value survives cheap adapters and needs no guessing about where a value ends.
    ///
    /// A value nobody sent is left out, as in a classic combined reply. Only when nothing at all
    /// answered does the last no-data error escape.
    func requestPIDsOnUDS(
        _ commands: [OBDCommand], unit: MeasurementUnit, retries: Int
    ) async throws -> [OBDCommand: MeasurementResult] {
        var readings: [OBDCommand: MeasurementResult] = [:]
        var anyAnswered = false
        var lastNoData: Error?
        for command in commands {
            try Task.checkCancellation()
            guard let request = Self.onUDSRequest(for: command) else { continue }
            do {
                let value = try await valueOnUDS(of: command, request: request, retries: retries)
                anyAnswered = true
                if let value, case let .success(result) = Self.decodeOnUDS(value, command: command, unit: unit) {
                    readings[command] = result.measurementResult
                }
            } catch {
                guard Self.isNoData(error) else { throw error }
                lastNoData = error
            }
        }
        if !anyAnswered, let lastNoData { throw lastNoData }
        return readings
    }

    /// `sendCommand(_:)` on a J1979-2 car. Only current data has a J1979-2 form here; every other
    /// classic service is answered with "no data" and nothing is sent.
    func sendCommandOnUDS(_ command: OBDCommand) async throws -> Result<DecodeResult, DecodeError> {
        guard let request = Self.onUDSRequest(for: command),
              let value = try await valueOnUDS(of: command, request: request, retries: 3)
        else { return .failure(.noData) }
        return Self.decodeOnUDS(value, command: command, unit: .metric)
    }

    private static func onUDSRequest(for command: OBDCommand) -> J1979Dash2Request? {
        guard let pid = command.mode01PID, !OBDCommand.notMirroredOnUDS.contains(pid) else { return nil }
        return .currentData(pid: pid)
    }

    private func valueOnUDS(of command: OBDCommand, request: J1979Dash2Request, retries: Int) async throws -> [UInt8]? {
        let read: J1979Dash2Reply.Read
        do {
            read = try await elm327.readOnUDS(request, retries: retries, budget: Self.liveBudget)
        } catch {
            throw OBDServiceError.commandFailed(command: request.wire, error: error)
        }
        if read == .silent { throw OBDServiceError.commandFailed(command: request.wire, error: BLEManagerError.noData) }
        return J1979Dash2Reply.value(read, lengths: OBDCommand.mode01ValueLengths(command))
    }

    /// The Mode 01 decoders take the PID followed by its value.
    private static func decodeOnUDS(
        _ value: [UInt8], command: OBDCommand, unit: MeasurementUnit
    ) -> Result<DecodeResult, DecodeError> {
        let width = command.properties.bytes - 1
        return command.properties.decode(data: Data([command.mode01PID ?? 0] + value.prefix(width)), unit: unit)
    }

    private static func isNoData(_ error: Error) -> Bool {
        guard case let OBDServiceError.commandFailed(_, underlying) = error else { return false }
        switch underlying {
        case BLEManagerError.noData, CommunicationError.noData: return true
        default: return false
        }
    }

    // MARK: Freeze frames

    /// Reads one freeze frame of one code on a J1979-2 car.
    ///
    /// - Parameters:
    ///   - code: The five-character code, e.g. "P0420".
    ///   - failureType: The failure type the scan reported with it.
    ///   - address: The module that reported the code. Other modules' answers are ignored.
    /// - Throws: Transport errors other than silence, and `CancellationError`.
    public func readFreezeFrameOnUDS(
        code: String, failureType: UInt8, address: ECUAddress, record: J1979Dash2FreezeFrameRecord
    ) async throws -> J1979Dash2FreezeFrameRead {
        guard elm327.dialect == .onUDS, let code = J1979Dash2Code(code: code, failureType: failureType) else {
            return .unreadable
        }
        switch try await elm327.readOnUDS(.freezeFrame(code, record)) {
        case .silent: return .noResponse
        case .unusable: return .unreadable
        case let .answered(answers):
            switch answers.first(where: { $0.address == address })?.answer {
            case nil: return .noResponse
            case .malformed?: return .unreadable
            case let .negative(code)?: return .refused(code)
            case let .positive(bytes)?: return J1979Dash2FreezeFrame.decode(bytes, record: record)
            }
        }
    }
}
