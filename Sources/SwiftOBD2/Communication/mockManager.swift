//
//  File.swift
//
//
//  Created by kemo konteh on 3/16/24.
//

import Foundation
import OSLog
import CoreBluetooth

enum CommandAction {
    case setHeaderOn
    case setHeaderOff
    case echoOn
    case echoOff
}

/// Which DTC picture the mock transport paints, so demo mode can exercise more than one.
///
/// The mock used to answer Mode 03 with two hardcoded codes and nothing else — demo mode always
/// *showed* codes, which masked field failures during development and left the verified-clean
/// path with no way to be seen at all.
public enum MockDTCScenario: String, Sendable, CaseIterable {
    /// The historic default: two stored codes, no pending, no permanent.
    case codes
    /// Verified clean across every service (`43 00` / `47 00` / `4A 00`).
    case clean
    /// Nothing stored, one pending code — the "other apps show a code" case.
    case pendingOnly
}

struct MockECUSettings {
    var headerOn = true
    var echo = false
    var vinNumber = ""
    /// Which DTC scenario the mock answers 03/07/0A (and the `0101` count) with.
    var dtcScenario: MockDTCScenario = .codes
    /// `.onUDS` makes a car that speaks only J1979-2 and ignores every classic request.
    var dialect: OBDDialect = .classic
}

class MOCKComm: CommProtocol {
    let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.app", category: "MOCKComm")

    @Published var connectionState: ConnectionState = .disconnected
    var connectionStatePublisher: Published<ConnectionState>.Publisher { $connectionState }
    var obdDelegate: OBDServiceDelegate?

    // Simulator services use this transport even for .bluetooth. Retain
    // the host's preferences without pretending to connect a peripheral.
    var autoReconnectEnabled = false
    var lastConnectedPeripheralUUID: UUID?

    var ecuSettings: MockECUSettings = .init()

    func sendCommand(_ command: String, retries: Int = 3) async throws -> [String] {
        logger.info("Sending command: \(command)")
        var header = ""

        if ecuSettings.dialect == .onUDS, command.isHex { return onUDSResponse(to: command) }

        let prefix = String(command.prefix(2))
        if prefix == "01" || prefix == "06" || prefix == "09" {
            var response: String = ""
            if ecuSettings.headerOn {
                header = "7E8"
            }
            for i in stride(from: 2, to: command.count, by: 2) {
                let index = command.index(command.startIndex, offsetBy: i)
                let nextIndex = command.index(command.startIndex, offsetBy: i + 2)
                let subCommand = prefix + String(command[index..<nextIndex])
                guard let value = mockResponse(forSubCommand: subCommand) else {
                    return ["No Data"]

                }
                response.append(value + " ")
            }
            guard var mode = Int(command.prefix(2)) else {
                return [""]
            }
            mode = mode + 40

            if response.count > 18 {
                let chunks = response.chunked(by: 15)

                var ff = chunks[0]

                var Totallength = 0

                let ffLength = ff.replacingOccurrences(of: " ", with: "").count / 2

                Totallength += ffLength

                var cf = Array(chunks.dropFirst())
                Totallength += cf.joined().replacingOccurrences(of: " ", with: "").count

                var lengthHex = String(format: "%02X", Totallength - 1)

                if lengthHex.count % 2 != 0 {
                    lengthHex = "0" + lengthHex
                }

                lengthHex = "10 " + lengthHex
                ff = lengthHex + " " + String(mode) + " " + ff

                var assembledFrame: [String] = [ff]
                var cfCount = 33
                for i in 0..<cf.count {
                    let length = String(format: "%02X", cfCount)
                    cfCount += 1
                    cf[i] = length + " " + cf[i]
                    assembledFrame.append(cf[i])
                }

                for i in 0..<assembledFrame.count {
                    assembledFrame[i] = header + " " + assembledFrame[i]
                    while assembledFrame[i].count < 28 {
                        assembledFrame[i].append("00 ")
                    }
                }

                if ecuSettings.echo {
                    assembledFrame.insert(" \(command)", at: 0)
                }
                return assembledFrame.map { String($0) }
            } else {
                let lengthHex = String(format: "%02X", response.count / 3)
                response = header + " " + lengthHex + " "  + String(mode) + " " + response
                while response.count < 28 {
                    response.append("00 ")
                }
                if ecuSettings.echo {
                    response = " \(command)" + response
                }
                return [response]
            }
        } else  if command.hasPrefix("AT") {
            let action = command.dropFirst(2)
            var response = {
                switch action {
                case " SH 7E0", "D", "L0", "AT1", "SP0", "SP6", "STFF", "S0":
                    return ["OK"]
                case "Z":
                    return ["ELM327 v1.5"]
                case "H1":
                    ecuSettings.headerOn = true
                    return ["OK"]
                case "H0":
                    ecuSettings.headerOn = false
                    return ["OK"]
                case "E1":
                    ecuSettings.echo = true
                    return ["OK"]
                case "E0":
                    ecuSettings.echo = false
                    return ["OK"]
                case "DPN":
                    return ["06"]
                case "RV":
                    return [String(Double.random(in: 12.0 ... 14.0))]
                default:
                    return ["NO DATA"]
                }
            }()
            if ecuSettings.echo {
                response .insert(command, at: 0)
            }
            return response

        } else if let service = DTCService.allCases.first(where: { $0.requestMode == command }) {
            // A coherent answer for every DTC service, so a `.full` scan works in demo mode
            // instead of leaving 07/0A unanswered.
            return [dtcResponse(for: service)]
        } else if command == "04" {
            // Mode 04 must answer with a verified `44`, or the (now verifying) clear throws.
            return [ecuSettings.headerOn ? "7E8 01 44" : "01 44"]
        } else {
            guard var response = OBDCommand.mockResponse(forCommand: command) else {
                return ["No Data"]
            }
            response = command + response  + "\r\n\r\n>"
            var lines = response
                    .components(separatedBy: .newlines)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            lines.removeLast()
            return lines
        }
    }

