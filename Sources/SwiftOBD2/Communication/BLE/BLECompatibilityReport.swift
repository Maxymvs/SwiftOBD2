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
    /// Bytes the adapter had sent on this connection: a silent adapter from a flooded one.
    public let receivedBytes: Int?
    /// The failure came after setup had already forced a reset and started over.
    public let afterForcedReset: Bool?

    /// Whether a forced reset may get past this: the link works, but the adapter answered
    /// nothing usable. A failed write or a lost link needs a new connection instead.
    var mayClearWithReset: Bool {
        switch reason {
        case .timeout, .unexpectedReply, .noData, .transport: return true
        case .write, .disconnected: return false
        }
    }

    public init(
        command: Command, reason: Reason, elapsedMilliseconds: Int, attempt: Int,
        receivedBytes: Int? = nil, afterForcedReset: Bool? = nil
    ) {
        self.command = command
        self.reason = reason
        self.elapsedMilliseconds = elapsedMilliseconds
        self.attempt = attempt
        self.receivedBytes = receivedBytes
        self.afterForcedReset = afterForcedReset
    }

    public var errorDescription: String? {
        var details = "\(reason.rawValue), attempt \(attempt), \(elapsedMilliseconds) ms"
        if let receivedBytes { details += ", \(receivedBytes) bytes" }
        if afterForcedReset == true { details += ", after reset" }
        return "\(command.rawValue) setup failed (\(details))"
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
    /// True when another app on this iPhone was probably connected to the adapter too. See
    /// `BLESharedAdapterDetector`.
    public let sharedWithAnotherApp: Bool?
    public let capturedAt: Date

    public init(
        profileID: String?,
        profileVersion: Int?,
        source: BLEAdapterProfileSource?,
        stage: BLECompatibilityStage,
        subscription: BLESubscriptionStatus,
        failure: BLECompatibilityFailure?,
        setupFailure: AdapterSetupFailure? = nil,
        sharedWithAnotherApp: Bool? = nil,
        capturedAt: Date = Date()
    ) {
        self.profileID = profileID
        self.profileVersion = profileVersion
        self.source = source
        self.stage = stage
        self.subscription = subscription
        self.failure = failure
        self.setupFailure = setupFailure
        self.sharedWithAnotherApp = sharedWithAnotherApp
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
        sharedWithAnotherApp: Bool? = nil,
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
            sharedWithAnotherApp: sharedWithAnotherApp,
            capturedAt: capturedAt
        )
    }
}
