//
//  J1979Dash2Tests.swift
//  SwiftOBD2Tests
//
//  A SAE J1979-2 (OBDonUDS) car: proof, supported data, live values, codes and freeze frames,
//  and every way a car or a cheap adapter can answer badly. No reply here was recorded from a
//  real car; the layouts and their sources are in the app repo's docs/explanation/j1979-2-plan.md.
//

import Combine
import CoreBluetooth
@testable import SwiftOBD2
import XCTest

final class J1979Dash2Tests: XCTestCase {
    private let engine = ECUAddress(raw: 0x7E8)
    private let gearbox = ECUAddress(raw: 0x7E9)

    // MARK: Detection

    func testCarThatIgnores0100IsProvenAndConnects() async throws {
        let comm = ScriptedCar()
        let sut = ELM327(comm: comm)
        comm.onSend = { if $0.hasPrefix("22") { XCTAssertTrue(sut.isTryingOnUDS) } else { XCTAssertEqual($0.hasPrefix("ATSP6"), sut.isTryingOnUDS) } }
        let info = try await sut.setupVehicle(preferredProtocol: .protocol6)

        XCTAssertFalse(sut.isTryingOnUDS)
        XCTAssertEqual(Array(comm.sent.prefix(5)), ["0100", "ATSP0", "0100", "ATSP6", "22F810"], "Classic detection comes first")
        XCTAssertEqual(comm.optional, ["ATSP6", "22F810"], "Its silence must not become the reason a connection failed")
        XCTAssertEqual(info.dialect, .onUDS)
        XCTAssertEqual(info.obdProtocol, .protocol6)
        XCTAssertEqual(info.vin, ScriptedCar.vin)
        XCTAssertEqual(info.responderHeaders, ["7E8"])
        XCTAssertEqual(info.ecuMap, [0: .engine])
        XCTAssertFalse(comm.sent.contains("ATSP1"), "The long protocol sweep isn't needed")
        XCTAssertFalse(comm.sent.contains("0902"))
    }

