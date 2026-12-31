import Combine
import CoreBluetooth
import XCTest
@testable import SwiftOBD2

final class OEM29BitTests: XCTestCase {
    private static let target = OEMTarget.standard29Bit(request: 0x18DA10F1, response: 0x18DAF110)
    private static let setup = ["ATCAF1", "ATCFC1", "ATFCSM 0", "ATCEA", "ATSH 18DA10F1", "ATCRA 18DAF110"]
    private static let restore = ["ATAR", "ATSH 18DB33F1", "0100"]
    private static let positive0100 = "18DAF110064100BE3FA813"
    private static let pending = "18DAF110037F2278"
    private static let single = "18DAF1100462260101555555"

    private func cases() throws -> [[String: Any]] {
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: oemFixture("OEM29BitTransportSample")) as? [String: Any])
        return try XCTUnwrap(fixture["cases"] as? [[String: Any]])
    }

    private func command(from fixture: [String: Any]) throws -> [String: Any] {
        let request = try XCTUnwrap(fixture["wireRequest"] as? String)
        return [
            "id": request, "module": "engine", "did": String(request.dropFirst(2)), "freq": 1,
            "evidence": "catalog", "replyLengths": [try XCTUnwrap(fixture["replyDataBytes"])],
            "signals": try XCTUnwrap(fixture["signals"]),
        ]
    }

    private static func command(did: String, length: Int) -> [String: Any] {
        [
            "id": "22" + did, "module": "engine", "did": did, "freq": 1,
            "evidence": "catalog", "replyLengths": [length],
            "signals": [["id": "CONTROL", "name": "Control", "path": "Engine", "fmt": ["len": 8, "max": 255, "unit": "scalar"]]],
        ]
    }

    private static func catalog(
        _ commands: [[String: Any]], request: String = "18DA10F1", response: String = "18DAF110"
    ) throws -> OEMCatalog {
        // Construct a loader document around the test definitions. The transport fixture does
        // not include a production catalog or eligibility rules.
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(OEMTestCatalog.json.utf8)) as? [String: Any])
        var vehicle = try XCTUnwrap((root["vehicles"] as? [[String: Any]])?.first)
        var module = try XCTUnwrap((vehicle["modules"] as? [[String: Any]])?.first)
        module["target"] = ["kind": "standard29Bit", "request": request, "response": response]
        vehicle["modules"] = [module]
        vehicle["commands"] = commands
        root["vehicles"] = [vehicle]
        return try OEMCatalog(data: JSONSerialization.data(withJSONObject: root))
    }

    private static func batch(_ commands: [[String: Any]]) throws -> OEMReadBatch {
        let catalog = try catalog(commands)
        XCTAssertTrue(catalog.rejectedCommands.isEmpty, "\(catalog.rejectedCommands)")
        let vehicle = try XCTUnwrap(catalog.vehicles.first)
        return try OEMReadBatch(vehicle: vehicle, commands: vehicle.commands)
    }

    static func controlBatch() throws -> OEMReadBatch {
        try batch([command(did: "2601", length: 1)])
    }

    func testLoaderRequiresEightUppercaseDigitsAndExactPhysicalPair() throws {
        let valid = Self.command(did: "2601", length: 1)
        let catalog = try Self.catalog([valid])
        XCTAssertTrue(catalog.rejectedCommands.isEmpty, "\(catalog.rejectedCommands)")
        XCTAssertEqual(catalog.vehicles.first?.modules.first?.target, Self.target)
        let invalid = [
            ("18da10f1", "18DAF110"), ("18DA10F1", "18DAf110"), ("DA10", "10"),
            ("18DA10F1", "018DAF110"), ("0x18DA10F1", "18DAF110"), ("18DA10F", "18DAF110"),
            ("18DB33F1", "18DAF110"), ("18DAF110", "18DA10F1"), ("38DA10F1", "18DAF110"),
            ("18DA10F2", "18DAF110"), ("18DA10F1", "18DAF210"), ("18DA10F1", "18DAF111"),
        ]
        for (request, response) in invalid {
            XCTAssertThrowsError(try Self.catalog([valid], request: request, response: response), "\(request) → \(response)")
        }
    }

    func testLoaderRejectsOtherServicesVINFlowControlAndMissingLengthEvidence() throws {
        let valid = Self.command(did: "2601", length: 1)
        for forbidden in ["10", "11", "14", "21", "27", "2E", "31", "3E"] {
            var command = valid
            command["service"] = forbidden
            if forbidden == "21" {
                command["did"] = nil
                command["pid"] = "01"
            }
            XCTAssertEqual(try Self.catalog([command]).rejectedCommands.count, 1, forbidden)
        }
        XCTAssertEqual(try Self.catalog([Self.command(did: "F190", length: 17)]).rejectedCommands.count, 1)
        var flowControl = valid
        flowControl["fcm1"] = true
        XCTAssertEqual(try Self.catalog([flowControl]).rejectedCommands.count, 1)
        for lengths in [nil, [], [0], [4093], [1, 0]] as [[Int]?] {
            var command = valid
            command["replyLengths"] = lengths
            XCTAssertEqual(try Self.catalog([command]).rejectedCommands.count, 1)
        }
    }

    func testExactOriginalAndModifiedProjectionCasesDecodeSeparately() throws {
        let fixtures = try cases()
        XCTAssertEqual(fixtures.count, 6)
        for (label, count) in [("exact original fixture frames", 4), ("modified payload projection", 2)] {
            let selected = fixtures.filter { $0["replayKind"] as? String == label }
            XCTAssertEqual(selected.count, count)
            for fixture in selected {
                XCTAssertEqual(fixture["wireRequestHeader"] as? String, "18DA10F1")
                XCTAssertEqual(fixture["wireReplyHeader"] as? String, "18DAF110")
                let batch = try Self.batch([command(from: fixture)])
                let lines = try XCTUnwrap(fixture["response"] as? [String])
                XCTAssertEqual(lines.count, 9)
                let expected = try XCTUnwrap(fixture["expected"] as? [String: Double])
                let result = OEMReply.outcome(lines: lines, target: Self.target, command: batch.commands[0])
                guard case let .values(values) = result else { XCTFail("\(label): \(result)"); continue }
                XCTAssertEqual(Set(values.map(\.signalID)), Set(expected.keys))
                for value in values {
                    guard case let .number(number) = value.value else { XCTFail("\(value)"); continue }
                    XCTAssertEqual(number, try XCTUnwrap(expected[value.signalID]), accuracy: 0.00001, label)
                }
            }
        }
    }

    func testSyntheticAndModifiedSingleFrameControlsAreTransportOnly() throws {
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: oemFixture("OEM29BitTransportSample")) as? [String: Any])
        let controls = try XCTUnwrap(fixture["singleFrameControls"] as? [String: Any])
        let cases = try XCTUnwrap(controls["controls"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 2)
        for record in cases {
            let length = try XCTUnwrap(record["replyDataBytes"] as? Int)
            let batch = try Self.batch([Self.command(did: "2601", length: length)])
            let reply = try XCTUnwrap(record["response"] as? [String])
            let expected: Double = length == 1 ? 1 : 0
            XCTAssertEqual(
                OEMReply.outcome(lines: reply, target: Self.target, command: batch.commands[0]),
                .values([OEMSignalValue(signalID: "CONTROL", value: .number(expected))])
            )
        }
    }

    func testWrongResponderMixedWidthsAndTerminalOrderNeverYieldValues() throws {
        let command = try Self.controlBatch().commands[0]
        func assess(_ frames: String...) -> OEMReply.Assessment {
            OEMReply.assess(lines: frames, target: Self.target, command: command)
        }
        for foreign in ["18DAF1110462260101", "18DAF2100462260101", "18DA10F10462260101",
                        "18DBF1100462260101", "7E80462260101", "0462260101"] {
            XCTAssertEqual(assess(foreign).outcome, .wrongResponder, foreign)
            XCTAssertEqual(assess(foreign, Self.single).outcome, .malformed(.corruptedFrame), foreign)
            XCTAssertTrue(assess(Self.single, foreign).requiresResynchronization, foreign)
        }
        for invalid in [[Self.single, Self.single], [Self.single, Self.pending], [Self.single, "STOPPED"],
                        [Self.single, "BUFFER FULL"], ["NO DATA", Self.single]] {
            XCTAssertEqual(
                OEMReply.outcome(lines: invalid, target: Self.target, command: command),
                .malformed(.corruptedFrame)
            )
        }
        XCTAssertEqual(assess("18DAF1100461260101").outcome, .malformed(.unexpectedService))
        XCTAssertEqual(assess("18DAF1100462260201").outcome, .malformed(.identifierMismatch))
        XCTAssertEqual(assess("18DAF110056226010100").outcome, .malformed(.unexpectedLength))
        XCTAssertEqual(assess("18DAF11004622601").outcome, .malformed(.corruptedFrame))
        XCTAssertEqual(assess("18 DA F1 10 04 62 26 01 01").outcome, assess(Self.single).outcome)
        XCTAssertEqual(assess(Self.pending, Self.pending, Self.single).outcome, assess(Self.single).outcome)
        XCTAssertEqual(assess(Self.pending, "18DAF110037F2231").outcome, .negativeResponse(code: 0x31))
        XCTAssertTrue(assess("18DAF110037F2178").requiresResynchronization)
    }

    func testNineFrameReplyRequiresEveryFrameInSequence() throws {
        let fixture = try XCTUnwrap(cases().first)
        let batch = try Self.batch([command(from: fixture)])
        let frames = try XCTUnwrap(fixture["response"] as? [String])
        func outcome(_ lines: [String]) -> OEMReadOutcome {
            OEMReply.outcome(lines: lines, target: Self.target, command: batch.commands[0])
        }
        var reordered = frames
        reordered.swapAt(3, 4)
        XCTAssertEqual(outcome(reordered), .malformed(.corruptedFrame))
        XCTAssertEqual(outcome(Array(frames.dropLast())), .malformed(.incomplete))
        XCTAssertEqual(outcome(frames + [frames[1]]), .malformed(.corruptedFrame))
        var mixed = frames
        mixed[4] = "18DAF111" + mixed[4].dropFirst(8)
        XCTAssertEqual(outcome(mixed), .malformed(.corruptedFrame))
    }

    func testWireUsesAdapterManagedFlowControlAndRestoresBeforeGenericReads() async throws {
        let fixture = try XCTUnwrap(cases().first)
        let command = try command(from: fixture)
        let request = try XCTUnwrap(command["id"] as? String)
        let batch = try Self.batch([command])
        let frames = try XCTUnwrap(fixture["response"] as? [String])
        for acrossPrompts in [false, true] {
            let processor = OBDMessageProcessor()
            let wire = FakeAdapterWire(processor: processor)
            let gate = OEMAddressingGate()
            let channel = ExchangeOEMChannel(exchange: BLECommandExchange(processor: processor, gate: gate), wire: wire)
            channel.requireWholePrompts()
            var header = "18DB33F1"
            var exactFilter = false
            wire.respond = { command in
                switch command {
                case "ATDPN": return "A7\r>"
                case "ATSH 18DA10F1", "ATSH 18DB33F1":
                    header = String(command.suffix(8))
                    return "OK\r>"
                case "ATCRA 18DAF110", "ATAR":
                    exactFilter = command != "ATAR"
                    return "OK\r>"
                case request:
                    XCTAssertEqual(header, "18DA10F1")
                    XCTAssertTrue(exactFilter)
                    let separator = acrossPrompts ? "\r>\r" : "\r"
                    return Self.pending + separator + frames.joined(separator: "\r") + "\r>"
                case "0100", "010C":
                    XCTAssertEqual(header, "18DB33F1")
                    XCTAssertFalse(exactFilter)
                    return (command == "0100" ? Self.positive0100 : "18DAF11004410C1234") + "\r>"
                default: return "OK\r>"
                }
            }
            let result = await OEMBatchExecutor(batch: batch).run(on: channel, requiredProtocol: .protocol7)
            guard case .values = result.reads[0].outcome else { XCTFail("\(result.reads)"); continue }
            XCTAssertEqual(result.adapterState, .functional)
            XCTAssertNil(result.failure)
            let generic = try await channel.exchange.send("010C", retries: 1, responseTimeout: 0.4) {
                wire.target(channel.peripheral)
            }
            XCTAssertEqual(generic, ["18DAF11004410C1234"])
            XCTAssertEqual(wire.written, ["ATDPN"] + Self.setup + [request] + Self.restore + ["010C"])
        }
    }

    func testRecognizedLate11BitFrameCannotBeFilteredOutOfMixedPrompt() async throws {
        let processor = OBDMessageProcessor()
        let wire = FakeAdapterWire(processor: processor)
        let exchange = BLECommandExchange(processor: processor, gate: OEMAddressingGate())
        let adapter = UUID()
        wire.respond = { command in
            switch command {
            case "0105": return "7E8037F0178\r>"
            case "ATRV": return "14.1V\r>"
            case "222601": return "7E80341053C\r" + Self.single + "\r>"
            default: return nil
            }
        }
        _ = try await exchange.send("0105", retries: 1, responseTimeout: 0.4) { wire.target(adapter) }
        processor.markStreamDirty()
        do {
            _ = try await exchange.send("222601", retries: 1, responseTimeout: 1, requiresWholePrompt: true) {
                wire.target(adapter)
            }
            XCTFail("A mixed prompt cannot establish a value even when the old frame has a known owner")
        } catch let error as OBDStreamError {
            XCTAssertEqual(error, .ambiguousResponse)
        }
        XCTAssertTrue(processor.isStreamDirty)
    }

    func testFreshProtocolMustMatchAndAmbiguousRepliesRefuseAllSetup() async throws {
        let batch = try Self.controlBatch()
        for (protocolNumber, answer) in [(PROTOCOL.protocol7, ["A9"]), (.protocol9, ["A7"]),
                                         (.protocol7, ["0"]), (.protocol7, ["A7", "A6"]),
                                         (.protocol7, ["?"]), (.protocol7, ["A6"])] {
            let channel = ScriptedOEMChannel()
            channel.script["ATDPN"] = [.lines(answer)]
            let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel, requiredProtocol: protocolNumber)
            XCTAssertEqual(result.failure, .unsupportedProtocol, "\(answer)")
            XCTAssertEqual(result.adapterState, .functional)
            XCTAssertEqual(channel.commands, ["ATDPN"])
        }
        let channel = ScriptedOEMChannel()
        channel.script["ATDPN"] = [.lines(["9"])]
        channel.reads["0100"] = .lines([Self.positive0100])
        channel.reads["222601"] = .lines([Self.single])
        let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel, requiredProtocol: .protocol9)
        XCTAssertEqual(result.adapterState, .functional)
        XCTAssertNil(result.failure)
        XCTAssertEqual(channel.commands, ["ATDPN"] + Self.setup + ["222601"] + Self.restore)
    }

    func testPartialSetupRefusalAndCancellationStillRestore() async throws {
        let batch = try Self.controlBatch()
        for cancel in [false, true] {
            let channel = ScriptedOEMChannel()
            channel.reads["0100"] = .lines([Self.positive0100])
            if cancel {
                channel.onSend = { command in
                    if command == "ATCRA 18DAF110" { withUnsafeCurrentTask { $0?.cancel() } }
                }
            } else {
                channel.script["ATCRA 18DAF110"] = [.lines(["?"])]
            }
            let result = await Task {
                await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel)
            }.value
            XCTAssertEqual(result.failure, cancel ? .cancelled : .configurationRejected(command: "ATCRA 18DAF110"))
            XCTAssertEqual(result.adapterState, .functional)
            XCTAssertEqual(channel.commands, Self.setup + (cancel ? ["ATRV"] : []) + Self.restore)
        }
    }

    func testUnfinishedPendingAndLateFinalDoNotResendOrBecomeRestoreProof() async throws {
        let batch = try Self.batch([Self.command(did: "2601", length: 1), Self.command(did: "2602", length: 1)])
        let channel = ScriptedOEMChannel()
        channel.reads["222601"] = .prompts([([Self.pending], 0.05), (nil, 0.2), ([Self.single], 0.24)])
        channel.reads["0100"] = .lines([Self.positive0100])
        let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel)
        XCTAssertEqual(result.reads.map(\.outcome), [.responsePendingOnly, .notAttempted(.streamOutOfSync)])
        XCTAssertEqual(channel.commands, Self.setup + ["222601", "ATRV"] + Self.restore)
        XCTAssertEqual(result.adapterState, .functional)
        XCTAssertTrue(channel.deliveries.contains { $0.from == "222601" && $0.to == "drain" })
    }

    func testBatchDeadlineBoundsPendingAndRestoreHasSeparateBudget() async throws {
        let batch = try Self.controlBatch()
        let channel = ScriptedOEMChannel()
        channel.reads["222601"] = .prompts([([Self.pending], 0.05), ([Self.single], 0.35)])
        channel.reads["0100"] = .lines([Self.positive0100])
        let end = channel.clock.now() + 0.60
        let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel, deadline: end)
        XCTAssertEqual(result.reads.map(\.outcome), [.responsePendingOnly])
        XCTAssertEqual(channel.listens, [end])
        let writesAfterBatch = channel.sent.filter { $0.at >= end }.map(\.command)
        XCTAssertEqual(writesAfterBatch, ["ATRV"] + Self.restore)
        XCTAssertEqual(channel.commands.filter { $0 == "222601" }.count, 1)
        XCTAssertEqual(result.adapterState, .functional)
    }

    func testAmbiguousRestoreArmsTheStrictGateAndLinkLossSkipsVerification() async throws {
        let batch = try Self.controlBatch()
        let channel = ScriptedOEMChannel()
        channel.reads["0100"] = .lines([Self.positive0100, "7E8064100BE3FA813"])
        let result = await OEMBatchExecutor(batch: batch, clock: channel.clock).run(on: channel)
        XCTAssertEqual(result.adapterState, .unresolved)
        XCTAssertTrue(channel.markedRequiringStrictRecovery)
        XCTAssertEqual(channel.commands, Self.setup + ["222601"] + Self.restore)

        let lost = ScriptedOEMChannel()
        lost.script["ATAR"] = [.error(BLEManagerError.peripheralNotConnected)]
        let interrupted = await OEMBatchExecutor(batch: batch, clock: lost.clock).run(on: lost)
        XCTAssertEqual(interrupted.failure, .linkLost)
        XCTAssertEqual(interrupted.adapterState, .unresolved)
        XCTAssertTrue(lost.markedRequiringStrictRecovery)
        XCTAssertEqual(lost.commands, Self.setup + ["222601", "ATAR"])
    }

    func testReconnectedGateRequiresFreshUnmixed29BitFunctionalProof() throws {
        let gate = OEMAddressingGate()
        let adapter = UUID()
        gate.markUnresolved(adapter, requiringStrictRecovery: true)
        gate.noteAnswered("0100", lines: [Self.positive0100], peripheral: adapter)
        XCTAssertEqual(gate.phase(of: adapter), .needsReset)
        gate.noteAnswered("ATZ", lines: ["ELM327 v2.3", "OK"], peripheral: adapter)
        XCTAssertEqual(gate.phase(of: adapter), .needsReset)
        gate.noteAnswered("ATZ", lines: ["ELM327 v2.3"], peripheral: adapter)
        for command in ["ATE0", "ATL0", "ATS0", "ATH1", "ATSP0"] {
            gate.noteAnswered(command, lines: ["OK"], peripheral: adapter)
        }
        for reply in [
            ["7E8064100BE3FA813"], ["486B104100BE3FA813B8"], ["18DAF110024100"],
            [Self.positive0100, Self.positive0100], [Self.positive0100, "7E8064100BE3FA813"],
            [Self.positive0100, "18DAF111024100"], [Self.single, Self.positive0100],
            [Self.positive0100, "18DAF210064100BE3FA813"], [Self.positive0100, "STOPPED"],
        ] {
            gate.noteAnswered("0100", lines: reply, peripheral: adapter)
            XCTAssertTrue(gate.isUnresolved(adapter), "\(reply)")
            XCTAssertThrowsError(try gate.check("010C", peripheral: adapter))
        }
        gate.noteAnswered("0100", lines: [Self.positive0100], peripheral: adapter)
        XCTAssertTrue(gate.isUnresolved(adapter), "the discovery probe cannot confirm its own protocol")
        gate.noteAnswered("ATSP7", lines: ["OK"], peripheral: adapter)
        gate.noteAnswered("ATDPN", lines: ["A6"], peripheral: adapter)
        gate.noteAnswered("0100", lines: [Self.positive0100], peripheral: adapter)
        XCTAssertTrue(gate.isUnresolved(adapter))
        gate.noteAnswered("0100", lines: ["7E8064100BE3FA813"], peripheral: adapter)
        XCTAssertTrue(gate.isUnresolved(adapter), "a conflicting report cannot override a fixed selection")
        gate.noteAnswered("ATDPN", lines: ["A7"], peripheral: adapter)
        gate.noteAnswered("0100", lines: ["SEARCHING...", Self.positive0100, "18DAF11106410080000001"], peripheral: adapter)
        XCTAssertFalse(gate.isUnresolved(adapter))
        XCTAssertNoThrow(try gate.check("010C", peripheral: adapter))
    }

    func testTransferredAdapterRecoversThroughAutomaticAndPreferredVehicleSetup() async throws {
        let batch = try Self.controlBatch()
        let cases: [(PROTOCOL, String?, String)] = [
            (.protocol6, "A6", "7E8064100BE3FA813"),
            (.protocol9, "9", Self.positive0100),
            (.protocol3, "A3", "486B104100BE3FA813BC"),
            (.protocol8, nil, "7E906410088180010"),
            (.protocol5, nil, "BUS INIT: OK\r86F17A4100BE1FB811D8"),
        ]
        for (vehicleProtocol, dpn, pids) in cases {
            let adapter = UUID()
            let gate = OEMAddressingGate()
            let honda = RecoveryWireComm(gate: gate, adapter: adapter)
            let channel = ExchangeOEMChannel(exchange: honda.exchange, wire: honda.wire, peripheral: adapter)
            channel.requireWholePrompts()
            honda.wire.respond = { command in
                switch command {
                case "ATDPN": return "A7\r>"
                case "222601": return Self.single + "\r>"
                case "ATAR": return "?\r>"
                default: return "OK\r>"
                }
            }
            let result = await OEMBatchExecutor(batch: batch).run(on: channel, requiredProtocol: .protocol7)
            XCTAssertEqual(result.adapterState, .unresolved)
            XCTAssertFalse(honda.wire.written.contains("0100"), "restore was incomplete")
            XCTAssertTrue(gate.requiresStrictRecovery(adapter))

            let reconnected = RecoveryWireComm(gate: gate, adapter: adapter)
            for command in ["0100", "010C", "0902", "ATSH 7DF"] {
                do {
                    _ = try await reconnected.sendCommand(command, retries: 1)
                    XCTFail("\(command) must be blocked before reset")
                } catch let error as OEMAddressingGateError {
                    XCTAssertEqual(error, .addressingUnresolved)
                }
            }
            XCTAssertTrue(reconnected.wire.written.isEmpty)
            reconnected.wire.respond = { command in
                switch command {
                case "ATZ": return "ATZ\r\r\nELM327 v1.4b\r\r>\r\n"
                case "ATE0": return "ATE0\rOK\r>"
                case "ATL0", "ATS0", "ATH1", "ATSP0", vehicleProtocol.cmd: return "OK\r>"
                case "0100": return pids + "\r>"
                case "ATDPN":
                    XCTAssertTrue(gate.requiresStrictRecovery(adapter), "the first automatic 0100 only discovers the bus")
                    return dpn.map { $0 + "\r>" }
                default:
                    XCTAssertFalse(gate.isUnresolved(adapter), "\(command) must wait for proof")
                    return "NO DATA\r>"
                }
            }
            let elm = ELM327(comm: reconnected)
            try await elm.adapterInitialization()
            let info = try await elm.setupVehicle(preferredProtocol: dpn == nil ? vehicleProtocol : nil)
            XCTAssertEqual(info.obdProtocol, vehicleProtocol)
            XCTAssertFalse(gate.isUnresolved(adapter))
            let discovery = dpn == nil ? [vehicleProtocol.cmd, "0100"] : ["ATSP0", "0100", "ATDPN", "0100"]
            XCTAssertEqual(Array(reconnected.wire.written.prefix(6 + discovery.count)), [
                "ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP0",
            ] + discovery)
        }
    }

    func testStrictRecoveryRejectsStaleOrDamagedProtocolEvidence() throws {
        let adapter = UUID()
        let gate = OEMAddressingGate()
        gate.markUnresolved(adapter, requiringStrictRecovery: true)
        func record(_ command: String, _ lines: [String]) {
            gate.noteWillSend(command, peripheral: adapter)
            gate.noteAnswered(command, lines: lines, peripheral: adapter)
        }
        for badReset in [["ATI", "ELM327 v1.4b"], ["ELM327 v1.4b", "OK"], ["ELM327 v1.4b STOPPED"]] {
            record("ATZ", badReset)
            XCTAssertEqual(gate.phase(of: adapter), .needsReset)
        }

        record("ATZ", ["STN2230 v5.10.1"])
        for command in ["ATE0", "ATL0", "ATS0", "ATH1", "ATSP6"] { record(command, ["OK"]) }
        XCTAssertNoThrow(try gate.check("0100", peripheral: adapter))
        // A protocol write whose answer is missing or mixed invalidates both the earlier
        // selection and its proof. Even the functional probe is blocked until selection succeeds.
        gate.noteWillSend("ATSP8", peripheral: adapter)
        XCTAssertThrowsError(try gate.check("0100", peripheral: adapter))
        gate.noteAnswered("ATSP8", lines: ["OK", Self.positive0100], peripheral: adapter)
        XCTAssertThrowsError(try gate.check("0100", peripheral: adapter))
        record("ATSP0", ["OK"])

        let can11 = "7E8064100BE3FA813"
        let legacy = "486B104100BE3FA813BC"
        for badReport in [["A0"], ["06"], ["?"], ["A6", "A7"], ["A6", Self.positive0100], ["AC"]] {
            record("ATDPN", ["A6"])
            record("ATDPN", badReport)
            record("0100", [can11])
            XCTAssertTrue(gate.isUnresolved(adapter), "\(badReport)")
        }
        record("ATDPN", ["A6"])
        for badProbe in [
            [can11, can11], [can11, legacy], [can11, Self.positive0100], [can11, "7E9064100BE"],
            [can11, "STOPPED"], ["4100BE3FA813"], ["7DF064100BE3FA813"], ["7E8054100BE3FA813"],
        ] {
            record("0100", badProbe)
            XCTAssertThrowsError(try gate.check("010C", peripheral: adapter), "\(badProbe)")
        }
        gate.restartStrictRecovery(adapter)
        XCTAssertEqual(gate.phase(of: adapter), .needsReset)
        XCTAssertThrowsError(try gate.check("0100", peripheral: adapter), "a new link cannot reuse the previous link's setup")
    }

    func testStrictLegacyRecoveryChecksHeadersAndChecksums() {
        let cases: [(PROTOCOL, String)] = [
            (.protocol1, "416B104100BE3FA81391"),
            (.protocol2, "486B104100BE3FA813FB"),
            (.protocol3, "486B104100BE3FA813BC"),
            (.protocol4, "86F17A4100BE1FB811D8"),
            (.protocol5, "86F17A4100BE1FB811D8"),
        ]
        for (vehicleProtocol, valid) in cases {
            let adapter = UUID()
            let gate = OEMAddressingGate()
            gate.markUnresolved(adapter, requiringStrictRecovery: true)
            gate.noteAnswered("ATZ", lines: ["ELM327 v1.5"], peripheral: adapter)
            for command in ["ATE0", "ATL0", "ATS0", "ATH1", vehicleProtocol.cmd] {
                gate.noteAnswered(command, lines: ["OK"], peripheral: adapter)
            }
            let wrongFrame = vehicleProtocol == .protocol1 ? cases[1].1 : cases[0].1
            for badProbe in [
                [String(valid.dropLast())], [String(valid.dropLast(2)) + "00"],
                [valid, wrongFrame], [wrongFrame], ["BUS INIT: ...ERROR", valid],
            ] {
                gate.noteAnswered("0100", lines: badProbe, peripheral: adapter)
                XCTAssertTrue(gate.isUnresolved(adapter), "\(vehicleProtocol) \(badProbe)")
            }
            gate.noteAnswered("0100", lines: [valid], peripheral: adapter)
            XCTAssertFalse(gate.isUnresolved(adapter), "\(vehicleProtocol)")
        }
    }

    func testStrictAutomaticSetupRejectsMalformedOrAmbiguousProtocolReport() async throws {
        for report in ["06", "A6\rA7"] {
            let gate = OEMAddressingGate()
            let adapter = UUID()
            gate.markUnresolved(adapter, requiringStrictRecovery: true)
            let comm = RecoveryWireComm(gate: gate, adapter: adapter)
            comm.wire.respond = { command in
                switch command {
                case "ATZ": return "ELM327 v1.4b\r>"
                case "0100": return "7E8064100BE3FA813\r>"
                case "ATDPN": return report + "\r>"
                case "ATSP1": return "?\r>"
                default: return "OK\r>"
                }
            }
            let elm = ELM327(comm: comm)
            try await elm.adapterInitialization()
            do {
                _ = try await elm.setupVehicle(preferredProtocol: nil)
                XCTFail("Automatic setup must not publish with unconfirmed protocol evidence")
            } catch {}
            XCTAssertTrue(gate.isUnresolved(adapter))
            XCTAssertEqual(Array(comm.wire.written.suffix(4)), ["ATSP0", "0100", "ATDPN", "ATSP1"])
            XCTAssertFalse(comm.wire.written.contains("0902"))
        }
    }

    func testKnownLateFrameInRecoveryProofRequiresResynchronization() async throws {
        let gate = OEMAddressingGate()
        let adapter = UUID()
        let comm = RecoveryWireComm(gate: gate, adapter: adapter)
        var returnLateFrame = true
        comm.wire.respond = { command in
            switch command {
            case "222601": return "7E8037F2278\r>"
            case "ATRV": return "14.1V\r>"
            case "ATZ": return "ELM327 v1.4b\r>"
            case "0100":
                let late = returnLateFrame ? "7E80462260101\r" : ""
                return late + Self.positive0100 + "\r>"
            default: return "OK\r>"
            }
        }
        _ = try await comm.sendCommand("222601", retries: 1)
        comm.exchange.processor.markStreamDirty()
        gate.markUnresolved(adapter, requiringStrictRecovery: true)
        for command in ["ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP7"] {
            _ = try await comm.sendCommand(command, retries: 1)
        }
        do {
            _ = try await comm.sendCommand("0100", retries: 1)
            XCTFail("The recognizable stale frame must not be filtered into a successful proof")
        } catch let error as OBDStreamError {
            XCTAssertEqual(error, .ambiguousResponse)
        }
        XCTAssertTrue(gate.isUnresolved(adapter))
        XCTAssertTrue(comm.exchange.processor.isStreamDirty)
        returnLateFrame = false
        _ = try await comm.sendCommand("0100", retries: 1)
        XCTAssertFalse(gate.isUnresolved(adapter))
        XCTAssertEqual(Array(comm.wire.written.suffix(3)), ["0100", "ATRV", "0100"])
    }
}

