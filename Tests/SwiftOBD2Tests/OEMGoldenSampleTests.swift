//
//  OEMGoldenSampleTests.swift
//  SwiftOBD2Tests
//
//  The decoder conformance sample for ChatOBD's downloaded catalog (MAX-354, plan §23 step 7).
//
//  `Fixtures/OEM/OEMGoldenSample.json` is written by ChatOBD's
//  `scripts/publish-obdb-catalog.py --golden-sample`: one recorded OBDb case per distinct signal
//  format shape (fmt keys, bit length, signedness, byte order, bit alignment, single or
//  multi-frame reply) and make of the published batch, with the slice commands those cases need.
//  The expected values are OBDb's, checked again by the publisher's Python decoder, so a
//  mismatch here means the Swift and Python decoders disagree on that shape, and the shape stays
//  out of the batch until it is explained. Test data only: no library source depends on it.
//  The publisher fixture is the batch 3 / sequence 4 output under generator rules 4. Its 69 service 21
//  cases all use 7E0 → 7E8. OEMService21TransportSample preserves three separately selected
//  OBDb recordings for transport tests, including a held Lexus IS 7E1 → 7E9 capture and the
//  held Lexus RX multi-frame capture. Each vehicle pins its upstream revision and case path.
//

@testable import SwiftOBD2
import XCTest

final class OEMGoldenSampleTests: XCTestCase {
    private static let publisherFixture = "OEMGoldenSample"
    private static let transportFixture = "OEMService21TransportSample"

    private struct Sample: Decodable {
        let formatVersion: Int
        let shapes: [String]
        let vehicles: [Vehicle]

        struct Vehicle: Decodable {
            let id: String
            let cases: [Case]
        }

        struct Case: Decodable {
            let command: String
            let response: [String]
            let expected: [String: Expected]
            /// Signals whose value OBDb clamps to a range edge; production refuses them.
            let outOfRange: [String]?
            let shapes: [String]
            /// The pinned upstream command fixture for a service 21 replay.
            let source: String?
        }

        enum Expected: Decodable {
            case number(Double)
            case text(String)