    /// The codes the current scenario reports for one service.
    private func mockCodes(for service: DTCService) -> [String] {
        switch (ecuSettings.dtcScenario, service) {
        case (.codes, .stored): return ["P0104", "U0207"]
        case (.pendingOnly, .pending): return ["P0301"]
        default: return []
        }
    }

    /// A well-formed single-frame response: `<header> <length> <mode> <count> <pairs…>`, padded
    /// beyond the ISO-TP declared length (which the DTC parser correctly ignores).
    private func dtcResponse(for service: DTCService) -> String {
        let codes = mockCodes(for: service)
        let codeBytes = codes.flatMap { String($0.suffix(4)).chunked(by: 2) }
        let mode = String(format: "%02X", service.positiveResponseByte)
        let payload = [mode, String(format: "%02X", codes.count)] + codeBytes
        obdDebug(
            "Mock \(service.requestMode) (\(ecuSettings.dtcScenario.rawValue)): \(payload.joined(separator: " "))",
            category: .communication
        )
        var response = ([ecuSettings.headerOn ? "7E8" : ""] + [String(format: "%02X", payload.count)] + payload)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        while response.count < 26 {
            response.append(" 00")
        }
        return response
    }

    /// Scenario-aware mock values. Only the `0101` status is scenario-dependent: its MIL bit and
    /// DTC count must agree with the codes the mock reports, or a clean demo scan would be
    /// contradicted by a status claiming codes (and would raise a spurious coverage-gap warning).
    private func mockResponse(forSubCommand subCommand: String) -> String? {
        guard subCommand == "0101" else { return OBDCommand.mockResponse(forCommand: subCommand) }
        let storedCount = mockCodes(for: .stored).count
        let byteA = String(format: "%02X", (storedCount > 0 ? 0x80 : 0x00) | storedCount)
        return "01 " + byteA + " 34 56 78 00"
    }

    // MARK: J1979-2 car

    /// Answers the J1979-2 reads from the same values the classic mock uses. Anything else,
    /// classic requests included, gets the silence the standard asks for.
    private func onUDSResponse(to command: String) -> [String] {
        guard let payload = onUDSPayload(for: command.hexBytes) else { return ["NO DATA"] }
        return Self.canLines(payload)
    }

    private func onUDSPayload(for request: [UInt8]) -> [UInt8]? {
        switch request {
        case [0x22, 0xF8, 0x10]:
            return [0x62, 0xF8, 0x10, 0x01]
        case [0x22, 0xF8, 0x02]:
            guard let vin = OBDCommand.mockResponse(forCommand: "0902") else { return nil }
            return [0x62, 0xF8, 0x02] + vin.replacingOccurrences(of: " ", with: "").hexBytes.dropFirst(2)
        case _ where request.count == 3 && request.starts(with: [0x22, 0xF4]):
            return mockValue(of: request[2]).map { [0x62, 0xF4, request[2]] + $0 }
        case J1979Dash2Request.codes(.stored).bytes:
            return [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04]
                + mockCodes(for: .stored).flatMap { [0x02] + Self.codeBytes($0) + [0x08] }
        case J1979Dash2Request.codes(.pending).bytes:
            return [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04]
                + mockCodes(for: .pending).flatMap { [0x02] + Self.codeBytes($0) + [0x04] }
        case J1979Dash2Request.codes(.permanent).bytes:
            return [0x59, 0x55, 0x33, 0xFF, 0x04]
        case _ where request.count == 6 && request.starts(with: [0x19, 0x04]):
            return freezeFrame(code: Array(request[2 ... 4]), record: request[5])
        default:
            return nil
        }
    }

