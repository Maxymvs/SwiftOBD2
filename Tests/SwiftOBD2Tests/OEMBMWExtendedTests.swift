import XCTest
@testable import SwiftOBD2

final class OEMBMWExtendedTests: XCTestCase {
    private static let target = OEMTarget.qualifiedBMWExtended
    private static let setup = ["ATCEA 12", "ATSH 6F1", "ATCRA 612", "ATFCSH 6F1", "ATFCSD 1230000A", "ATFCSM 1"]
    private static let restore = ["ATFCSM 0", "ATAR", "ATCEA", "ATSH 7DF"]
    private static let supported = "7E8064100BE3FA813"
    private static let rpm = "7E804410C0C80"
    private static let pending = "612F1037F2278"
    private static let short = "612F1056243000BCB"

    struct Record: Decodable {
        let command: String
        let response: [String]
        let expected: [String: Double]
        let replayKind: String
    }

    private static func fixture() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "OEMBMWExtendedTransportSample", withExtension: "json", subdirectory: "Fixtures/OEM"
        ))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private static func records() throws -> [Record] {
        let fixtures = try XCTUnwrap(fixture()["goldens"])
        return try JSONDecoder().decode([Record].self, from: JSONSerialization.data(withJSONObject: fixtures))
    }

    private static func catalog(_ change: (inout [String: Any]) throws -> Void = { _ in }) throws -> OEMCatalog {
        var root = try XCTUnwrap(fixture()["catalog"] as? [String: Any])
        var vehicle = try XCTUnwrap((root["vehicles"] as? [[String: Any]])?.first)
        try change(&vehicle)
        root["vehicles"] = [vehicle]
        return try OEMCatalog(data: JSONSerialization.data(withJSONObject: root))
    }

    static func batch(_ dids: [UInt16] = [0x4300]) throws -> OEMReadBatch {
        let catalog = try catalog()
        XCTAssertEqual(catalog.rejectedCommands, [])
        let vehicle = try XCTUnwrap(catalog.vehicles.first)
        let commands = try dids.map { did in try XCTUnwrap(vehicle.commands.first { $0.request == .service22(did: did) }) }
        return try OEMReadBatch(vehicle: vehicle, commands: commands)
    }

    static func assertReplay(_ records: [Record]) throws {
        let vehicle = try XCTUnwrap(catalog().vehicles.first)
        for record in records {
            let command = try XCTUnwrap(vehicle.commands.first { $0.id == record.command })
            let result = OEMReply.assess(lines: record.response, target: Self.target, command: command)
            XCTAssertFalse(result.requiresResynchronization)
            guard case let .values(values) = result.outcome else {
                XCTFail("Invalid fixture decode for \(record.command)")
                continue
            }
            XCTAssertEqual(Set(values.map(\.signalID)), Set(record.expected.keys))
            for item in values {
                guard case let .number(value) = item.value else {
                    XCTFail("Expected numeric fixture outcome")
                    continue
                }
                XCTAssertEqual(value, try XCTUnwrap(record.expected[item.signalID]), accuracy: 0.001)
            }
        }
    }

    func testLoaderRequiresExactEnginePairAndVehicleIdentity() throws {
        let variants = [
            ("address", "18"), ("response", "618"), ("request", "750"),
            ("request", "06F1"), ("request", "6f1"), ("response", "0612"), ("receiveExtension", "F1"),
        ]
        for (key, value) in variants {
            XCTAssertThrowsError(try Self.catalog { vehicle in
                var modules = try XCTUnwrap(vehicle["modules"] as? [[String: Any]])
                var target = try XCTUnwrap(modules[0]["target"] as? [String: Any])
                target[key] = value
                modules[0]["target"] = target
                vehicle["modules"] = modules
            })
        }
        XCTAssertThrowsError(try Self.catalog { $0["modelYear"] = 2017 })
        XCTAssertThrowsError(try Self.catalog { $0["model"] = "X3" })
        XCTAssertThrowsError(try Self.catalog { $0["make"] = "Other" })
        XCTAssertThrowsError(try Self.catalog { $0["id"] = "different-vehicle" })
        XCTAssertEqual(try Self.batch().module.target, Self.target)
    }

    func testLoaderAcceptsARevisedSourcePinWithStrictProvenance() throws {
        let updatedPin = String(repeating: "ab", count: 20)
        let original = try XCTUnwrap(Self.catalog().vehicles.first)
        let revised = try Self.catalog { vehicle in
            var source = try XCTUnwrap(vehicle["source"] as? [String: String])
            source["commit"] = updatedPin
            source["url"] = "https://github.com/OBDb/BMW-M2/tree/\(updatedPin)"
            vehicle["source"] = source
        }
        let revisedVehicle = try XCTUnwrap(revised.vehicles.first)
        XCTAssertNotEqual(original.source.commit, updatedPin)
        XCTAssertEqual(revisedVehicle.source.commit, updatedPin)
        XCTAssertEqual(revisedVehicle.commands.map(\.request), original.commands.map(\.request))
        XCTAssertEqual(revised.rejectedCommands, [])

        for commit in [String(updatedPin.dropLast()), updatedPin.uppercased(), updatedPin + "\n",
                       "g" + updatedPin.dropFirst(), "ａ" + updatedPin.dropFirst()] {
            XCTAssertThrowsError(try Self.catalog { vehicle in
                var source = try XCTUnwrap(vehicle["source"] as? [String: String])
                source["commit"] = commit
                source["url"] = "https://github.com/OBDb/BMW-M2/tree/\(commit)"
                vehicle["source"] = source
            })
        }
        for (key, value) in [
            ("url", "https://github.com/OBDb/BMW-M2/tree/\(updatedPin)"),
            ("repository", "OBDb/BMW-X3"),
            ("signalset", "signalsets/v3/other.json"),
            ("support", "tests/test_cases/2023/command_support.yaml"),
        ] {
            XCTAssertThrowsError(try Self.catalog { vehicle in
                var source = try XCTUnwrap(vehicle["source"] as? [String: String])
                source[key] = value
                vehicle["source"] = source
            }, key)
        }
    }

    func testLoaderAndBatchDenyUnevidencedIdentifiersServicesFlowAndSignals() throws {
        let mutations: [(String, Any?)] = [
            ("service", "21"), ("service", "2E"), ("service", "31"), ("service", "10"),
            ("did", "F190"), ("did", "DA2E"), ("did", "F18C"), ("evidence", "captured"),
            ("fcm1", nil), ("fcm1", false), ("replyLengths", nil), ("replyLengths", [1]),
            ("replyLengths", [2, 2]), ("replyLengths", [2, 3]), ("id", "other"),
            ("signals", [["id": "VIN", "name": "VIN", "path": "Engine", "fmt": ["len": 16, "max": 255, "unit": "scalar"]]]),
        ]
        for (field, value) in mutations {
            let catalog = try Self.catalog { vehicle in
                var commands = try XCTUnwrap(vehicle["commands"] as? [[String: Any]])
                commands[0][field] = value
                vehicle["commands"] = [commands[0]]
            }
            XCTAssertEqual(catalog.rejectedCommands.count, 1, field)
            XCTAssertEqual(catalog.vehicles.first?.commands, [], field)
        }
        for denied in [UInt16(0xF190), 0xF18C, 0xDA2E, 0x4402, 0x1004] {
            XCTAssertThrowsError(try OEMRequestPolicy.validate(target: Self.target, dataIdentifiers: [denied])) {
                XCTAssertEqual($0 as? OEMPolicyViolation, .identifierDenied(denied))
            }
        }
        XCTAssertThrowsError(try OEMRequestPolicy.validate(target: Self.target, requests: [.service21(pid: 0x01)]))
    }

    func testFourOriginalGoldensAndOneProjectedGoldenReplay() throws {
        let records = try Self.records()
        XCTAssertEqual(records.filter { $0.replayKind == "original" }.count, 4)
        let projection = try XCTUnwrap(records.first { $0.replayKind == "projection" })
        XCTAssertEqual(records.count, 5)
        XCTAssertEqual(projection.response.count, 10)
        XCTAssertTrue(records.flatMap(\.response).allSatisfy { $0.hasPrefix("612F1") })
        try Self.assertReplay(records)
    }

    func testWholePromptRejectsMixedDuplicateStatusAndMalformedTerminal() throws {
        let command = try XCTUnwrap(Self.batch().commands.first)
        let cases: [([String], OEMReadOutcome)] = [
            ([Self.short, Self.short], .malformed(.corruptedFrame)),
            ([Self.short, Self.pending], .malformed(.corruptedFrame)),
            ([Self.short, "613F1056243000BCB"], .malformed(.corruptedFrame)),
            ([Self.short, "18DAF110056243000BCB"], .malformed(.corruptedFrame)),
            ([Self.short, Self.supported], .malformed(.corruptedFrame)),
            ([Self.supported], .wrongResponder),
            (["613F1056243000BCB"], .wrongResponder),
            (["NO DATA", Self.short], .malformed(.corruptedFrame)),
            ([Self.short, "NO DATA"], .malformed(.corruptedFrame)),
            (["SEARCHING...", Self.short], .malformed(.corruptedFrame)),
            (["STOPPED", Self.short], .malformed(.corruptedFrame)),
            (["612Ｆ1056243000BCB"], .malformed(.corruptedFrame)),
            (["612F1056243000BC"], .malformed(.corruptedFrame)),
            (["612F1056243000BCB000000"], .malformed(.corruptedFrame)),
            (["612F1056343000BCB"], .malformed(.unexpectedService)),
            (["612F1056243010BCB"], .malformed(.identifierMismatch)),
            (["612F1046243000B"], .malformed(.unexpectedLength)),
            (["612F1037F2178"], .malformed(.unexpectedService)),
        ]
        for (lines, expected) in cases {
            let assessed = OEMReply.assess(lines: lines, target: Self.target, command: command)
            XCTAssertEqual(assessed.outcome, expected, "\(lines)")
            XCTAssertTrue(assessed.requiresResynchronization)
        }
        XCTAssertEqual(
            OEMReply.outcome(lines: ["612F1037F2231"], target: Self.target, command: command),
            .negativeResponse(code: 0x31)
        )
        XCTAssertEqual(OEMReply.outcome(lines: [Self.pending], target: Self.target, command: command), .responsePendingOnly)
    }

    func testEveryLongReplyFrameRequiresF1AndWholeISOTransport() throws {
        let command = try XCTUnwrap(Self.batch([0x4C5B]).commands.first)
        let frames = try XCTUnwrap(Self.records().first { $0.replayKind == "projection" }).response
        for index in frames.indices {
            for prefix in ["612F0", "613F1"] {
                var wrong = frames
                wrong[index] = prefix + frames[index].dropFirst(5)
                let result = OEMReply.assess(lines: wrong, target: Self.target, command: command)
                XCTAssertEqual(result.outcome, .malformed(.corruptedFrame), "Frame \(index + 1)")
                XCTAssertTrue(result.requiresResynchronization)
            }
        }
        XCTAssertEqual(
            OEMReply.outcome(lines: Array(frames.dropLast()), target: Self.target, command: command),
            .malformed(.incomplete)
        )
        var shortFrame = frames
        shortFrame[1] = String(shortFrame[1].dropLast(2))
        var wrongCounter = frames
        wrongCounter.swapAt(1, 2)
        let last = try XCTUnwrap(frames.last)
        for malformed in [shortFrame, wrongCounter, frames + [last]] {
            XCTAssertEqual(OEMReply.outcome(lines: malformed, target: Self.target, command: command), .malformed(.corruptedFrame))
        }

        // Synthetic lower-case VIN-alphabet bytes that straddle the declared length and padding.
        var vinLikePadding = frames
        for index in vinLikePadding.indices.suffix(3) {
            vinLikePadding[index] = vinLikePadding[index].prefix(7) + "616263646566"
        }
        let privacy = OEMReply.assess(lines: vinLikePadding, target: Self.target, command: command)
        XCTAssertEqual(privacy.outcome, .malformed(.corruptedFrame))
        XCTAssertTrue(privacy.requiresResynchronization)
    }

    func testWireRestoresFunctionalRoutingBeforeRPMWithPendingInEitherPromptShape() async throws {
        let batch = try Self.batch([0x4C5B])
        let frames = try XCTUnwrap(Self.records().first { $0.replayKind == "projection" }).response
        for acrossPrompts in [false, true] {
            let processor = OBDMessageProcessor()
            let wire = FakeAdapterWire(processor: processor)
            let exchange = BLECommandExchange(processor: processor, gate: OEMAddressingGate())
            let channel = ExchangeOEMChannel(exchange: exchange, wire: wire)
            channel.requireWholePrompts()
            var header = "7DF"
            var address: String?
            var filter: String?
            var controlMode = "0"
            var controlHeader: String?
            var controlBytes: String?
            wire.respond = { command in
                switch command {
                case "ATDPN": return acrossPrompts ? "A8\r>" : "A6\r>"
                case "ATCEA 12": address = "12"
                case "ATCEA": address = nil
                case "ATSH 6F1", "ATSH 7DF": header = String(command.suffix(3))
                case "ATCRA 612": filter = "612"
                case "ATAR": filter = nil
                case "ATFCSH 6F1": controlHeader = "6F1"
                case "ATFCSD 1230000A": controlBytes = "1230000A"
                case "ATFCSM 1", "ATFCSM 0": controlMode = String(command.suffix(1))
                case "224C5B":
                    XCTAssertEqual(header, "6F1")
                    XCTAssertEqual(address, "12")
                    XCTAssertEqual(filter, "612")
                    XCTAssertEqual(controlMode, "1")
                    XCTAssertEqual(controlHeader, "6F1")
                    XCTAssertEqual(controlBytes, "1230000A")
                    return Self.pending + (acrossPrompts ? "\r>\r" : "\r") + frames.joined(separator: "\r") + "\r>"
                case "0100", "010C":
                    XCTAssertEqual(header, "7DF")
                    XCTAssertNil(address)
                    XCTAssertNil(filter)
                    XCTAssertEqual(controlMode, "0")
                    return (command == "0100" ? Self.supported : Self.rpm) + "\r>"
                default: XCTFail("Unexpected command")
                }
                return "OK\r>"
            }
            let result = await OEMBatchExecutor(batch: batch).run(
                on: channel, requiredProtocol: acrossPrompts ? .protocol8 : .protocol6
            )
            XCTAssertEqual(result.adapterState, .functional)
            guard case .values = result.reads.first?.outcome else { XCTFail("Long read failed"); continue }
            let rpm = try await exchange.send("010C", retries: 1, responseTimeout: 0.4) { wire.target(channel.peripheral) }
            XCTAssertEqual(rpm, [Self.rpm])
            XCTAssertEqual(wire.written, ["ATDPN"] + Self.setup + ["224C5B"] + Self.restore + ["0100", "010C"])
        }
    }

    func testFreshProtocolPartialSetupAndCancelledReadFailClosed() async throws {
        let batch = try Self.batch()
        for invalid in [["A8"], ["A7"], ["A6", "OK"], ["A0"]] {
            let channel = ScriptedOEMChannel()
            channel.script["ATDPN"] = [.lines(invalid)]
            let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel, requiredProtocol: .protocol6)
            XCTAssertEqual(result.failure, .unsupportedProtocol)
            XCTAssertEqual(channel.commands, ["ATDPN"])
        }
        let partial = ScriptedOEMChannel()
        partial.script["ATDPN"] = [.lines(["A6"])]
        partial.script["ATFCSM 1"] = [.lines(["OK", "STOPPED"])]
        partial.reads["0100"] = .lines([Self.supported])
        let refused = await OEMBatchExecutor(batch: batch, clock: partial.clock).run(on: partial, requiredProtocol: .protocol6)
        XCTAssertEqual(refused.failure, .configurationFailed)
        XCTAssertEqual(refused.adapterState, .functional)
        XCTAssertEqual(partial.commands, ["ATDPN"] + Self.setup + ["ATRV"] + Self.restore + ["0100"])

        let channel = ScriptedOEMChannel()
        channel.script["ATDPN"] = [.lines(["A6"])]
        channel.reads["224300"] = .lines([Self.short])
        channel.reads["0100"] = .lines([Self.supported])
        channel.onAnswer = { command in
            if command == "224300" { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let result = await Task {
            await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel, requiredProtocol: .protocol6)
        }.value
        XCTAssertEqual(result.failure, .cancelled)
        XCTAssertEqual(result.reads.first?.outcome, .notAttempted(.cancelled))
        XCTAssertEqual(result.adapterState, .functional)
        XCTAssertEqual(channel.commands, ["ATDPN"] + Self.setup + ["224300", "ATRV"] + Self.restore + ["0100"])
    }

    func testPendingLateFinalAndGenericTrafficCannotProveRestore() async throws {
        let batch = try Self.batch([0x4300, 0x4AB1])
        let channel = ScriptedOEMChannel()
        channel.script["ATDPN"] = [.lines(["A6"])]
        channel.reads["224300"] = .prompts([([Self.pending], 0.05), (nil, 0.2), ([Self.short], 0.24)])
        channel.reads["0100"] = .lines([Self.supported, Self.rpm])
        let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel, requiredProtocol: .protocol6)
        XCTAssertEqual(result.reads.map(\.outcome), [.responsePendingOnly, .notAttempted(.streamOutOfSync)])
        XCTAssertEqual(result.adapterState, .unresolved)
        XCTAssertTrue(channel.markedRequiringStrictRecovery)
        XCTAssertEqual(channel.commands, ["ATDPN"] + Self.setup + ["224300", "ATRV"] + Self.restore + ["0100"])
        XCTAssertTrue(channel.deliveries.contains { $0.from == "224300" && $0.to == "drain" })
    }

    func testAdmissionRevokedDuringRestoreWithholdsPreviouslyDecodedValues() async throws {
        let batch = try Self.batch()
        let channel = ScriptedOEMChannel()
        channel.script["ATDPN"] = [.lines(["A6"])]
        channel.reads["224300"] = .lines([Self.short])
        channel.reads["0100"] = .lines([Self.supported])
        let revoked = Counter()
        channel.onAnswer = { command in
            if command == "0100" { _ = revoked.increment() }
        }
        let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(
            on: channel, admission: { revoked.value == 0 }, requiredProtocol: .protocol6
        )
        XCTAssertEqual(result.failure, .admissionRevoked)
        XCTAssertEqual(result.reads.map(\.outcome), [.notAttempted(.admissionRevoked)])
        XCTAssertEqual(result.adapterState, .functional)
    }

    func testOutstandingGenericAnswersCannotBecomeBMWRestoreProof() async throws {
        let batch = try Self.batch()
        for sameService in [false, true] {
            let processor = OBDMessageProcessor()
            let wire = FakeAdapterWire(processor: processor)
            let exchange = BLECommandExchange(processor: processor, gate: OEMAddressingGate())
            let channel = ExchangeOEMChannel(exchange: exchange, wire: wire)
            channel.requireWholePrompts()
            let earlier = sameService ? "0105" : "0900"
            wire.respond = { command in
                switch command {
                case earlier: return sameService ? "7E8037F0178\r>" : "7E8037F0978\r>"
                case "ATRV": return "14.1V\r>"
                case "ATDPN": return "A6\r>"
                case "224300": return Self.short + "\r>"
                case "0100": return "7E8064900BE3FA813\r" + Self.supported + "\r>"
                default: return "OK\r>"
                }
            }
            _ = try await exchange.send(earlier, retries: 1, responseTimeout: 0.4) { wire.target(channel.peripheral) }
            let result = await OEMBatchExecutor(batch: batch).run(on: channel, requiredProtocol: .protocol6)
            XCTAssertEqual(result.adapterState, .unresolved)
            XCTAssertTrue(channel.markedUnresolved)
            // Same-service debt blocks the probe before any write. A different service's late
            // answer can arrive with it, but filtering that answer cannot make the proof pass.
            let verification = sameService ? [] : ["0100"]
            XCTAssertEqual(wire.written, [earlier, "ATRV", "ATDPN"] + Self.setup + ["224300"] + Self.restore + verification)
            if !sameService { XCTAssertTrue(processor.isStreamDirty) }
        }
    }

    func testFailedRestoreBlocksTrafficAndCanRecoverOnAnotherCarsProtocol() async throws {
        let batch = try Self.batch()
        let gate = OEMAddressingGate()
        let adapter = UUID()
        let original = RecoveryWireComm(gate: gate, adapter: adapter)
        let channel = ExchangeOEMChannel(exchange: original.exchange, wire: original.wire, peripheral: adapter)
        channel.requireWholePrompts()
        original.wire.respond = { command in
            switch command {
            case "ATDPN": return "A6\r>"
            case "224300": return Self.short + "\r>"
            case "ATSH 7DF": return "?\r>"
            default: return "OK\r>"
            }
        }
        let result = await OEMBatchExecutor(batch: batch).run(on: channel, requiredProtocol: .protocol6)
        XCTAssertEqual(result.adapterState, .unresolved)
        XCTAssertTrue(gate.requiresStrictRecovery(adapter))
        XCTAssertFalse(original.wire.written.contains("0100"), "No functional writes before all settings are restored")

        let transferred = RecoveryWireComm(gate: gate, adapter: adapter)
        do {
            _ = try await transferred.sendCommand("010C", retries: 1)
            XCTFail("Normal polling escaped unresolved gate")
        } catch let error as OEMAddressingGateError {
            XCTAssertEqual(error, .addressingUnresolved)
        }
        XCTAssertEqual(transferred.wire.written, [])
        transferred.wire.respond = { command in
            switch command {
            case "ATZ": return "ELM327 v1.4b\r>"
            case "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0": return "OK\r>"
            case "ATDPN":
                XCTAssertTrue(gate.requiresStrictRecovery(adapter))
                return "A7\r>"
            case "0100": return "18DAF110064100BE3FA813\r>"
            default:
                XCTAssertFalse(gate.isUnresolved(adapter), "\(command) must wait for verified recovery")
                return "NO DATA\r>"
            }
        }
        let elm = ELM327(comm: transferred)
        try await elm.adapterInitialization()
        let connection = try await elm.setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(connection.obdProtocol, .protocol7)
        XCTAssertFalse(gate.isUnresolved(adapter))
        XCTAssertEqual(Array(transferred.wire.written.prefix(10)), [
            "ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0", "ATSP0", "0100", "ATDPN", "0100",
        ])
    }
}