            init(from decoder: Swift.Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) {
                    self = .text(text)
                } else {
                    self = .number(try container.decode(Double.self))
                }
            }
        }
    }

    /// The sample's catalog: the published slices' commands, as one strict-loader document.
    private func sampleCatalog(_ fixture: String) throws -> OEMCatalog {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: oemFixture(fixture)) as? [String: Any])
        let catalog = try XCTUnwrap(root["catalog"])
        return try OEMCatalog(data: JSONSerialization.data(withJSONObject: catalog))
    }

    private func sampleCases(_ fixture: String) throws -> Sample {
        try JSONDecoder().decode(Sample.self, from: oemFixture(fixture))
    }

    func testEverySampledCaseDecodesToOBDbsValue() throws {
        let sample = try sampleCases(Self.publisherFixture)
        XCTAssertEqual(sample.shapes.count, 131)
        try assertReplays(sample, fixture: Self.publisherFixture, caseCount: 379, service21Count: 69,
                          targets: [.standard11Bit(request: 0x7E0, response: 0x7E8)])
    }

    func testIndependentTransportCasesDecodeToOBDbsValue() throws {
        let sample = try sampleCases(Self.transportFixture)
        let publisher = try sampleCases(Self.publisherFixture)
        XCTAssertTrue(Set(sample.shapes).isSubset(of: publisher.shapes))
        try assertReplays(sample, fixture: Self.transportFixture, caseCount: 3, service21Count: 3,
                          targets: OEMRequestPolicy.allowedService21Targets)
    }

    private func assertReplays(
        _ sample: Sample, fixture: String, caseCount: Int, service21Count: Int, targets: Set<OEMTarget>
    ) throws {
        let catalog = try sampleCatalog(fixture)
        XCTAssertTrue(catalog.rejectedCommands.isEmpty, "Every sampled command loads")
        XCTAssertEqual(sample.formatVersion, 1)
        XCTAssertFalse(sample.vehicles.isEmpty)

        var cases = 0
        var delivered = 0
        var refused = 0
        var coveredShapes = Set<String>()
        var failedShapes = Set<String>()
        var service21Targets = Set<OEMTarget>()
        var service21FrameCounts = Set<Int>()
        var service22Cases = 0
        for fixtureVehicle in sample.vehicles {
            let vehicle = try XCTUnwrap(catalog.vehicle(id: fixtureVehicle.id), "No sample vehicle \(fixtureVehicle.id)")
            for (index, testCase) in fixtureVehicle.cases.enumerated() {
                let label = "\(vehicle.id) case \(index) \(testCase.command)"
                let command = try XCTUnwrap(vehicle.commands.first { $0.id == testCase.command }, "\(label): unknown command")
                let module = try XCTUnwrap(vehicle.module(id: command.moduleID), label)
                switch command.request {
                case .service21:
                    XCTAssertNotNil(testCase.source, label)
                    XCTAssertEqual(vehicle.source.commit.count, 40, label)
                    XCTAssertFalse(testCase.expected.isEmpty, label)
                    if fixture == Self.publisherFixture {
                        XCTAssertEqual(Set(testCase.expected.keys), Set(command.signals.map(\.id)), label)
                    }
                    service21Targets.insert(module.target)
                    service21FrameCounts.insert(testCase.response.count)
                case .service22:
                    service22Cases += 1
                }
                cases += 1
                let outcome = OEMReply.outcome(lines: testCase.response, target: module.target, command: command)
                guard case let .values(values) = outcome else {
                    XCTFail("\(label): \(outcome) for \(testCase.response)")
                    failedShapes.formUnion(testCase.shapes)
                    continue
                }
                let clamped = Set(testCase.outOfRange ?? [])
                var caseFailed = false
                for (signalID, expected) in testCase.expected {
                    let key = "\(label) \(signalID)"
                    guard let decoded = values.first(where: { $0.signalID == signalID })?.value else {
                        XCTFail("\(key): no value")
                        caseFailed = true
                        continue
                    }
                    switch expected {
                    case let .text(want):
                        if decoded == .text(want) { delivered += 1 } else {
                            XCTFail("\(key): expected \(want), decoded \(decoded)")
                            caseFailed = true
                        }
                    case let .number(want):
                        if clamped.contains(signalID) {
                            // OBDb reports the range edge; production refuses it with that clamp.
                            guard case let .outOfRange(edge) = decoded, abs(edge - want) <= 1e-5 else {
                                XCTFail("\(key): OBDb clamps to \(want), so it must be refused; decoded \(decoded)")
                                caseFailed = true
                                continue
                            }
                            refused += 1
                        } else {
                            guard case let .number(got) = decoded, abs(got - want) <= 1e-5 else {
                                XCTFail("\(key): expected \(want) to be delivered, decoded \(decoded)")
                                caseFailed = true
                                continue
                            }
                            delivered += 1
                        }
                    }
                }
                if caseFailed { failedShapes.formUnion(testCase.shapes) } else { coveredShapes.formUnion(testCase.shapes) }
            }
        }
        XCTAssertEqual(failedShapes, [], "Shapes the Swift decoder disagrees on stay out of the batch")
        XCTAssertEqual(coveredShapes, Set(sample.shapes), "Every shape of the batch is sampled and agrees")
        XCTAssertEqual(cases, caseCount)
        XCTAssertEqual(cases - service22Cases, service21Count)
        XCTAssertEqual(service21Targets, targets)
        XCTAssertTrue(service21FrameCounts.contains(1))
        XCTAssertTrue(service21FrameCounts.contains { $0 > 1 })
        print("\(fixture): \(cases) cases, \(delivered) values delivered, \(refused) refused as out of range, "
              + "\(coveredShapes.count) of \(sample.shapes.count) shapes agree")
    }

    func testService21RejectsDamagedOrMismatchedReplies() throws {
        let (batch, response) = try lexusRXReplay()
        let command = batch.commands[0]
        let target = batch.module.target
        let rejected: [([String], OEMReadOutcome)] = [
            (["7E8056200050102"], .malformed(.unexpectedService)),
            (["7E8037F2231"], .malformed(.unexpectedService)),
            (["7E8037F2278"], .malformed(.unexpectedService)),
            (["7E8047F217800"], .malformed(.unexpectedService)),
            (["7E80161"], .malformed(.identifierMismatch)),
            (["7E803610612"], .malformed(.identifierMismatch)),
            (["7E803610512"], .malformed(.unexpectedLength)),
            (response.map { "7E9" + $0.dropFirst(3) }, .wrongResponder),
            ([response[0]], .malformed(.incomplete)),
            ([response[0], "7E822" + response[1].dropFirst(5)], .malformed(.corruptedFrame)),
            (response + ["BUFFER FULL"], .malformed(.corruptedFrame)),
        ]
        for (lines, outcome) in rejected {
            XCTAssertEqual(OEMReply.outcome(lines: lines, target: target, command: command), outcome, "\(lines)")
        }
        let did = OEMTestCatalog.command("E.028D", in: "test-vw")
        XCTAssertEqual(OEMReply.outcome(lines: ["7E804618D0CE2"], target: target, command: did),
                       .malformed(.unexpectedService))
    }

    func testService21RejectsAmbiguousMessageSequences() throws {
        let (batch, response) = try lexusRXReplay()
        let command = batch.commands[0]
        let target = batch.module.target
        let pending = "7E8037F2178"
        let refusal = "7E8037F2131"
        let conflicts = [refusal, "7E8056200050102", "7E8037F2231", "7E8037F2278", "7E8047F217800", "7E803610612"]
        let rejected = conflicts.flatMap { [[$0] + response, response + [$0]] } + [
            response + [pending], [refusal, pending], [refusal, refusal],
            response + response, [pending, pending] + response + response,
        ]
        for lines in rejected {
            XCTAssertEqual(OEMReply.outcome(lines: lines, target: target, command: command),
                           .malformed(.corruptedFrame), "\(lines)")
        }
    }

    func testService21RejectsOtherRespondersInAnyFrameOrder() throws {
        let (batch, response) = try lexusRXReplay()
        let foreignFrames = ["7E903610512", "7e9 03 7f 22 78", "7E92119091456145600"]
        for foreign in foreignFrames {
            for index in 0...response.count {
                var mixed = response
                mixed.insert(foreign, at: index)
                let reply = OEMReply.assess(lines: mixed, target: batch.module.target, command: batch.commands[0])
                XCTAssertEqual(reply.outcome, .malformed(.corruptedFrame), "\(mixed)")
                XCTAssertTrue(reply.requiresResynchronization, "\(mixed)")
            }
        }
    }

    func testService21PendingContinuesUnderTheSameLeaseAndRestores() async throws {
        let (batch, response) = try lexusRXReplay()
        let pending = "7E8037F2178"
        let expected = OEMReply.outcome(lines: response, target: batch.module.target, command: batch.commands[0])
        guard case .values = expected else { return XCTFail("Expected decoded catalyst values") }
        for (step, listenCount) in [
            (ScriptedOEMChannel.Step.lines(["21 05", "SEARCHING..."] + response), 0),
            (ScriptedOEMChannel.Step.lines([pending, pending] + response), 0),
            (.prompts([([pending], 0.05), ([pending], 0.20), (response, 0.30)]), 2),
        ] {
            let channel = ScriptedOEMChannel()
            channel.reads["2105"] = step
            let result = await runOEMBatch(batch, on: channel)
            XCTAssertEqual(channel.commands, ["ATSH 7E0", "2105", "ATSH 7DF", "0100"])
            XCTAssertEqual(channel.listens.count, listenCount)
            XCTAssertEqual(Set(channel.listens).count, min(listenCount, 1), "All listens share the original deadline")
            XCTAssertEqual(result.reads.map(\.outcome), [expected])
            XCTAssertEqual(result.adapterState, .functional)
            XCTAssertNil(result.failure)
        }
    }

    func testService21TerminalNegativeWithOrWithoutLeadingPendings() async throws {
        let (batch, _) = try lexusRXReplay()
        let pending = "7E8037F2178"
        let refusal = "7E8037F2131"
        for (step, listenCount) in [
            (ScriptedOEMChannel.Step.lines([refusal]), 0),
            (.lines([pending, pending, refusal]), 0),
            (.prompts([([pending, pending], 0.05), ([refusal], 0.30)]), 1),
        ] {
            let channel = ScriptedOEMChannel()
            channel.reads["2105"] = step
            let result = await runOEMBatch(batch, on: channel)
            XCTAssertEqual(channel.commands, ["ATSH 7E0", "2105", "ATSH 7DF", "0100"])
            XCTAssertEqual(channel.listens.count, listenCount)
            XCTAssertEqual(result.reads.map(\.outcome), [.negativeResponse(code: 0x31)])
            XCTAssertEqual(result.adapterState, .functional)
            XCTAssertNil(result.failure)
        }
    }

    func testService21AmbiguousPendingCannotSupplyTheNextReadsValue() async throws {
        let nextRead = OEMTestCatalog.command("E.028D", in: "test-vw")
        let (batch, response) = try lexusRXReplay(followedBy: nextRead)
        let pending = "7E8037F2178"
        let wrongServicePending = "7E8037F2278"
        let foreignPending = "7E9037F2278"
        let foreignReply = "7E903610512"
        let matchingNextRead = ["7E80562028D0CE2"]
        let cases: [(first: [String], second: [String]?, late: [String], reason: OEMMalformedReply)] = [
            (response + [pending], nil, response, .corruptedFrame),
            (response + [wrongServicePending], nil, matchingNextRead, .corruptedFrame),
            ([wrongServicePending] + response, nil, matchingNextRead, .corruptedFrame),
            ([pending], response + [pending], response, .corruptedFrame),
            ([pending], response + [wrongServicePending], matchingNextRead, .corruptedFrame),
            ([pending], [wrongServicePending] + response, matchingNextRead, .corruptedFrame),
            ([pending], [response[0]], [response[1]], .incomplete),
            (response + [foreignPending], nil, ["7E90562028D0000"], .corruptedFrame),
            ([foreignReply, pending], nil, response, .corruptedFrame),
            ([pending, foreignReply], nil, response, .corruptedFrame),
            ([pending], [foreignReply], response, .corruptedFrame),
            ([pending], response + [foreignPending], ["7E90562028D0000"], .corruptedFrame),
            ([pending], [response[0], foreignReply], [response[1]], .corruptedFrame),
        ]
        for (first, second, late, reason) in cases {
            let channel = ScriptedOEMChannel()
            var deliveries: [([String]?, TimeInterval)] = [(first, 0.05)]
            if let second { deliveries.append((second, 0.10)) }
            deliveries.append((late, 0.26))
            channel.reads["2105"] = .prompts(deliveries)
            channel.reads["22028D"] = .silence

            let result = await runOEMBatch(batch, on: channel)
            XCTAssertEqual(result.reads.map(\.outcome), [.malformed(reason), .notAttempted(.streamOutOfSync)])
            XCTAssertEqual(channel.commands, ["ATSH 7E0", "2105", "ATRV", "ATSH 7DF", "0100"])
            XCTAssertEqual(channel.listens.count, second == nil ? 0 : 1)
            XCTAssertEqual(channel.resynchronizations.map(\.wasDirty), [false, true])
            let delivery = try XCTUnwrap(channel.deliveries.first { $0.answer == .lines(late) && $0.to == "ATRV" })
            XCTAssertEqual(delivery.from, "2105")
            XCTAssertEqual(result.adapterState, .functional)
        }
    }

    func testService21AmbiguousPendingWithFailedProofLeavesAddressingUnresolved() async throws {
        let (batch, response) = try lexusRXReplay()
        for pending in ["7E8037F2278", "7E9037F2278"] {
            let channel = ScriptedOEMChannel()
            channel.reads["2105"] = .lines(response + [pending])
            channel.script["ATRV"] = [.silence]
            channel.script["ATDPN"] = [.silence]

            let result = await runOEMBatch(batch, on: channel)
            XCTAssertEqual(result.reads.map(\.outcome), [.malformed(.corruptedFrame)])
            XCTAssertEqual(channel.commands, ["ATSH 7E0", "2105", "ATRV", "ATDPN"])
            XCTAssertEqual(result.adapterState, .unresolved)
            XCTAssertTrue(channel.markedUnresolved)
        }
    }

    func testService21PendingTimeoutResynchronizesAndRestoresWithoutResending() async throws {
        let (batch, _) = try lexusRXReplay()
        let channel = ScriptedOEMChannel()
        channel.reads["2105"] = .lines(["7E8037F2178"])
        let result = await runOEMBatch(batch, on: channel)
        XCTAssertEqual(channel.commands, ["ATSH 7E0", "2105", "ATRV", "ATSH 7DF", "0100"])
        XCTAssertEqual(result.reads.map(\.outcome), [.responsePendingOnly])
        XCTAssertEqual(result.adapterState, .functional)
    }

    func testService21CancellationResynchronizesAndRestoresUnderTheLease() async throws {
        let (batch, response) = try lexusRXReplay()
        let channel = ScriptedOEMChannel()
        channel.reads["2105"] = .lines(response)
        channel.onSend = { command in
            if command == "2105" { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let result = await runOEMBatch(batch, on: channel)
        XCTAssertEqual(channel.commands, ["ATSH 7E0", "2105", "ATRV", "ATSH 7DF", "0100"])
        XCTAssertEqual(result.reads.map(\.outcome), [.notAttempted(.cancelled)])
        XCTAssertEqual(result.adapterState, .functional)
        XCTAssertEqual(result.failure, .cancelled)
    }

    func testService21WireRejectsMixedStatusAndFramesBeforeRestoring() async throws {
        let did = OEMTestCatalog.command("E.028D", in: "test-vw")
        let (batch, frames) = try lexusReplay(
            vehicleID: "lexus-ct-200h-2011", fixture: Self.publisherFixture, followedBy: did
        )
        let pending = "7E8037F2178"
        let failures = ["STOPPED", "CAN ERROR", "NO DATA", "OK", "21 05"].flatMap { status in
            [frames + [status], [pending, ">"] + frames + [status]]
        } + [
            ["NO DATA"] + frames,
            [pending, ">", "NO DATA"] + frames,
            ["21 05", "21 05"] + frames,
            ["7E903610512"] + frames,
            ["", ">"] + frames
        ]
        for lines in failures {
            let processor = OBDMessageProcessor()
            let wire = FakeAdapterWire(processor: processor)
            let exchange = BLECommandExchange(processor: processor, gate: OEMAddressingGate())
            let channel = ExchangeOEMChannel(exchange: exchange, wire: wire)
            wire.respond = { command in
                switch command {
                case "2105": return lines.joined(separator: "\r") + "\r>"
                case "ATRV": return "14.1V\r>"
                case "0100": return "7E8064100BE3FA813\r>"
                default: return "OK\r>"
                }
            }

            let result = await OEMBatchExecutor(batch: batch).run(on: channel)
            XCTAssertEqual(result.reads.map(\.outcome), [.malformed(.corruptedFrame), .notAttempted(.streamOutOfSync)],
                           "\(lines)")
            XCTAssertEqual(wire.written, ["ATSH 7E0", "2105", "ATRV", "ATSH 7DF", "0100"], "\(lines)")
            XCTAssertEqual(result.adapterState, .functional, "\(lines)")
            XCTAssertFalse(processor.isStreamDirty, "\(lines)")
        }
    }

    func testService21WireRejectsLateFramesStrippedFromInitialAndContinuationPrompts() async throws {
        let did = OEMTestCatalog.command("E.028D", in: "test-vw")
        let (batch, frames) = try lexusReplay(
            vehicleID: "lexus-ct-200h-2011", fixture: Self.publisherFixture, followedBy: did
        )
        let positive = frames.joined(separator: "\r")
        // The earlier Mode 01 request owns the late 41 05 response, even after the adapter
        // answers a probe. Removing that frame must not make this Service 21 prompt pass.
        for reply in [
            "21 05\r7E80341053C\r\(positive)\r>",
            "21 05\r7E80341053C\r>\(positive)\r>",
            "21 05\r7E8037F2178\r>7E80341053C\r\(positive)\r>"
        ] {
            let processor = OBDMessageProcessor()
            let wire = FakeAdapterWire(processor: processor)
            let exchange = BLECommandExchange(processor: processor, gate: OEMAddressingGate())
            let channel = ExchangeOEMChannel(exchange: exchange, wire: wire)
            wire.respond = { command in
                switch command {
                case "0105": return "7E8037F0178\r>"
                case "2105": return reply
                case "ATRV": return "14.1V\r>"
                case "0100": return "7E8064100BE3FA813\r>"
                default: return "OK\r>"
                }
            }
            _ = try await exchange.send("0105", retries: 1, responseTimeout: 0.4) { wire.target(channel.peripheral) }
            processor.markStreamDirty()

            let result = await OEMBatchExecutor(batch: batch).run(on: channel)
            XCTAssertEqual(result.reads.map(\.outcome), [.malformed(.corruptedFrame), .notAttempted(.streamOutOfSync)])
            XCTAssertEqual(wire.written, ["0105", "ATRV", "ATSH 7E0", "2105", "ATRV", "ATSH 7DF", "0100"])
            XCTAssertEqual(result.adapterState, .functional)
        }
    }

    func testService21WireCleanNoDataPendingAndValuesPreserveLegacyService22InTheSameBatch() async throws {
        let did = OEMTestCatalog.command("E.028D", in: "test-vw")
        let (batch, frames) = try lexusReplay(
            vehicleID: "lexus-ct-200h-2011", fixture: Self.publisherFixture, followedBy: did
        )
        let expected21 = OEMReply.outcome(lines: frames, target: batch.module.target, command: batch.commands[0])
        let expected22 = OEMReply.outcome(lines: ["7E80562028D0CE2"], target: batch.module.target, command: did)
        guard case .values = expected21, case .values = expected22 else { return XCTFail("Expected decoded values") }
        let positive = frames.joined(separator: "\r")
        let pending = "7E8037F2178"
        let cases: [(String, OEMReadOutcome, [String])] = [
            ("NO DATA\r>", .noAnswer, ["22028D"]),
            ("21 05\rNO DATA\r>", .noAnswer, ["22028D"]),
            ("21 05\rSEARCHING...\r\(positive)\r>", expected21, ["22028D"]),
            ("21 05\r\(pending)\r>\r>\(pending)\r>\(positive)\r>", expected21, ["22028D"]),
            ("\(pending)\r>NO DATA\r>", .responsePendingOnly, ["ATRV"])
        ]
        for (reply, outcome, following) in cases {
            let processor = OBDMessageProcessor()
            let wire = FakeAdapterWire(processor: processor)
            let exchange = BLECommandExchange(processor: processor, gate: OEMAddressingGate())
            let channel = ExchangeOEMChannel(exchange: exchange, wire: wire)
            wire.respond = { command in
                switch command {
                case "2105": return reply
                case "22028D": return "NO DATA\r7E80562028D0CE2\r>"
                case "ATRV": return "14.1V\r>"
                case "0100": return "7E8064100BE3FA813\r>"
                default: return "OK\r>"
                }
            }
            let result = await OEMBatchExecutor(batch: batch).run(on: channel)
            let legacyOutcome: OEMReadOutcome = following == ["22028D"] ? .noAnswer : .notAttempted(.streamOutOfSync)
            XCTAssertEqual(result.reads.map(\.outcome), [outcome, legacyOutcome], reply)
            XCTAssertEqual(wire.written, ["ATSH 7E0", "2105"] + following + ["ATSH 7DF", "0100"], reply)
            XCTAssertEqual(result.adapterState, .functional, reply)
        }
    }

    private func lexusRXReplay(followedBy nextRead: OEMCatalogCommand? = nil) throws -> (OEMReadBatch, [String]) {
        try lexusReplay(vehicleID: "lexus-rx-2013", fixture: Self.transportFixture, followedBy: nextRead)
    }

    private func lexusReplay(
        vehicleID: String, fixture: String, followedBy nextRead: OEMCatalogCommand?
    ) throws -> (OEMReadBatch, [String]) {
        let vehicle = try XCTUnwrap(try sampleCatalog(fixture).vehicle(id: vehicleID))
        let fixtureVehicle = try XCTUnwrap(try sampleCases(fixture).vehicles.first { $0.id == vehicleID })
        let testCase = try XCTUnwrap(fixtureVehicle.cases.first { $0.command == "7E0.7E8.2105" })
        let command = try XCTUnwrap(vehicle.commands.first { $0.id == testCase.command })
        guard let nextRead else {
            return (try OEMReadBatch(vehicle: vehicle, commands: [command]), testCase.response)
        }
        let mixedVehicle = OEMCatalogVehicle(
            id: vehicle.id, make: vehicle.make, model: vehicle.model, modelYear: vehicle.modelYear,
            source: vehicle.source, modules: vehicle.modules, commands: vehicle.commands + [nextRead]
        )
        return (try OEMReadBatch(vehicle: mixedVehicle, commands: [command, nextRead]), testCase.response)
    }
}
