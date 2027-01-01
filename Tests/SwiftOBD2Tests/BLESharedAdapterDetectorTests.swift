import XCTest
@testable import SwiftOBD2

final class BLESharedAdapterDetectorTests: XCTestCase {
    private let adapter = UUID()

    func testAdapterConnectedBeforeWeConnectIsShared() {
        var detector = BLESharedAdapterDetector()
        detector.willConnect(to: adapter, isSystemConnected: false, isOwnLink: false, now: 0)
        XCTAssertFalse(detector.isShared)
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 10)
        XCTAssertTrue(detector.isShared)
        // The other app left.
        detector.willConnect(to: adapter, isSystemConnected: false, isOwnLink: false, now: 20)
        XCTAssertFalse(detector.isShared)
    }

    func testOurOwnLinkIsNeverTakenForAnotherApp() {
        var detector = BLESharedAdapterDetector()
        detector.willConnect(to: adapter, isSystemConnected: false, isOwnLink: false, now: 0)
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: true, now: 10)
        XCTAssertFalse(detector.isShared, "our link is still open or closing")
        detector.ownLinkEnded(adapter, now: 20)
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 20.3)
        XCTAssertFalse(detector.isShared, "iOS may not have dropped our link yet")
        XCTAssertTrue(detector.isUnclear, "or another app joined while we were connected: no forced reset")
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 23)
        XCTAssertTrue(detector.isShared, "the first automatic retry, 3 s later, can tell")
        XCTAssertFalse(detector.isUnclear)

        detector.ownLinkEnded(adapter, now: 30)
        detector.willConnect(to: adapter, isSystemConnected: false, isOwnLink: false, now: 30.3)
        XCTAssertFalse(detector.isShared || detector.isUnclear, "not listed: nobody else, reset allowed")
    }

    func testAnImmediateRetryKeepsWhatWasKnown() {
        var detector = BLESharedAdapterDetector()
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 0)
        detector.ownLinkEnded(adapter, now: 5)
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 5.3)
        XCTAssertTrue(detector.isShared)
        detector.willConnect(to: UUID(), isSystemConnected: true, isOwnLink: true, now: 6)
        XCTAssertFalse(detector.isShared, "says nothing about a different adapter")
    }

    func testARestoredLinkAndAnotherAdaptersLateDisconnect() {
        var detector = BLESharedAdapterDetector()
        detector.ownLinkEnded(adapter, now: 5) // Restored by iOS: `willConnect` never saw it.
        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 5.3)
        XCTAssertFalse(detector.isShared)

        detector.willConnect(to: adapter, isSystemConnected: true, isOwnLink: false, now: 10)
        detector.ownLinkEnded(UUID(), now: 11)
        XCTAssertTrue(detector.isShared)
    }

    func testReportSavedByAnOlderBuildStillDecodes() throws {
        let report = BLECompatibilityReport(binding: nil, stage: .failed, subscription: .confirmed,
                                            failure: .adapterResponseTimedOut)
        let data = try JSONEncoder().encode(report)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sharedWithAnotherApp"))
        XCTAssertNil(try JSONDecoder().decode(BLECompatibilityReport.self, from: data).sharedWithAnotherApp)
    }
}
