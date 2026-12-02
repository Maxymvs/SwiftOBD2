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
//

@testable import SwiftOBD2
import XCTest

final class OEMGoldenSampleTests: XCTestCase {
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
    private func sampleCatalog() throws -> OEMCatalog {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: oemFixture("OEMGoldenSample")) as? [String: Any])
        let catalog = try XCTUnwrap(root["catalog"])
        return try OEMCatalog(data: JSONSerialization.data(withJSONObject: catalog))
    }

    func testEverySampledCaseDecodesToOBDbsValue() throws {
        let catalog = try sampleCatalog()
        XCTAssertTrue(catalog.rejectedCommands.isEmpty, "Every sampled command loads")
        let sample = try JSONDecoder().decode(Sample.self, from: oemFixture("OEMGoldenSample"))
        XCTAssertEqual(sample.formatVersion, 1)
        XCTAssertFalse(sample.vehicles.isEmpty)

        var cases = 0
        var delivered = 0
        var refused = 0
        var coveredShapes = Set<String>()
        var failedShapes = Set<String>()
        for fixtureVehicle in sample.vehicles {
            let vehicle = try XCTUnwrap(catalog.vehicle(id: fixtureVehicle.id), "No sample vehicle \(fixtureVehicle.id)")
            for (index, testCase) in fixtureVehicle.cases.enumerated() {
                let label = "\(vehicle.id) case \(index) \(testCase.command)"
                let command = try XCTUnwrap(vehicle.commands.first { $0.id == testCase.command }, "\(label): unknown command")
                let module = try XCTUnwrap(vehicle.module(id: command.moduleID), label)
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
        print("OEM golden sample: \(cases) cases, \(delivered) values delivered, \(refused) refused as out of range, "
              + "\(coveredShapes.count) of \(sample.shapes.count) shapes agree")
    }
}
