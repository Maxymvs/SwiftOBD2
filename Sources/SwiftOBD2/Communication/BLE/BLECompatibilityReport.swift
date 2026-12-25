import Foundation

public enum BLECompatibilityStage: String, Codable, Equatable, Sendable {
    case discovery
    case gattResolved
    case subscription
    case adapterIdentification
    case adapterConfiguration
    case adapterValidated
    case vehicleProbe
    case compatible
    case failed
    case disconnected
}

public enum BLESubscriptionStatus: String, Codable, Equatable, Sendable {
    case notRequested
    case pending
    case confirmed
    case failed
}

/// Redacted failure categories suitable for app diagnostics. Associated raw
/// errors, peripheral identifiers, adapter responses, and vehicle data stay out
/// of this boundary.
public enum BLECompatibilityFailure: String, Codable, Equatable, Sendable {
    case transportUnavailable
    case unsupportedGATT
    case ambiguousGATT
    case notificationSubscriptionFailed
    case adapterIdentificationRejected
    case adapterConfigurationRejected
    case adapterResponseTimedOut
    case vehicleECUUnavailable
    case writeFailed
    case writeTimedOut
    case cancelled
    case disconnected
}

/// Fences async stage updates so an earlier connection attempt cannot replace
/// the report for a newer attempt.
final class BLECompatibilityAttemptFence {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func begin() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        return generation
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == candidate
    }
}

enum BLECompatibilityResetPolicy {
    static func shouldRecordDisconnected(
        preservedAttempt: UInt64?,
        currentAttempt: UInt64
    ) -> Bool {
        preservedAttempt != currentAttempt
    }
}

/// Only fixed setup commands and bounded outcomes can cross the diagnostics boundary.
public struct AdapterSetupFailure: LocalizedError, Codable, Equatable, Sendable {
    public enum Command: String, Codable, CaseIterable, Sendable {
        case reset = "ATZ"
        case echo = "ATE0"
        case lineFeeds = "ATL0"
        case spaces = "ATS0"
        case headers = "ATH1"
        case automaticProtocol = "ATSP0"
    }

    public enum Reason: String, Codable, Sendable {
        case unexpectedReply = "Unexpected reply"
        case noData = "No data"
        case timeout = "Timed out"
        case write = "Write failed"
        case disconnected = "Disconnected"
        case transport = "Communication interrupted"
    }

    public let command: Command
    public let reason: Reason
    public let elapsedMilliseconds: Int
    public let attempt: Int

    public var errorDescription: String? {
        "\(command.rawValue) setup failed (\(reason.rawValue), attempt \(attempt), \(elapsedMilliseconds) ms)"
    }
}

/// Latest compatibility attempt exposed to the host app. This is a value
/// snapshot: callers cannot mutate it and it contains no device or vehicle ID.
public struct BLECompatibilityReport: Codable, Equatable, Sendable {
    public let profileID: String?
    public let profileVersion: Int?
    public let source: BLEAdapterProfileSource?
    public let stage: BLECompatibilityStage
    public let subscription: BLESubscriptionStatus
    public let failure: BLECompatibilityFailure?
    public let setupFailure: AdapterSetupFailure?
    public let capturedAt: Date

    public init(
        profileID: String?,
        profileVersion: Int?,
        source: BLEAdapterProfileSource?,
        stage: BLECompatibilityStage,
        subscription: BLESubscriptionStatus,
        failure: BLECompatibilityFailure?,
        setupFailure: AdapterSetupFailure? = nil,
        capturedAt: Date = Date()
    ) {
        self.profileID = profileID
        self.profileVersion = profileVersion
        self.source = source
        self.stage = stage
        self.subscription = subscription
        self.failure = failure
        self.setupFailure = setupFailure
        self.capturedAt = capturedAt
    }
}

extension BLECompatibilityReport {
    init(
        binding: BLEAdapterBinding?,
        stage: BLECompatibilityStage,
        subscription: BLESubscriptionStatus,
        failure: BLECompatibilityFailure? = nil,
        setupFailure: AdapterSetupFailure? = nil,
        capturedAt: Date = Date()
    ) {
        self.init(
            profileID: binding?.profile.id,
            profileVersion: binding?.profile.version,
            source: binding?.source,
            stage: stage,
            subscription: subscription,
            failure: failure,
            setupFailure: setupFailure,
            capturedAt: capturedAt
        )
    }
}