/// Real exchange and processor behind ELM327, with CoreBluetooth writes and notifications scripted.
final class RecoveryWireComm: CommProtocol {
    @Published var state: ConnectionState = .connectedToAdapter
    var connectionStatePublisher: Published<ConnectionState>.Publisher { $state }
    var obdDelegate: OBDServiceDelegate?
    let exchange: BLECommandExchange
    let wire: FakeAdapterWire
    let adapter: UUID
    var adapterConnection = OBDAdapterConnectionSnapshot.none

    var requiresStrictAddressingRecovery: Bool { exchange.gate.requiresStrictRecovery(adapter) }

    init(gate: OEMAddressingGate, adapter: UUID) {
        self.adapter = adapter
        let processor = OBDMessageProcessor()
        exchange = BLECommandExchange(processor: processor, gate: gate)
        wire = FakeAdapterWire(processor: processor)
        gate.restartStrictRecovery(adapter)
    }

    func sendCommand(_ command: String, retries: Int) async throws -> [String] {
        try await exchange.send(command, retries: retries, responseTimeout: 0.5) { wire.target(adapter) }
    }

    func forceAdapterReset() async throws -> Bool {
        try await exchange.forceReset(target: wire.target(adapter))
        return true
    }

    var receivedByteCount: Int? { exchange.processor.receivedByteCount }

    func disconnectPeripheral() {}
    func connectAsync(timeout: TimeInterval, peripheral: CBPeripheral?) async throws {}
    func scanForPeripherals() async throws {}
}