    private func mockValue(of pid: UInt8) -> [UInt8]? {
        guard let command = OBDCommand.from(command: String(format: "01%02X", pid)),
              let value = OBDCommand.mockResponse(forCommand: command.properties.command)?
                  .replacingOccurrences(of: " ", with: "").hexBytes,
              value.first == pid, value.count >= command.properties.bytes else { return nil }
        return Array(value[1 ..< command.properties.bytes])
    }

    /// The first stored code has both frames: 83 °C, 1,700 rpm and 65 km/h, then 90 °C and idle.
    private func freezeFrame(code: [UInt8], record: UInt8) -> [UInt8]? {
        let stored = mockCodes(for: .stored).map(Self.codeBytes)
        guard let index = stored.firstIndex(of: code) else { return nil }
        let head = [0x59, 0x04] + code + [0x08]
        guard index == 0 else { return head }
        switch record {
        case 0x00: return head + [0x00, 0x03, 0xF4, 0x05, 0x7B, 0xF4, 0x0C, 0x1A, 0x90, 0xF4, 0x0D, 0x41]
        case 0xF0: return head + [0xF0, 0x03, 0xF4, 0x05, 0x82, 0xF4, 0x0C, 0x0C, 0x80, 0xF4, 0x0D, 0x00]
        default: return head
        }
    }

    private static func codeBytes(_ code: String) -> [UInt8] {
        J1979Dash2Code(code: code, failureType: 0x00)?.bytes ?? []
    }