    func testCarThatRefuses0100IsProvenOnTheProtocolAlreadyInUse() async throws {
        let comm = ScriptedCar()
        comm.replies["0100"] = ["7E8037F0111"]
        comm.replies["ATDPN"] = ["A6"]
        for preferred in [nil, PROTOCOL.protocol6] {
            comm.sent = []
            let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: preferred)
            XCTAssertEqual(info.dialect, .onUDS)
            XCTAssertFalse(comm.sent.contains { $0.hasPrefix("ATSP") && $0 != "ATSP0" }, "\(comm.sent)")
        }
    }

    func testCarIsNotAskedWhenTheCallerKnowsItsCarsAreClassic() async throws {
        let comm = ScriptedCar()
        let service = OBDService(comm: comm, connectionType: .bluetooth)
        do {
            _ = try await service.initializeVehicle(.protocol6, mayAskOnUDS: false)
            XCTFail("Unexpected success")
        } catch {}
        XCTAssertFalse(comm.sent.contains { $0.hasPrefix("22") }, "\(comm.sent)")
    }

    func testCarOn29BitCANConnects() async throws {
        let comm = ScriptedCar(id: "18DAF110", protocolCommand: "ATSP7")
        comm.add("22F810", [0x62, 0xF8, 0x10, 0x01], id: "18DAF11D")
        comm.add("22F400", [0x62, 0xF4, 0x00, 0x00, 0x10, 0x00, 0x00], id: "18DAF11D")
        let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)

        XCTAssertEqual(info.dialect, .onUDS)
        XCTAssertEqual(info.obdProtocol, .protocol7)
        XCTAssertEqual(info.responderHeaders, ["18DAF110", "18DAF11D"])
        XCTAssertEqual(info.ecuMap?[0], .engine)
    }

    func testCodesAndFreezeFramesOn29BitCAN() async throws {
        let comm = ScriptedCar(id: "18DAF110", protocolCommand: "ATSP7")
        comm.add(ScriptedCar.stored, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x22, 0x04, 0x20, 0x00, 0x08])
        comm.add("190404200000", [0x59, 0x04, 0x04, 0x20, 0x00, 0x08, 0x00, 0x01, 0xF4, 0x05, 0x7B])
        let service = OBDService(comm: comm, connectionType: .bluetooth)
        _ = try await service.elm327.setupVehicle(preferredProtocol: .protocol6)

        let module = ECUAddress(raw: 0x18DA_F110)
        let report = try await service.scanForTroubleCodes(profile: .full)
        guard case let .responded(codes)? = report.services[.stored]?.responders?[module] else {
            return XCTFail("\(String(describing: report.services[.stored]))")
        }
        XCTAssertEqual(codes.map(\.code), ["P0420"])
        XCTAssertEqual(report.services[.pending]?.responders?[module], .responded(codes: []))
        XCTAssertFalse(report.isCleanForProfile)
        let read = try await service.readFreezeFrameOnUDS(code: "P0420", failureType: 0, address: module, record: .first)
        XCTAssertEqual(read, .frame(.init(values: [.init(pid: 0x05, data: [0x7B])], isIncomplete: false)))
    }

    /// A Tiguan-like classic car that also answers `22 F4xx` and even `22 F810`.
    func testValidClassicReplyAlwaysWins() async throws {
        let comm = ScriptedCar()
        comm.replies["0100"] = ["7E8064100BE3FA813"]
        comm.replies["ATDPN"] = ["A6"]
        for preferred in [nil, PROTOCOL.protocol6] {
            comm.sent = []
            let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: preferred)
            XCTAssertEqual(info.dialect, .classic)
            XCTAssertFalse(comm.sent.contains { $0.hasPrefix("22") || $0.hasPrefix("19") }, "\(comm.sent)")
        }
    }

    /// The first `0100` answered, the confirming ones didn't: still a classic car.
    func testOneClassicReplyDuringTheSearchRulesOutJ1979Dash2() async {
        let comm = ScriptedCar()
        comm.queued["0100"] = [["NO DATA"], ["7E8064100BE3FA813"]]
        comm.replies["ATDPN"] = ["A6"]
        await assertSetupFails(comm)
        XCTAssertEqual(comm.sent, ["0100", "ATSP0", "0100", "ATDPN", "0100"])
    }

    func testOnlyTheExactIdentificationIsProof() async {
        let notProof: [[String]] = [
            ["NO DATA"],
            ["7E8037F2231"],                 // refused
            ["7E80462F81002"],               // protocol 02, which AUTOSAR lists for classic OBD
            ["7E80362F810"],                 // no value
            ["7E80562F8100101"],             // one byte too many
            ["7E80462F40001"],               // another identifier
            ["7E80462F810"],                 // declares more than it carries
            ["7E80462F81001", "7E8037F2231"], // contradicts itself
            ["7280462F81001"],               // not an OBD response id
            ["62F81001"],                    // no header at all
            ["CAN ERROR"],
        ]
        for reply in notProof {
            let comm = ScriptedCar()
            comm.replies["22F810"] = reply
            await assertSetupFails(comm, "\(reply)")
        }
    }

    func testAnsweringF400AloneIsNotProof() async {
        let comm = ScriptedCar()
        comm.replies["22F810"] = nil
        await assertSetupFails(comm)
        XCTAssertFalse(comm.sent.contains("22F400"))
    }

    func testBusyIdentificationIsAskedAgain() async throws {
        let comm = ScriptedCar()
        comm.queued["22F810"] = [["7E8037F2221"], ["7E8037F2221"]]
        let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(info.dialect, .onUDS)
        XCTAssertEqual(comm.sent.filter { $0 == "22F810" }.count, 3)
    }

    func testProvenCarWithoutSupportedDataFailsLoudly() async {
        let comm = ScriptedCar()
        comm.replies["22F400"] = ["7E80562F400BE3F"]
        await assertSetupFails(comm)
    }

    func testReconnectingToAClassicCarForgetsTheDialect() async throws {
        let comm = ScriptedCar()
        let sut = ELM327(comm: comm)
        _ = try await sut.setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(sut.dialect, .onUDS)
        XCTAssertEqual(sut.expectedRespondersOnUDS, [engine])

        // The same adapter object, now plugged into a classic car, with and without a reset.
        comm.replies["0100"] = ["7E8064100BE3FA813"]
        comm.replies["ATDPN"] = ["A6"]
        comm.sent = []
        let classic = try await sut.setupVehicle(preferredProtocol: .protocol6)
        XCTAssertEqual(classic.dialect, .classic)
        XCTAssertEqual(sut.dialect, .classic)
        XCTAssertTrue(sut.expectedRespondersOnUDS.isEmpty)
        XCTAssertFalse(comm.sent.contains { $0.hasPrefix("22") }, "\(comm.sent)")

        comm.replies["0100"] = nil
        let again = try await sut.setupVehicle(preferredProtocol: .protocol6)
        XCTAssertEqual(again.dialect, .onUDS)
        sut.resetState()
        XCTAssertEqual(sut.dialect, .classic)
        XCTAssertTrue(sut.expectedRespondersOnUDS.isEmpty)
    }

    /// Every unanswered `0100` costs a Bluetooth timeout here, the worst case. The app gives a
    /// connection 20 seconds, and 15 more once the car is being asked about J1979-2.
    func testWorstCaseDetectionLeavesTimeForTheRestOfTheConnection() async throws {
        for (id, select) in [("7E8", "ATSP6"), ("18DAF110", "ATSP7")] {
            let comm = ScriptedCar(id: id, protocolCommand: select)
            comm.timesOut = ["0100"]
            _ = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
            XCTAssertLessThan(comm.virtualSeconds - comm.virtualSecondsOnUDS, 14, "\(select)")
            XCTAssertLessThan(comm.virtualSecondsOnUDS, 5, "\(select)")
        }
    }

    /// A classic car whose first `0100` fails is found by the automatic search, as before. Even one
    /// that answers `22 F8 10` like a J1979-2 car is never asked.
    func testAClassicCarThatMissesTheFirstRequestStaysClassic() async throws {
        for firstFailures in [["NO DATA"], ["UNABLE TO CONNECT"]] {
            let comm = ScriptedCar()
            comm.replies["0100"] = ["7E8064100BE3FA813"]
            comm.replies["ATDPN"] = ["A6"]
            comm.queued["0100"] = [firstFailures]
            let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
            XCTAssertEqual(info.dialect, .classic)
            XCTAssertFalse(comm.sent.contains { $0.hasPrefix("22") || $0 == "ATSP6" || $0 == "ATSP7" }, "\(comm.sent)")
        }
    }

    /// A car that answers the question with anything else is on that protocol; the next one isn't
    /// tried, and a "pending" answer isn't waited for twice.
    func testAnAnswerThatIsNoProofEndsTheQuestion() async {
        for reply in ["7E8037F2231", "7E8037F2278"] {
            let comm = ScriptedCar()
            comm.replies["22F810"] = [reply]
            await assertSetupFails(comm)
            XCTAssertEqual(comm.sent.filter { $0 == "22F810" }.count, 1)
            XCTAssertFalse(comm.sent.contains("ATSP7"))
        }
    }

    /// Another connection attempt takes the adapter over while an older one is asking. The older
    /// one must not send another protocol command, claim the dialect or keep the longer limit.
    func testAnOlderAttemptStopsAskingOnceANewerOneTakesOver() async {
        // Silence, "busy" (which would be repeated) and proof.
        for reply in [nil, ["7E8037F2221"], ["7E80462F81001"]] {
            let comm = ScriptedCar()
            comm.replies["22F810"] = reply
            let sut = ELM327(comm: comm)
            comm.onSend = { if $0 == "22F810" { comm.adapterConnection = .init(attempt: 2, peripheralID: nil) } }
            do {
                _ = try await sut.setupVehicle(preferredProtocol: .protocol6)
                XCTFail("The older attempt must fail")
            } catch {}
            XCTAssertEqual(comm.sent, ["0100", "ATSP0", "0100", "ATSP6", "22F810"])
            XCTAssertEqual(sut.dialect, .classic)
            XCTAssertTrue(sut.expectedRespondersOnUDS.isEmpty)
            XCTAssertFalse(sut.isTryingOnUDS)
        }
    }

    /// Nothing at all is asked when the takeover came during the classic search.
    func testATakeoverDuringTheClassicSearchSkipsTheQuestion() async {
        let comm = ScriptedCar()
        comm.onSend = { if $0 == "ATSP0" { comm.adapterConnection = .init(attempt: 2, peripheralID: nil) } }
        await assertSetupFails(comm)
        XCTAssertEqual(comm.sent, ["0100", "ATSP0", "0100"])
    }

    /// An adapter that takes seconds for each command doesn't hold up the classic error.
    func testTheQuestionHasOneTimeLimit() async {
        let comm = ScriptedCar()
        comm.replies["22F810"] = nil
        comm.delays["ATSP6"] = 5
        await assertSetupFails(comm)
        XCTAssertEqual(comm.sent.last, "ATSP6")
    }

    // MARK: Supported data and VIN

    func testPagesAreFollowedOnlyWhileACarSaysThereIsAnother() async throws {
        let comm = ScriptedCar()
        let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(comm.sent.filter { $0.hasPrefix("22F4") }, ["22F400", "22F420"])
        let supported = Set(info.supportedPIDs ?? [])
        XCTAssertTrue(supported.isSuperset(of: [.mode1(.rpm), .mode1(.speed), .mode1(.coolantTemp), .mode1(.fuelLevel)]))
        XCTAssertFalse(supported.contains(.mode1(.status)), "F401 has no confirmed layout")
        XCTAssertFalse(supported.contains(.mode1(.pidsB)))
    }

    func testAPageThatNeverArrivesMarksTheListPartial() async throws {
        let whole = try await ELM327(comm: ScriptedCar()).setupVehicle(preferredProtocol: nil)
        XCTAssertNil(whole.isSupportedDataPartial)

        let lost = ScriptedCar()
        lost.replies["22F420"] = nil
        let info = try await ELM327(comm: lost).setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(info.isSupportedDataPartial, true)
        XCTAssertEqual(info.supportedPIDs?.contains(.mode1(.rpm)), true)

        let oneOfTwo = ScriptedCar()
        oneOfTwo.add("22F400", [0x62, 0xF4, 0x00, 0x00, 0x10, 0x00, 0x01], id: "7E9")
        let second = try await ELM327(comm: oneOfTwo).setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(second.isSupportedDataPartial, true, "The gearbox announced a page only the engine sent")

        let provedOnly = ScriptedCar()
        provedOnly.add("22F810", [0x62, 0xF8, 0x10, 0x01], id: "7E9")
        let third = try await ELM327(comm: provedOnly).setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(third.isSupportedDataPartial, true, "The gearbox never listed its data")
    }

    func testDamagedVINIsNoVIN() {
        func vin(_ payload: [UInt8]) -> String? {
            J1979Dash2Reply.vin(J1979Dash2Reply.read(MOCKComm.canLines(payload), for: .vin, family: .can11))
        }
        let good = Array(ScriptedCar.vin.utf8)
        XCTAssertEqual(vin([0x62, 0xF8, 0x02] + good), ScriptedCar.vin)
        XCTAssertNil(vin([0x62, 0xF8, 0x02] + good.dropLast()))
        XCTAssertNil(vin([0x62, 0xF8, 0x02, 0x01] + good))
        XCTAssertNil(vin([0x62, 0xF8, 0x02] + good.dropLast() + [0x00]))
        XCTAssertNil(vin([0x62, 0xF1, 0x90] + good))
    }

    func testVINRepliesAreKeptOutOfLogs() {
        let lines = MOCKComm.canLines([0x62, 0xF8, 0x02] + Array(ScriptedCar.vin.utf8))
        XCTAssertTrue(OBDWireLog.isIdentifying(command: nil, lines: lines))
        XCTAssertTrue(OBDWireLog.isIdentifying(command: "22F802", lines: ["NO DATA"]))
        XCTAssertTrue(OEMRequestPolicy.deniedDataIdentifiers.contains(0xF802))
    }

    // MARK: Live data

    func testLiveValuesUseTheClassicCommands() async throws {
        let (service, comm) = try await connectedService()
        comm.add("22F40C", [0x62, 0xF4, 0x0C, 0x1A, 0xF8])
        comm.add("22F405", [0x62, 0xF4, 0x05, 0x7B])
        let values = try await service.requestPIDs([.mode1(.rpm), .mode1(.coolantTemp), .mode1(.speed)], unit: .metric)
        XCTAssertEqual(values[.mode1(.rpm)]?.value, 1726)
        XCTAssertEqual(values[.mode1(.coolantTemp)]?.value, 83)
        XCTAssertNil(values[.mode1(.speed)], "A silent value is missing, never zero")
        XCTAssertFalse(comm.sent.contains { $0.hasPrefix("01") && $0 != "0100" })
    }

    func testValueOfTheWrongLengthOrIdentifierIsDropped() async throws {
        let (service, comm) = try await connectedService()
        for reply in [["7E80462F40C1A"], ["7E80662F40C1AF800"], ["7E80562F40D1AF8"], ["7E8037F2222"]] {
            comm.replies["22F40C"] = reply
            let values = try await service.requestPIDs([.mode1(.rpm)], unit: .metric)
            XCTAssertTrue(values.isEmpty, "\(reply)")
        }
    }

    func testALiveValueIsWaitedForAfterPendingAndAskedAgainAfterBusy() async throws {
        let (service, comm) = try await connectedService()
        comm.replies["22F40C"] = ["7E8037F2278"]
        comm.late["22F40C"] = ["7E80562F40C1AF80000"]
        comm.queued["22F405"] = [["7E8037F2221"]]
        comm.replies["22F405"] = ["7E80462F4057B"]
        comm.sent = []
        let values = try await service.requestPIDs([.mode1(.rpm), .mode1(.coolantTemp)], unit: .metric, retries: 1)
        XCTAssertEqual(values[.mode1(.rpm)]?.value, 1726)
        XCTAssertEqual(values[.mode1(.coolantTemp)]?.value, 83)
        XCTAssertEqual(comm.sent, ["22F40C", "22F405", "22F405"])
        XCTAssertTrue(comm.listenDeadlines["22F40C", default: []].allSatisfy { $0 <= 0.6 }, "Slow values must not stall a round")
        XCTAssertEqual(comm.listenDeadlines["22F810"]?.allSatisfy { $0 <= 1.5 }, true, "With 1.5 s for the first answer, 3 s in all")
        _ = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(comm.listenDeadlines[ScriptedCar.stored], [8])
    }

    func testRawCommandsCanOnlyRead() async throws {
        let (service, comm) = try await connectedService()
        func send(_ message: String) async -> [Error?] {
            var errors: [Error?] = []
            for overload in 0 ..< 3 {
                do {
                    switch overload {
                    case 0: _ = try await service.sendCommandInternal(message, retries: 1)
                    case 1: _ = try await service.sendCommandInternal(message, retries: 1, responseTimeout: 1)
                    default: _ = try await service.sendCommandInternal(
                        message, retries: 1, responseTimeout: 1, continueListeningWhile: { _ in false }, listenDeadline: 1)
                    }
                    errors.append(nil)
                } catch { errors.append(error) }
            }
            return errors
        }
        comm.sent = []
        for write in ["04", "14FFFF33", "14 FF FF 33", "2EF19001", "3101FF00", "1003", "1101", "85 02", "STPX D:14FFFF33",
                      "ATI\r14FFFF33", "22F40C\r04", "22F40C\n04", "", "03",
                      "22F40CF802", "ATFCSD14FFFF33", "ATSH7E0", "ATZ"] {
            for error in await send(write) {
                guard case let OBDServiceError.commandFailed(_, underlying)? = error, underlying is OBDRawCommandRefusedError else {
                    XCTFail("\(write): \(String(describing: error))"); continue
                }
            }
        }
        XCTAssertEqual(comm.sent, [], "Nothing may leave the phone")
        for read in ["ATRV", "AT@1", "STI", "0100", "22F501", "191A92"] { _ = await send(read) }
        XCTAssertEqual(comm.sent.count, 18)
    }

    func testNothingAnsweringIsNoDataNotAnEmptySuccess() async throws {
        let (service, _) = try await connectedService()
        do {
            _ = try await service.requestPIDs([.mode1(.rpm), .mode1(.speed)], unit: .metric)
            XCTFail("Expected no data")
        } catch OBDServiceError.commandFailed(_, BLEManagerError.noData) {}
    }

    func testClassicOnlyCommandsAreNotSent() async throws {
        let (service, comm) = try await connectedService()
        comm.sent = []
        for command in [OBDCommand.mode9(.VIN), .mode6(.MIDS_A), .mode3(.GET_DTC), .mode1(.status)] {
            guard case .failure(.noData) = try await service.sendCommand(command) else { return XCTFail("\(command)") }
        }
        XCTAssertEqual(comm.sent, [])
    }

    // MARK: Codes

    func testAllThreeListsKeepTheFailureType() async throws {
        let (service, comm) = try await connectedService()
        comm.add(ScriptedCar.stored, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x00, 0x2F, 0x02, 0xC1, 0x00, 0x87, 0x08])
        comm.add(ScriptedCar.pending, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x22, 0x01, 0x71, 0x15, 0x04])
        comm.add(ScriptedCar.permanent, [0x59, 0x55, 0x33, 0xFF, 0x04, 0x04, 0x20, 0x00, 0x20])
        let report = try await service.scanForTroubleCodes(profile: .full)

        XCTAssertEqual(report.observations.map(\.code), ["P0420", "U0100", "P0171", "P0420"])
        XCTAssertEqual(report.observations.map(\.failureType), [0x00, 0x87, 0x15, 0x00])
        XCTAssertEqual(report.observations.map(\.kind), [.stored, .stored, .pending, .permanent])
        XCTAssertTrue(report.isCoverageComplete)
        XCTAssertEqual(report.statusRead, .unsupportedFormat)
        XCTAssertFalse(comm.sent.contains { ["03", "07", "0A", "0101", "22F401", "22F501"].contains($0) })
    }

    func testEmptyListsAreClean() async throws {
        let (service, _) = try await connectedService()
        let report = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertTrue(report.isCleanForProfile)
    }

    func testSilenceAndRefusalAreNeverClean() {
        XCTAssertEqual(codes(["NO DATA"]), .noResponse)
        XCTAssertEqual(codes([]), .noResponse)
        XCTAssertEqual(codes(["7E8037F1912"]), answered(.negativeResponse(.subFunctionNotSupported)))
        XCTAssertEqual(codes(["7E8037F1978"]), answered(.negativeResponse(.responsePending)))
        XCTAssertEqual(codes(["7E8037F2212"]), .invalidResponse, "A refusal of another request")
        XCTAssertEqual(codes(["7E8024300"]), answered(.malformed), "A classic clean answer")
    }

    func testDamagedListsAreNeverClean() {
        let damaged: [(String, [UInt8])] = [
            ("header cut", [0x59, 0x42, 0x33, 0xFF, 0xFF]),
            ("another group", [0x59, 0x42, 0xD0, 0xFF, 0xFF, 0x04]),
            ("empty, unknown format", [0x59, 0x42, 0x33, 0xFF, 0xFF, 0xFF]),
            ("empty, truck format", [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x02]),
            ("confirmed state not tracked", [0x59, 0x42, 0x33, 0xF7, 0xFF, 0x04]),
            ("emissions class not tracked", [0x59, 0x42, 0x33, 0xFF, 0xE0, 0x04]),
            ("record cut", [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x00]),
            ("empty record", [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00]),
            ("code that isn't confirmed", [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x00, 0x04]),
            ("code of another class", [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x04, 0x04, 0x20, 0x00, 0x08]),
        ]
        for (name, payload) in damaged {
            XCTAssertEqual(codes(MOCKComm.canLines(payload)), answered(.malformed), name)
        }
    }

    func testLostOrShuffledFramesAreDamage() {
        let whole = MOCKComm.canLines([0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04]
            + (0 ..< 4).flatMap { [0x02, 0x04, 0x20 + UInt8($0), 0x00, 0x08] })
        XCTAssertEqual(whole.count, 4)
        XCTAssertEqual(codes(whole).responders?[engine]?.codes.count, 4)
        XCTAssertEqual(codes([whole[0], whole[1], whole[2]]), answered(.malformed))
        XCTAssertEqual(codes([whole[0], whole[1], whole[3]]), answered(.malformed))
        XCTAssertEqual(codes([whole[0], whole[2], whole[1], whole[3]]), answered(.malformed))
        XCTAssertEqual(codes([whole[1], whole[2], whole[3]]), answered(.malformed))
        XCTAssertEqual(codes([whole[0], whole[1], String(whole[2].dropLast()), whole[3]]), answered(.malformed))
        XCTAssertEqual(codes(["7E81006594233FFFF04"]), answered(.malformed), "Six bytes never need a first frame")
    }

    func testPermanentListNeedsNoStatusBit() {
        let lines = MOCKComm.canLines([0x59, 0x55, 0x33, 0x00, 0x04, 0x04, 0x20, 0x00, 0x00])
        let result = J1979Dash2Reply.codes(lines, service: .permanent, family: .can11)
        XCTAssertEqual(result.responders?[engine]?.codes.map(\.code), ["P0420"])
    }

    func testPendingAnswerIsWaitedForAndNeverAskedTwice() async throws {
        let (service, comm) = try await connectedService()
        comm.replies[ScriptedCar.stored] = ["7E8037F1978"]
        comm.late[ScriptedCar.stored] = MOCKComm.canLines([0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x00, 0x08])
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(report.observations.map(\.code), ["P0420"])
        XCTAssertEqual(comm.sent.filter { $0 == ScriptedCar.stored }.count, 1)
    }

    func testPendingAnswerThatNeverComesIsIncomplete() async throws {
        let (service, comm) = try await connectedService()
        comm.replies[ScriptedCar.stored] = ["7E8037F1978"]
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertFalse(report.isCleanForProfile)
        XCTAssertFalse(report.isCoverageComplete)
        XCTAssertEqual(comm.sent.filter { $0 == ScriptedCar.stored }.count, 1)
    }

    func testBusyModuleIsNotAskedAgainWhileAnotherOwesItsAnswer() async throws {
        let (service, comm) = try await connectedService()
        comm.replies[ScriptedCar.stored] = ["7E8037F1921", "7E9037F1978"]
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertFalse(report.isCoverageComplete)
        XCTAssertEqual(comm.sent.filter { $0 == ScriptedCar.stored }.count, 1)
    }

    func testBusyRetryKeepsTwoFailureTypesOfOneCode() async throws {
        let (service, comm) = try await connectedService()
        let first = MOCKComm.canLines([0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x00, 0x08])
        let second = MOCKComm.canLines([0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x11, 0x08])
        comm.queued[ScriptedCar.stored] = [first + ["7E9037F1921"]]
        comm.replies[ScriptedCar.stored] = second
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(report.observations.map(\.failureType), [0x00, 0x11])
    }

    /// The gearbox answered at connection, then a cheap adapter dropped its replies.
    func testModuleThatGoesSilentMakesACleanListIncomplete() async throws {
        let comm = ScriptedCar()
        comm.add("22F400", [0x62, 0xF4, 0x00, 0x00, 0x10, 0x00, 0x00], id: "7E9")
        let (service, _) = try await connectedService(comm)
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)

        XCTAssertEqual(report.services[.stored]?.responders?[engine], .responded(codes: []))
        XCTAssertEqual(report.services[.stored]?.responders?[gearbox], .noResponse)
        XCTAssertFalse(report.isCleanForProfile)
        XCTAssertFalse(report.isCoverageComplete)
    }

    /// The gearbox proved the dialect too, but its list of supported data got lost.
    func testModuleHeardOnlyInTheProofStillCounts() async throws {
        let comm = ScriptedCar()
        comm.add("22F810", [0x62, 0xF8, 0x10, 0x01], id: "7E9")
        let (service, _) = try await connectedService(comm)
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(report.services[.stored]?.responders?[gearbox], .noResponse)
        XCTAssertFalse(report.isCleanForProfile)
    }

    /// The gearbox missed the proof and the first page, then answered the second one.
    func testModuleHeardOnlyOnALaterPageStillCounts() async throws {
        let comm = ScriptedCar()
        comm.add("22F420", [0x62, 0xF4, 0x20, 0x80, 0x00, 0x00, 0x00], id: "7E9")
        let service = OBDService(comm: comm, connectionType: .bluetooth)
        let info = try await service.elm327.setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(info.isSupportedDataPartial, true)
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(report.services[.stored]?.responders?[gearbox], .noResponse)
        XCTAssertFalse(report.isCleanForProfile)
    }

    func testBusyRepeatOfTheSupportedListKeepsTheFirstAnswer() async throws {
        let comm = ScriptedCar()
        comm.queued["22F400"] = [["7E80762F400BE3FA813", "7E9037F2221"]]
        comm.replies["22F400"] = ["7E90762F40000100000"]
        let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: nil)
        XCTAssertEqual(info.responderHeaders, ["7E8", "7E9"])
        XCTAssertEqual(info.supportedPIDs?.contains(.mode1(.rpm)), true)
    }

    func testModuleFirstHeardOnALaterListWasSilentOnTheEarlierOnes() async throws {
        let (service, comm) = try await connectedService()
        comm.add(ScriptedCar.pending, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04], id: "7E9")
        let report = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertEqual(report.services[.stored]?.responders?[gearbox], .noResponse)
        XCTAssertEqual(report.services[.pending]?.responders?[gearbox], .responded(codes: []))
        XCTAssertEqual(report.services[.permanent]?.responders?[gearbox], .noResponse)
        XCTAssertFalse(report.isCleanForProfile)
    }

    /// The gearbox wasn't heard at setup, reported a fault once, then went quiet.
    func testAModuleThatReportedAFaultIsExpectedByLaterScans() async throws {
        let (service, comm) = try await connectedService()
        comm.add(ScriptedCar.stored, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x22, 0x04, 0x20, 0x00, 0x08], id: "7E9")
        _ = try await service.scanForTroubleCodes(profile: .full)
        comm.replies[ScriptedCar.stored]?.removeAll { $0.hasPrefix("7E9") }

        let second = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertEqual(second.services[.stored]?.responders?[gearbox], .noResponse)
        XCTAssertFalse(second.isCleanForProfile)
        // A new connection starts over: it may be another car.
        _ = try await service.elm327.setupVehicle(preferredProtocol: .protocol6)
        XCTAssertEqual(service.elm327.expectedRespondersOnUDS, [engine])
    }

    /// The gearbox's fault arrives next to the engine's "busy", and the repeat is unreadable.
    func testAFaultBeforeADamagedRepeatIsStillExpectedLater() async throws {
        let (service, comm) = try await connectedService()
        comm.queued[ScriptedCar.stored] = [
            ["7E8037F1921"] + MOCKComm.canLines([0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x22, 0x04, 0x20, 0x00, 0x08], id: "7E9"),
            ["AMBIGUOUS"],
        ]
        _ = try await service.scanForTroubleCodes(profile: .full)
        let second = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertEqual(second.services[.stored]?.responders?[gearbox], .noResponse)
        XCTAssertFalse(second.isCleanForProfile)
    }

    /// Clean, then "pending" with no answer on the repeat another module's "busy" caused.
    func testAnEmptyListDoesNotStandWhileItsModuleOwesANewerAnswer() async throws {
        let (service, comm) = try await connectedService()
        let clean = "7E8065942 33FFFF04".replacingOccurrences(of: " ", with: "")
        comm.queued[ScriptedCar.stored] = [[clean, "7E9037F1921"], ["7E8037F1978", "7E9037F1921"]]
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(report.services[.stored]?.responders?[engine], .negativeResponse(.responsePending))
        XCTAssertFalse(report.isCleanForProfile)
        XCTAssertFalse(report.isCoverageComplete)
        XCTAssertEqual(comm.sent.filter { $0 == ScriptedCar.stored }.count, 2, "No third request while an answer is owed")
    }

    func testAnEmptyListDoesNotOutliveADamagedNewerOne() async throws {
        let (service, comm) = try await connectedService()
        comm.queued[ScriptedCar.stored] = [["7E806594233FFFF04", "7E9037F1921"]]
        comm.replies[ScriptedCar.stored] = ["7E8037F1978", "7E805594233FFFF", "7E906594233FFFF04"]
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertEqual(report.services[.stored]?.responders?[engine], .malformed)
        XCTAssertEqual(report.services[.stored]?.responders?[gearbox], .responded(codes: []))
        XCTAssertFalse(report.isCleanForProfile)
    }

    /// Another module's answer to the proof request says nothing about a classic car's scan.
    func testAFailedProofLeavesNoTraceOnAClassicScan() async throws {
        let comm = ScriptedCar()
        comm.replies = [
            "ATDPN": ["A6"], "22F810": ["7E90462F81002"],
            "0101": ["7E8064101000 76500".replacingOccurrences(of: " ", with: "")], "03": ["7E8024300"],
        ]
        let service = OBDService(comm: comm, connectionType: .bluetooth)
        do {
            _ = try await service.elm327.setupVehicle(preferredProtocol: .protocol6)
            XCTFail("Nothing proved a dialect")
        } catch {}
        XCTAssertTrue(comm.sent.contains("22F810"))
        // The ignition comes on and the same adapter object connects again.
        comm.replies["0100"] = ["7E8064100BE3FA813"]
        let info = try await service.elm327.setupVehicle(preferredProtocol: .protocol6)
        XCTAssertEqual(info.dialect, .classic)
        XCTAssertTrue(service.elm327.expectedRespondersOnUDS.isEmpty)
        let report = try await service.scanForTroubleCodes(profile: .storedOnly)
        XCTAssertTrue(report.isCleanForProfile)
    }

    func testReadsNeverChangeWhichModulesAreExpected() async throws {
        let (service, comm) = try await connectedService()
        comm.add("22F40C", [0x62, 0xF4, 0x0C, 0x1A, 0xF8], id: "7EA")
        _ = try await service.requestPIDs([.mode1(.rpm)], unit: .metric)
        _ = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertEqual(service.elm327.expectedRespondersOnUDS, [engine])
    }

    func testMixedModulesKeepTheirOwnOutcome() {
        let result = codes(
            MOCKComm.canLines([0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04, 0x02, 0x04, 0x20, 0x00, 0x08])
                + ["7E9037F1922", "7EA0659", "7EB03594200"]
        )
        let responders = result.responders
        XCTAssertEqual(responders?[engine]?.codes.map(\.code), ["P0420"])
        XCTAssertEqual(responders?[gearbox], .negativeResponse(.conditionsNotCorrect))
        XCTAssertEqual(responders?[ECUAddress(raw: 0x7EA)], .malformed)
        XCTAssertEqual(responders?[ECUAddress(raw: 0x7EB)], .malformed)
    }

    // MARK: Clearing and manufacturer data

    func testClearingSendsNothing() async throws {
        let (service, comm) = try await connectedService()
        comm.sent = []
        do {
            try await service.clearTroubleCodes()
            XCTFail("Clearing must stay off")
        } catch is OBDClearUnsupportedError {}
        XCTAssertEqual(comm.sent, [])
    }

    func testEveryRequestIsARead() {
        let code = J1979Dash2Code(code: "P0420", failureType: 0)!
        let requests: [J1979Dash2Request] = [
            .protocolIdentification, .vin, .currentData(pid: 0x0C), .codes(.stored), .codes(.pending),
            .codes(.permanent), .freezeFrame(code, .first), .freezeFrame(code, .latest),
        ]
        XCTAssertEqual(requests.map(\.wire), [
            "22F810", "22F802", "22F40C", "1942330802", "1942330402", "195533", "190404200000", "1904042000F0",
        ])
        XCTAssertTrue(requests.allSatisfy { [0x19, 0x22].contains($0.service) })
    }

    // MARK: Freeze frames

    func testFreezeFrameIsReadFromTheModuleThatReportedTheCode() async throws {
        let (service, comm) = try await connectedService()
        comm.add("190404200000", [0x59, 0x04, 0x04, 0x20, 0x00, 0x08, 0x00, 0x02, 0xF4, 0x05, 0x7B, 0xF4, 0x0C, 0x1A, 0xF8])
        comm.add("190404200000", [0x59, 0x04, 0x04, 0x20, 0x00, 0x08, 0x00, 0x01, 0xF4, 0x05, 0x28], id: "7E9")
        let read = try await service.readFreezeFrameOnUDS(code: "P0420", failureType: 0, address: engine, record: .first)
        XCTAssertEqual(read, .frame(.init(values: [.init(pid: 0x05, data: [0x7B]), .init(pid: 0x0C, data: [0x1A, 0xF8])], isIncomplete: false)))
        let missing = try await service.readFreezeFrameOnUDS(
            code: "P0420", failureType: 0, address: ECUAddress(raw: 0x7EA), record: .first)
        XCTAssertEqual(missing, .noResponse)
        // "No frame", then "pending" on the repeat another module's "busy" caused: unknown, not absent.
        comm.queued["190404200000"] = [["7E806590404200008", "7E9037F1921"]]
        comm.replies["190404200000"] = ["7E8037F1978", "7E9037F1912"]
        let owed = try await service.readFreezeFrameOnUDS(code: "P0420", failureType: 0, address: engine, record: .first)
        XCTAssertEqual(owed, .refused(.responsePending))
        let silent = try await service.readFreezeFrameOnUDS(code: "P0420", failureType: 0, address: engine, record: .latest)
        XCTAssertEqual(silent, .noResponse)
    }

    func testFreezeFrameLayouts() {
        typealias Value = J1979Dash2FreezeFrame.Value
        func decode(_ bytes: [UInt8]) -> J1979Dash2FreezeFrameRead { J1979Dash2FreezeFrame.decode(bytes, record: .first) }
        func frame(_ values: [Value], incomplete: Bool = false) -> J1979Dash2FreezeFrameRead {
            .frame(J1979Dash2FreezeFrame(values: values, isIncomplete: incomplete))
        }
        let coolant = Value(pid: 0x05, data: [0x7B])
        XCTAssertEqual(decode([0x08]), .notStored)
        XCTAssertEqual(decode([]), .unreadable)
        // One or two trim banks, told apart because only one split uses every byte.
        XCTAssertEqual(decode([0x08, 0x00, 0x02, 0xF4, 0x06, 0x80, 0xF4, 0x05, 0x7B]), frame([.init(pid: 0x06, data: [0x80]), coolant]))
        XCTAssertEqual(decode([0x08, 0x00, 0x02, 0xF4, 0x06, 0x80, 0x81, 0xF4, 0x05, 0x7B]), frame([.init(pid: 0x06, data: [0x80, 0x81]), coolant]))
        // An identifier of unknown length hides itself and everything after it.
        XCTAssertEqual(decode([0x08, 0x00, 0x03, 0xF4, 0x05, 0x7B, 0xF4, 0xF3, 0x01, 0x02, 0xF4, 0x0D, 0x10]), frame([coolant], incomplete: true))
        // The second value is cut off, so F4 could be a second bank or the next identifier.
        XCTAssertEqual(decode([0x08, 0x00, 0x02, 0xF4, 0x06, 0x80, 0xF4, 0x24, 0x00, 0x01]), .unreadable)
        XCTAssertEqual(decode([0x08, 0x00, 0x03, 0xF4, 0x05, 0x7B, 0xF4, 0x06, 0x80, 0xF4, 0x24, 0x00, 0x01]), frame([coolant], incomplete: true))
        // F4F4 could be the end of a second bank plus coolant, or an identifier nobody can size.
        XCTAssertEqual(decode([0x08, 0x00, 0x02, 0xF4, 0x06, 0x80, 0xF4, 0xF4, 0x05, 0x7B]), .unreadable)
        // Another record, a count or length that doesn't fit: nothing can be trusted.
        XCTAssertEqual(decode([0x08, 0xF0, 0x01, 0xF4, 0x05, 0x7B]), .unreadable)
        XCTAssertEqual(decode([0x08, 0x00, 0x02, 0xF4, 0x05, 0x7B]), .unreadable)
        XCTAssertEqual(decode([0x08, 0x00, 0x01, 0xF4, 0x0C, 0x1A]), .unreadable)
        XCTAssertEqual(decode([0x08, 0x00, 0x00]), .unreadable)
    }

    // MARK: Demo car

    func testMockCarWorksFromEndToEnd() async throws {
        let service = OBDService(comm: MOCKComm(), connectionType: .demo)
        XCTAssertTrue(service.setMockDialect(.onUDS))
        let info = try await service.startConnection()
        XCTAssertEqual(info.dialect, .onUDS)
        XCTAssertEqual(info.vin?.count, 17)
        let values = try await service.requestPIDs([.mode1(.rpm), .mode1(.speed)], unit: .metric)
        XCTAssertEqual(values.count, 2)
        let report = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertEqual(report.observations.map(\.code), ["P0104", "U0207"])
        XCTAssertTrue(report.isCoverageComplete)
        let frame = try await service.readFreezeFrameOnUDS(code: "P0104", failureType: 0, address: engine, record: .first)
        guard case let .frame(values) = frame else { return XCTFail("\(frame)") }
        XCTAssertEqual(values.values.map(\.pid), [0x05, 0x0C, 0x0D])
        service.setMockDTCScenario(.clean)
        let clean = try await service.scanForTroubleCodes(profile: .full)
        XCTAssertTrue(clean.isCleanForProfile)
    }

    func testInfoSavedBeforeTheDialectStillDecodes() throws {
        let info = try JSONDecoder().decode(OBDInfo.self, from: Data(#"{"vin":"TEST"}"#.utf8))
        XCTAssertNil(info.dialect)
    }

    // MARK: Helpers

    private func codes(_ lines: [String]) -> DTCServiceResult {
        J1979Dash2Reply.codes(lines, service: .stored, family: .can11)
    }

    private func answered(_ outcome: DTCResponderOutcome) -> DTCServiceResult {
        .answered(DTCResponders([engine: outcome])!)
    }

    private func connectedService(_ comm: ScriptedCar = ScriptedCar()) async throws -> (OBDService, ScriptedCar) {
        let service = OBDService(comm: comm, connectionType: .bluetooth)
        _ = try await service.elm327.setupVehicle(preferredProtocol: nil)
        return (service, comm)
    }

    private func assertSetupFails(_ comm: ScriptedCar, _ message: String = "", line: UInt = #line) async {
        do {
            let info = try await ELM327(comm: comm).setupVehicle(preferredProtocol: .protocol6)
            XCTFail("Connected as \(String(describing: info.dialect)) \(message)", line: line)
        } catch {}
    }
}

/// A J1979-2 car behind an adapter. Silence throws, as on the real transports.
private final class ScriptedCar: CommProtocol {
    static let vin = "TESTVEHXCLE000001"
    static let stored = "1942330802"
    static let pending = "1942330402"
    static let permanent = "195533"

    @Published var connectionState: ConnectionState = .connectedToAdapter
    var connectionStatePublisher: Published<ConnectionState>.Publisher { $connectionState }
    var obdDelegate: OBDServiceDelegate?

    var replies: [String: [String]] = [:]
    /// Answers used up in order before `replies`.
    var queued: [String: [[String]]] = [:]
    /// What arrives while the adapter keeps listening after "response pending".
    var late: [String: [String]] = [:]
    var timesOut: Set<String> = []
    /// Attempts that time out before the car answers normally.
    var timeoutsLeft: [String: Int] = [:]
    /// The wait after "pending" each request allowed.
    var listenDeadlines: [String: [TimeInterval]] = [:]
    var sent: [String] = []
    /// The commands sent as optional ones.
    var optional: [String] = []
    var onSend: (String) -> Void = { _ in }
    var adapterConnection = OBDAdapterConnectionSnapshot(attempt: 1, peripheralID: nil)
    /// Real seconds a command takes.
    var delays: [String: Double] = [:]
    /// What the exchange would have cost on Bluetooth: 3 s and a pause per timeout.
    var virtualSeconds = 0.0
    /// The part of it spent on service 22, choosing its protocol included.
    var virtualSecondsOnUDS = 0.0
    private var responseTimeout: TimeInterval?

    private let id: String
    private let protocolCommand: String
    private var selected = "ATSP0"

    init(id: String = "7E8", protocolCommand: String = "ATSP6") {
        self.id = id
        self.protocolCommand = protocolCommand
        add("22F810", [0x62, 0xF8, 0x10, 0x01])
        add("22F802", [0x62, 0xF8, 0x02] + Array(Self.vin.utf8))
        add("22F400", [0x62, 0xF4, 0x00, 0xBE, 0x3F, 0xA8, 0x13])
        add("22F420", [0x62, 0xF4, 0x20, 0x90, 0x02, 0x00, 0x00])
        add(Self.stored, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04])
        add(Self.pending, [0x59, 0x42, 0x33, 0xFF, 0xFF, 0x04])
        add(Self.permanent, [0x59, 0x55, 0x33, 0xFF, 0x04])
    }

    /// Sets one module's answer, keeping the other modules'.
    func add(_ command: String, _ payload: [UInt8], id: String? = nil) {
        let id = id ?? self.id
        replies[command, default: []].removeAll { $0.hasPrefix(id) }
        replies[command, default: []] += MOCKComm.canLines(payload, id: id)
    }

    func sendCommand(_ command: String, retries: Int) async throws -> [String] {
        sent.append(command)
        onSend(command)
        if let delay = delays[command] { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        let started = virtualSeconds
        defer { if command.hasPrefix("22") || ["ATSP6", "ATSP7"].contains(command) { virtualSecondsOnUDS += virtualSeconds - started } }
        for _ in 0 ..< retries where timeoutsLeft[command, default: 0] > 0 {
            timeoutsLeft[command]! -= 1
            virtualSeconds += 3.25
            if timeoutsLeft[command] == 0 { throw BLEManagerError.timeout }
        }
        if command.hasPrefix("ATSP") {
            virtualSeconds += 0.1
            selected = command
            return ["OK"]
        }
        if timesOut.contains(command) {
            virtualSeconds += Double(retries) * ((responseTimeout ?? 3) + 0.25)
            throw BLEManagerError.timeout
        }
        virtualSeconds += 0.5
        if queued[command]?.isEmpty == false {
            let next = queued[command]!.removeFirst()
            if next == ["NO DATA"] { throw BLEManagerError.noData }
            if next == ["AMBIGUOUS"] { throw OBDStreamError.ambiguousResponse }
            return next
        }
        // Nobody hears a request sent on the wrong protocol. A car that answered `0100` is on
        // the right one already.
        let isHeard = selected == protocolCommand || replies["0100"] != nil || command.hasPrefix("AT")
        guard isHeard, let reply = replies[command], reply != ["NO DATA"] else { throw BLEManagerError.noData }
        return reply
    }

    func sendCommandTransaction(
        _ command: String, retries: Int, shouldContinueListening: @escaping @Sendable ([String]) -> Bool,
        listenDeadline: TimeInterval
    ) async throws -> [String] {
        listenDeadlines[command, default: []].append(listenDeadline)
        let lines = try await sendCommand(command, retries: retries)
        return shouldContinueListening(lines) ? lines + (late[command] ?? []) : lines
    }

    func sendCommandTransaction(
        _ command: String, retries: Int, responseTimeout: TimeInterval?,
        shouldContinueListening: @escaping @Sendable ([String]) -> Bool, listenDeadline: TimeInterval
    ) async throws -> [String] {
        self.responseTimeout = responseTimeout
        defer { self.responseTimeout = nil }
        return try await sendCommandTransaction(
            command, retries: retries, shouldContinueListening: shouldContinueListening, listenDeadline: listenDeadline)
    }

    func sendOptionalCommand(_ command: String) async throws -> [String] {
        optional.append(command)
        return try await sendCommand(command, retries: 1)
    }

    func sendOptionalCommandTransaction(
        _ command: String, responseTimeout: TimeInterval?,
        shouldContinueListening: @escaping @Sendable ([String]) -> Bool, listenDeadline: TimeInterval
    ) async throws -> [String] {
        optional.append(command)
        return try await sendCommandTransaction(
            command, retries: 1, responseTimeout: responseTimeout,
            shouldContinueListening: shouldContinueListening, listenDeadline: listenDeadline)
    }

    func disconnectPeripheral() { connectionState = .disconnected }
    func connectAsync(timeout _: TimeInterval, peripheral _: CBPeripheral?) async throws {}
    func scanForPeripherals() async throws {}
}