    /// ISO-TP frames from the engine, padded to eight bytes.
    static func canLines(_ payload: [UInt8], id: String = "7E8") -> [String] {
        func line(_ bytes: [UInt8]) -> String {
            let padded = bytes + Array(repeating: 0x00, count: 8 - bytes.count)
            return id + padded.map { String(format: "%02X", $0) }.joined()
        }
        guard payload.count > 7 else { return [line([UInt8(payload.count)] + payload)] }
        var lines = [line([0x10 | UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload.prefix(6))]
        var rest = payload.dropFirst(6)
        var sequence: UInt8 = 1
        while !rest.isEmpty {
            lines.append(line([0x20 | sequence] + rest.prefix(7)))
            rest = rest.dropFirst(7)
            sequence = (sequence + 1) & 0x0F
        }
        return lines
    }

    func disconnectPeripheral() {
        connectionState = .disconnected
        obdDelegate?.connectionStateChanged(state: .disconnected)
    }

    func connectAsync(timeout: TimeInterval, peripheral: CBPeripheral? = nil) async throws {
        connectionState = .connectedToAdapter
        obdDelegate?.connectionStateChanged(state: .connectedToAdapter)
    }

    func scanForPeripherals() async throws {

    }
}

extension OBDCommand {
    static func mockResponse(forCommand command: String) -> String? {

        guard let obd2Command = self.from(command: command) else {
            obdWarning("Invalid mock command: \(command)", category: .communication)
            return "Invalid command"
        }

        switch obd2Command {
            case .mode1(let command):
             switch command {
                case .pidsA:
                    return "00 BE 3F A8 13 00"
                case .status:
                    return "01 12 34 56 78 00"
                case .pidsB:
                    return "20 90 07 E0 11 00"
                case .pidsC:
                    return "40 FA DC 80 00 00"
                case .rpm:
                    let desiredRPM = Int.random(in: 1000...3000)
                    let decimalRep = desiredRPM * 4

                    let A = decimalRep / 256
                    let B = decimalRep % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)

                    return "0C" + " " + hexA + " " + hexB
                case .speed:
                    let hexSpeed = String(format: "%02X", Int.random(in: 0...100))
                    return "0D" + " " + hexSpeed
                case .coolantTemp:
                  let temp = Int.random(in: 50...150) + 40
                 let hexTemp = String(format: "%02X", temp)
                 return "05" + " " + hexTemp
                case .maf:
                    let maf = Int.random(in: 0...655) * 100
                    let A = maf / 256
                    let B = maf % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)

                    return "10" + " " + hexA + " " + hexB
                case .engineLoad:
                    let load = Int.random(in: 0...100)
                    let hexLoad = String(format: "%02X", load)
                    return "04" + " " + hexLoad
                case .throttlePos:
                    let pos = Int.random(in: 0...100)
                    let hexPos = String(format: "%02X", pos)
                    return "11" + " " + hexPos
                case .fuelLevel:
                    let level = Int.random(in: 0...100)
                    let hexLevel = String(format: "%02X", Double(level) * 2.55)
                    return "2F" + " " + hexLevel
                case .fuelPressure:
                    let pressure = Int.random(in: 0...765)
                    let hexPressure = String(format: "%02X", pressure / 3)
                    return "0A" + " " + hexPressure
                case .intakeTemp:
                    let temp = Int.random(in: 0...100) + 40
                    let hexTemp = String(format: "%02X", temp)
                    return "0F" + " " + hexTemp
                case .timingAdvance:
                    let advance = Int.random(in: 0...100)
                    let hexAdvance = String(format: "%02X", advance / 2)
                    return "0E" + " " + hexAdvance
                case .intakePressure:
                    let pressure = Int.random(in: 0...255)
                    let hexPressure = String(format: "%02X", pressure)
                    return "0B" + " " + hexPressure
                case .barometricPressure:
                    let pressure = Int.random(in: 0...255)
                    let hexPressure = String(format: "%02X", pressure)
                    return "33" + " " + hexPressure
                case .fuelType:
                    return "01 01"
                case .fuelRailPressureDirect:
                    let pressure = Int.random(in: 0...655) * 100
                    let A = pressure / 256
                    let B = pressure % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "23" + " " + hexA + " " + hexB
                case .ethanoPercent:
                    let fuel = Int.random(in: 0...100)
                    let hexFuel = String(format: "%02X", fuel)
                    return "52" + " " + hexFuel
                case .engineOilTemp:
                    let temp = Int.random(in: 0...100) + 40
                    let hexTemp = String(format: "%02X", temp)
                    return "5C" + " " + hexTemp
                case .fuelInjectionTiming:
                    let timing = Int.random(in: 0...655) * 100
                    let A = timing / 256
                    let B = timing % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "5D" + " " + hexA + " " + hexB
                case .fuelRate:
                    let rate = Int.random(in: 3...120)
                    let A = rate / 256
                    let B = rate % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "5E" + " " + hexA + " " + hexB
                case .emissionsReq:
                    return "01 01"
                case .runTime:
                    let runtime = Int.random(in: 0...655) * 100
                    let A = runtime / 256
                    let B = runtime % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "1F" + " " + hexA + " " + hexB
                case .distanceSinceDTCCleared:
                    let distance = Int.random(in: 100...6550)
                 
                    let A = distance / 256
                    let B = distance % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "31" + " " + hexA + " " + hexB
                case .distanceWMIL:

                    let distance = Int.random(in: 100...6550)
                    let A = distance / 256
                    let B = distance % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "21" + " " + hexA + " " + hexB
                case .warmUpsSinceDTCCleared:
                    let warmUp = Int.random(in: 0...40)
                    let hexWarmUp = String(format: "%02X", warmUp)
                    return "30" + " 00 00 " + hexWarmUp
                case .hybridBatteryLife:
                    let life = Int.random(in: 100...65500)
                 
                    let A = life / 256
                    let B = life % 256

                    let hexA = String(format: "%02X", A)
                    let hexB = String(format: "%02X", B)
                    return "5B" + " " + hexA + " " + hexB
                default:
                    return nil
            }
        case .mode6(let command):
            switch command {
                case .MIDS_A:
                    return "00 C0 00 00 01 00"
                case .MIDS_B:
                    return "02 C0 00 00 01 00"
                case .MIDS_C:
                    return "04 C0 00 00 01 00"
                case .MIDS_D:
                    return "06 C0 00 00 01 00"
                case .MIDS_E:
                    return "08 C0 00 00 01 00"
                case .MIDS_F:
                    return "0A C0 00 00 01 00"
                default:
                    return nil
            }
        case .mode9(let command):
            switch command {
            case .PIDS_9A:
                    return "00 55 40 00 00 00"
            case .VIN:
                return "02 01 31 4E 34 41 4C 33 41 50 37 44 43 31 39 39 35 38 33"
            default:
                return nil
            }
        default:
            obdDebug("No mock response for command: \(command)", category: .communication)
            return nil
        }
    }
}
//        case .O902: return  "10 14 49 02 01 31 4E 34 \r\n"
//            + header + "21 41 4C 33 41 50 37 44 \r\n" + header + "22 43 31 39 39 35 38 33 \r\n\r\n>"
extension String {
    func chunked(by chunkSize: Int) -> Array<String> {
        return stride(from: 0, to: self.count, by: chunkSize).map {
            String(self[self.index(self.startIndex, offsetBy: $0)..<self.index(self.startIndex, offsetBy: min($0 + chunkSize, self.count))])
        }
    }
}
