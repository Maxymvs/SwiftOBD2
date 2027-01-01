// MARK: - ELM327 Class Documentation

/// `Author`: Kemo Konteh
/// The `ELM327` class provides a comprehensive interface for interacting with an ELM327-compatible
/// OBD-II adapter. It handles adapter setup, vehicle connection, protocol detection, and
/// communication with the vehicle's ECU.
///
/// **Key Responsibilities:**
/// * Manages communication with a BLE OBD-II adapter
/// * Automatically detects and establishes the appropriate OBD-II protocol
/// * Sends commands to the vehicle's ECU
/// * Parses and decodes responses from the ECU
/// * Retrieves vehicle information (e.g., VIN)
/// * Monitors vehicle status and retrieves diagnostic trouble codes (DTCs)

import Combine
import CoreBluetooth
import Foundation
import OSLog

enum ELM327Error: Error, LocalizedError {
    case noProtocolFound
    /// A CAN vehicle answered `0100` but not with the legacy `41 00`, e.g. a negative response.
    /// The bus is up but standard OBD-II Mode 01 isn't spoken, so probing other protocols is
    /// pointless. The J1979-2 proof request was sent too and wasn't answered as J1979-2.
    case unsupportedDiagnosticDialect
    case invalidResponse(message: String)
    case ignitionOff
    case invalidProtocol
    case timeout
    case connectionFailed(reason: String)
    case unknownError

    var errorDescription: String? {
        switch self {
        case .noProtocolFound:
            return "No compatible OBD protocol found."
        case .unsupportedDiagnosticDialect:
            return "The vehicle responded but doesn't support standard OBD-II requests."
        case let .invalidResponse(message):
            return "Invalid response received: \(message)"
        case .ignitionOff:
            return "Vehicle ignition is off."
        case .invalidProtocol:
            return "Invalid or unsupported OBD protocol."
        case .timeout:
            return "Operation timed out."
        case let .connectionFailed(reason):
            return "Connection failed: \(reason)"
        case .unknownError:
            return "An unknown error occurred."
        }
    }
}

/// Clearing codes isn't available on this car's diagnostic dialect. Nothing was sent.
public struct OBDClearUnsupportedError: Error, LocalizedError, Equatable {
    public init() {}
    public var errorDescription: String? { "Clearing codes isn't supported on this vehicle yet." }
}

class ELM327 {
    //    private var obdProtocol: PROTOCOL = .NONE
    var canProtocol: CANProtocol?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.example.com", category: "ELM327")
    private var comm: CommProtocol

    private var cancellables = Set<AnyCancellable>()

    weak var obdDelegate: OBDServiceDelegate? {
        didSet {
            comm.obdDelegate = obdDelegate
        }
    }

    /// Internal accessor for the communication manager (used by OBDService pass-throughs)
    var commManager: CommProtocol {
        get { comm }
        set { comm = newValue }
    }

    /// Whether the transport is redacting its wire log (``CommProtocol/isWireRedactionHeld``).
    var isWireRedactionHeld: Bool { comm.isWireRedactionHeld }

    /// `lines` as an upper-layer log may show them: in full unless the transport holds redaction.
    func replyLogText(_ lines: [String]) -> String {
        OBDReplyLogText.render(lines, redactionHeld: isWireRedactionHeld)
    }

    private var r100: [String] = []

    /// The raw lines of the most recent `0100` probe, valid or not.
    private var lastProbeResponse: [String] = []

    /// Which diagnostic language the connected car proved. Every read below branches on it.
    private(set) var dialect: OBDDialect = .classic

    /// The modules of a J1979-2 car that proved the dialect, listed their data or answered a code
    /// list on this connection. One that says nothing to a code request leaves the scan incomplete.
    /// Empty on classic cars.
    private(set) var expectedRespondersOnUDS: Set<ECUAddress> = []

    func expectRespondersOnUDS(_ addresses: some Sequence<ECUAddress>) { expectedRespondersOnUDS.formUnion(addresses) }

    /// True from the moment classic detection has failed and the car is asked about J1979-2 until
    /// setup ends. The app reads it from another task, to give only such a connection more time.
    var isTryingOnUDS: Bool { onUDSSetupLock.withLock { setupTryingOnUDS != nil } }
    private let onUDSSetupLock = NSLock()
    /// The setup that is asking. An older setup that ends late never clears a newer one's.
    private var setupTryingOnUDS: UUID?

    /// What came back when the car answered `0100` but not as a classic car, in a form that is safe
    /// to keep: never enough to identify the car. Nil when the last setup didn't end that way.
    private(set) var refusedProbeReply: String? {
        get { refusedReplyLock.withLock { refusedReply } }
        set { refusedReplyLock.withLock { refusedReply = newValue } }
    }
    private let refusedReplyLock = NSLock()
    private var refusedReply: String?

    /// A valid `41 00` was seen during detection, so the car is classic whatever else fails.
    private var sawClassicReply = false

    /// The vehicle the current session is talking to (its VIN when the adapter gave us one).
    var vehicleIdentifier: String?

    /// Identity of the current connection, regenerated on every reset.
    ///
    /// Stands in for the VIN when the adapter never gave us one, so advisory evidence gathered
    /// from a VIN-less vehicle can never be attributed to the *next* VIN-less vehicle.
    private var connectionSessionID = UUID()

    /// The scope advisory unsupported-service evidence is keyed by: the VIN when known — shared
    /// across reconnects to the same car — otherwise this connection's session id.
    var dtcEvidenceScope: String {
        if let vin = vehicleIdentifier, !vin.isEmpty {
            return DTCUnsupportedServiceKey.vin(vin)
        }
        return DTCUnsupportedServiceKey.session(connectionSessionID)
    }

    /// Advisory record of terminal service-not-supported refusals (D10). Injectable; never
    /// consulted to suppress a request.
    var unsupportedServiceStore: DTCUnsupportedServiceStore = InMemoryDTCUnsupportedServiceStore()

    var connectionState: ConnectionState = .disconnected {
        didSet {
            obdDelegate?.connectionStateChanged(state: connectionState)
        }
    }

    init(comm: CommProtocol) {
        self.comm = comm
        setupConnectionStateSubscriber()
    }

    private func setupConnectionStateSubscriber() {
        comm.connectionStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.connectionState = state
                self?.obdDelegate?.connectionStateChanged(state: state)
                self?.logger.debug("Connection state updated: \(state.description)")
            }
            .store(in: &cancellables)
    }

    // MARK: - Adapter and Vehicle Setup

    /// Sets up the vehicle connection, including automatic protocol detection.
    /// - Parameter preferedProtocol: An optional preferred protocol to attempt first.
    /// - Returns: A tuple containing the established OBD protocol and the vehicle's VIN (if available).
    /// - Throws:
    ///     - `SetupError.noECUCharacteristic` if the required OBD characteristic is not found.
    ///     - `SetupError.invalidResponse(message: String)` if the adapter's response is unexpected.
    ///     - `SetupError.noProtocolFound` if no compatible protocol can be established.
    ///     - `SetupError.adapterInitFailed` if initialization of adapter failed.
    ///     - `SetupError.timeout` if a response times out.
    ///     - `SetupError.peripheralNotFound` if the peripheral could not be found.
    ///     - `SetupError.ignitionOff` if the vehicle's ignition is not on.
    ///     - `SetupError.invalidProtocol` if the protocol is not recognized.
    /// - Parameter mayAskOnUDS: Whether a car that fails as a classic car may be asked about J1979-2.
    ///   False when the caller knows its cars are classic: a failed connection then ends at once.
    func setupVehicle(preferredProtocol: PROTOCOL?, mayAskOnUDS: Bool = true) async throws -> OBDInfo {
        //        var obdProtocol: PROTOCOL?
        let setup = UUID()
        defer { onUDSSetupLock.withLock { if setupTryingOnUDS == setup { setupTryingOnUDS = nil } } }
        let detectedProtocol = try await detectProtocol(
            preferredProtocol: preferredProtocol, mayAskOnUDS: mayAskOnUDS, setup: setup
        )
        guard !comm.requiresStrictAddressingRecovery else {
            throw OEMAddressingGateError.addressingUnresolved
        }

        //        guard let obdProtocol = detectedProtocol else {
        //            throw SetupError.noProtocolFound
        //        }

        //        self.obdProtocol = obdProtocol
        // Unmapped protocols (the user-configurable CAN protocols B/C) fail loudly here instead
        // of leaving a silent `nil` parser that only surfaces as an unrelated parse failure.
        canProtocol = try detectedProtocol.parserImplementation()

        if dialect == .onUDS { return try await setupVehicleOnUDS(detectedProtocol) }

        let vin = await requestVin()
        vehicleIdentifier = vin

        //        try await setHeader(header: "7E0")

        let supportedPIDs = await getSupportedPIDs()

        // An empty parse means no ECU produced a decodable 0100 answer; connecting anyway would
        // report a vehicle with nothing it can do.
        guard let messages = try canProtocol?.parse(r100), !messages.isEmpty else {
            throw ELM327Error.invalidResponse(message: "Invalid response to 0100")
        }

        let ecuMap = populateECUMap(messages)

        connectionState = .connectedToVehicle
        return OBDInfo(
            vin: vin,
            supportedPIDs: supportedPIDs,
            obdProtocol: detectedProtocol,
            ecuMap: ecuMap,
            responderHeaders: OBDInfo.responderHeaders(from: r100, obdProtocol: detectedProtocol),
            dialect: .classic
        )
    }

    private func setupVehicleOnUDS(_ detectedProtocol: PROTOCOL) async throws -> OBDInfo {
        let vin = await requestVinOnUDS()
        vehicleIdentifier = vin

        let support = await supportOnUDS()
        try Task.checkCancellation()
        guard !support.responders.isEmpty else {
            throw ELM327Error.invalidResponse(message: "Invalid response to 22F400")
        }
        expectRespondersOnUDS(support.allResponders)

        connectionState = .connectedToVehicle
        return OBDInfo(
            vin: vin,
            supportedPIDs: support.commands,
            obdProtocol: detectedProtocol,
            ecuMap: Self.ecuMapOnUDS(support.responders),
            responderHeaders: OBDInfo.responderHeaders(of: support.responders, obdProtocol: detectedProtocol),
            dialect: .onUDS,
            isSupportedDataPartial: support.isComplete ? nil : true
        )
    }

    // MARK: - Protocol Selection

    /// Detects the protocol the way classic cars need it, and only when that has failed asks the
    /// car whether it speaks J1979-2. A classic car that connects never notices the question, and
    /// one that doesn't still fails with its own error.
    private func detectProtocol(preferredProtocol: PROTOCOL?, mayAskOnUDS: Bool, setup: UUID) async throws -> PROTOCOL {
        let connection = comm.adapterConnection
        dialect = .classic
        sawClassicReply = false
        expectedRespondersOnUDS = []
        lastProbeResponse = []
        refusedProbeReply = nil
        do {
            return try await detectClassicProtocol(preferredProtocol: preferredProtocol)
        } catch {
            try Self.rethrowCancellation(error)
            // A setup whose link was replaced has nothing to say about the newer one.
            if case ELM327Error.unsupportedDiagnosticDialect = error, comm.adapterConnection == connection {
                refusedProbeReply = OBDReplyLogText.outline(lastProbeResponse, redactionHeld: isWireRedactionHeld)
            }
            // A newer connection attempt may have taken the adapter over meanwhile.
            guard mayAskOnUDS, !sawClassicReply, comm.adapterConnection == connection else { throw error }
            onUDSSetupLock.withLock { setupTryingOnUDS = setup }
            guard let found = try await detectOnUDS(
                busAnswered: Self.containsFrame(lastProbeResponse), on: connection
            ), comm.adapterConnection == connection else { throw error }
            dialect = .onUDS
            return found
        }
    }

    /// Detects the appropriate OBD protocol by attempting preferred and fallback protocols.
    /// - Parameter preferredProtocol: An optional preferred protocol to attempt first.
    /// - Returns: The detected `PROTOCOL`.
    /// - Throws: `ELM327Error` if detection fails.
    private func detectClassicProtocol(preferredProtocol: PROTOCOL?) async throws -> PROTOCOL {
        logger.info("Starting protocol detection...")

        if let protocolToTest = preferredProtocol {
            logger.info("Attempting preferred protocol: \(protocolToTest.description)")
            if comm.requiresStrictAddressingRecovery {
                // The caller's hint is not adapter evidence. Acknowledge the actual selection
                // so the first functional probe can finish recovery, just as in the manual sweep.
                _ = try await okResponse(protocolToTest.cmd)
            }
            if await testProtocol(protocolToTest) {
                return protocolToTest
            }
            try Task.checkCancellation()
            if protocolToTest.isCAN, Self.containsFrame(lastProbeResponse) {
                throw ELM327Error.unsupportedDiagnosticDialect
            }
            // One automatic negotiation within the caller's connection budget. Never
            // run the long manual sweep after a preferred-protocol failure.
            return try await detectProtocolAutomatically()
        }
        do {
            return try await detectProtocolAutomatically()
        } catch ELM327Error.unsupportedDiagnosticDialect {
            throw ELM327Error.unsupportedDiagnosticDialect
        } catch {
            try Task.checkCancellation()
            return try await detectProtocolManually()
        }
    }

    /// Attempts to detect the OBD protocol automatically.
    /// - Returns: The detected protocol, or nil if none could be found.
    /// - Throws: Various setup-related errors.
    private func detectProtocolAutomatically() async throws -> PROTOCOL {
        _ = try await okResponse("ATSP0")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        lastProbeResponse = []
        lastProbeResponse = try await sendCommand("0100")
        if Self.isClassicReply(lastProbeResponse) { sawClassicReply = true }

        let obdProtocolNumber = try await sendCommand("ATDPN")

        let obdProtocol: PROTOCOL?
        if comm.requiresStrictAddressingRecovery {
            let answer = BLECommandExchange.answerLines(to: "ATDPN", from: obdProtocolNumber)
            obdProtocol = OEMAddressingGate.reportedProtocol(answer) ?? nil
        } else {
            obdProtocol = Self.protocolNumber(from: obdProtocolNumber)
        }
        guard let obdProtocol else {
            throw ELM327Error.invalidResponse(message: "Invalid protocol number (\(OBDReplyLogText.summary(obdProtocolNumber)))")
        }

        guard await testProtocol(obdProtocol) else {
            if obdProtocol.isCAN, Self.containsFrame(lastProbeResponse) {
                throw ELM327Error.unsupportedDiagnosticDialect
            }
            throw ELM327Error.noProtocolFound
        }

        return obdProtocol
    }

    /// The protocol an `ATDPN` reply names. Keeps the normal detection convention used by some
    /// clones and the demo adapter (e.g. "06"). Only the strict recovery path treats `ATDPN` as proof.
    static func protocolNumber(from lines: [String]) -> PROTOCOL? {
        let answer = BLECommandExchange.answerLines(to: "ATDPN", from: lines)
        if answer.count == 1, answer[0].count == 2, answer[0].hasPrefix("0") {
            return PROTOCOL(rawValue: String(answer[0].dropFirst()))
        }
        return OEMAddressingGate.reportedProtocol(answer) ?? nil
    }

    /// Whether any line is a raw bus frame (hex only) rather than adapter status text such as
    /// `NO DATA`, `SEARCHING...` or `CAN ERROR`.
    static func containsFrame(_ lines: [String]) -> Bool {
        lines.contains { line in
            let compact = line.replacingOccurrences(of: " ", with: "")
            return compact.count >= 5 && compact.allSatisfy(\.isHexDigit)
        }
    }

    /// Attempts to detect the OBD protocol manually.
    /// - Parameter desiredProtocol: An optional preferred protocol to attempt first.
    /// - Returns: The detected protocol, or nil if none could be found.
    /// - Throws: Various setup-related errors.
    private func detectProtocolManually() async throws -> PROTOCOL {
        for protocolOption in PROTOCOL.allCases where protocolOption != .NONE {
            self.logger.info("Testing protocol: \(protocolOption.description)")
            _ = try await okResponse(protocolOption.cmd)
            if await testProtocol(protocolOption) {
                return protocolOption
            }
        }
        /// If we reach this point, no protocol was found
        logger.error("No protocol found")
        throw ELM327Error.noProtocolFound
    }

    // MARK: - Protocol Testing

    /// Tests a given protocol by sending a 0100 command and checking for a valid response.
    /// - Parameter obdProtocol: The protocol to test.
    /// - Throws: Various setup-related errors.
    private func testProtocol(_ obdProtocol: PROTOCOL) async -> Bool {
        // test protocol by sending 0100 and checking for 41 00 response
        let response = try? await sendCommand("0100", retries: 3)
        lastProbeResponse = response ?? []

        if let response = response,
           Self.isClassicReply(response) {
            logger.info("Protocol \(obdProtocol.description) is valid.")
            r100 = response
            return true
        } else {
            logger.warning("Protocol \(obdProtocol.rawValue) did not return valid 0100 response.")
            return false
        }
    }

    private static func isClassicReply(_ lines: [String]) -> Bool {
        lines.contains { $0.range(of: #"41\s*00"#, options: .regularExpression) != nil }
    }

    // MARK: - Adapter Initialization

    func connectToAdapter(timeout: TimeInterval, peripheral: CBPeripheral? = nil) async throws {
        // An attempt that never reaches the car must not report an earlier one's reply, nor one
        // an earlier setup still leaves while this link is being made.
        refusedProbeReply = nil
        defer { refusedProbeReply = nil }
        try await comm.connectAsync(timeout: timeout, peripheral: peripheral)
    }

    /// Reset, then acknowledge each idempotent setting. A waking adapter can
    /// return an empty prompt or a late banner instead of the first acknowledgement.
    /// Never replay a partial write, a lost link or an addressing refusal.
    ///
    /// When a step fails while the link still works, the adapter may be sending the last
    /// connection's output, which keeps an ordinary reset from being written at all. Then the
    /// reset is forced once and setup starts over, on this connection only.
    func adapterInitialization() async throws {
        resetState()
        let connection = comm.adapterConnection
        do {
            try await configureAdapter(AdapterSetupFailure.Command.allCases)
        } catch let failure as AdapterSetupFailure where failure.mayClearWithReset {
            do {
                guard comm.adapterConnection == connection else { throw CancellationError() }
                guard try await comm.forceAdapterReset() else { throw failure }
                obdWarning("Adapter setup forced a reset after: \(failure.localizedDescription)", category: .connection)
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                if error is AdapterSetupFailure { throw error }
                // The step that failed first says more than a reset without an answer.
                throw AdapterSetupFailure(
                    command: failure.command, reason: failure.reason,
                    elapsedMilliseconds: failure.elapsedMilliseconds, attempt: failure.attempt,
                    receivedBytes: comm.receivedByteCount, afterForcedReset: true
                )
            }
            // From the ordinary reset on: the forced one only unblocked the stream.
            try await configureAdapter(AdapterSetupFailure.Command.allCases, recovering: connection)
        }
    }

    private func setupFailure(
        _ command: AdapterSetupFailure.Command, error: Error, start: TimeInterval, attempt: Int, afterForcedReset: Bool
    ) -> AdapterSetupFailure {
        let reason: AdapterSetupFailure.Reason
        switch error {
        case BLEManagerError.noData: reason = .noData
        case ELM327Error.invalidResponse: reason = .unexpectedReply
        default:
            switch BLEManager.commandCompatibilityFailure(for: error) {
            case .adapterResponseTimedOut: reason = .timeout
            case .writeFailed, .writeTimedOut: reason = .write
            case .disconnected: reason = .disconnected
            default: reason = .transport
            }
        }
        return AdapterSetupFailure(
            command: command, reason: reason,
            elapsedMilliseconds: Int((ProcessInfo.processInfo.systemUptime - start) * 1000),
            attempt: attempt, receivedBytes: comm.receivedByteCount,
            afterForcedReset: afterForcedReset ? true : nil
        )
    }

    /// - Parameter connection: Set after a forced reset: an adapter that replaced the one that
    ///   was reset belongs to another setup and gets nothing from this one.
    private func configureAdapter(
        _ commands: [AdapterSetupFailure.Command], recovering connection: OBDAdapterConnectionSnapshot? = nil
    ) async throws {
        for command in commands {
            for attempt in 1...2 {
                try Task.checkCancellation()
                if let connection, comm.adapterConnection != connection { throw CancellationError() }
                let start = ProcessInfo.processInfo.systemUptime
                do {
                    if command == .reset {
                        let lines = try await sendCommand(command.rawValue)
                        let answer = BLECommandExchange.answerLines(to: command.rawValue, from: lines)
                        guard !answer.isEmpty, !answer.contains(where: {
                            ["?", "STOPPED", "NO DATA", "ERROR"].contains($0.uppercased())
                        }) else {
                            throw ELM327Error.invalidResponse(message: "Reset was not acknowledged")
                        }
                        try await Task.sleep(nanoseconds: 500_000_000)
                    } else {
                        _ = try await okResponse(command.rawValue)
                    }
                    break
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    let failure = setupFailure(
                        command, error: error, start: start, attempt: attempt, afterForcedReset: connection != nil
                    )
                    if attempt == 1, failure.reason == .unexpectedReply || failure.reason == .noData {
                        try await Task.sleep(nanoseconds: 450_000_000)
                        continue
                    }
                    throw failure
                }
            }
        }
    }

    /// The outcome of an identity probe. `completed` is false when cancellation cut it short,
    /// so callers never cache a partial answer.
    struct IdentityProbe {
        let identity: AdapterIdentity?
        let completed: Bool
    }

    /// Asks the adapter what it is: `ATI`, `AT@1`, `STI`, adapter-only commands that never
    /// reach the car. Optional enrichment: one attempt each, stopping at the first command
    /// that throws (silence, timeout) instead of spending a timeout on each. A `?` is an
    /// immediate "unsupported", not a failure. Silence never marks the connection failed.
    func probeAdapterIdentity() async -> IdentityProbe {
        var answers: [String: String] = [:]
        func identity() -> AdapterIdentity? {
            guard !answers.isEmpty else { return nil }
            return AdapterIdentity(
                elmVersion: answers["ATI"],
                deviceDescription: answers["AT@1"],
                stnFirmware: AdapterIdentity.stnFirmware(from: answers["STI"])
            )
        }
        for command in ["ATI", "AT@1", "STI"] {
            if Task.isCancelled { return IdentityProbe(identity: nil, completed: false) }
            do {
                let lines = try await comm.sendOptionalCommand(command)
                if let answer = AdapterIdentity.answer(to: command, lines: lines) {
                    answers[command] = answer
                }
            } catch is CancellationError {
                return IdentityProbe(identity: nil, completed: false)
            } catch where Self.isIdentitySilence(error) {
                // The adapter doesn't answer this one: a complete, cacheable outcome.
                break
            } catch {
                // Disconnect, write failure or an unknown transport error: not an answer
                // about the adapter, so never cached.
                return IdentityProbe(identity: identity(), completed: false)
            }
        }
        if Task.isCancelled { return IdentityProbe(identity: nil, completed: false) }
        return IdentityProbe(identity: identity(), completed: true)
    }

    /// Silence or an explicit no-answer from the adapter, as opposed to a transport failure.
    static func isIdentitySilence(_ error: Error) -> Bool {
        let underlying = (error as? OBDServiceError).flatMap { serviceError -> Error? in
            if case let .commandFailed(_, inner) = serviceError { return inner }
            return nil
        } ?? error
        if BLEManager.commandCompatibilityFailure(for: underlying) == .adapterResponseTimedOut {
            return true
        }
        if let managerError = underlying as? BLEManagerError, case .noData = managerError {
            return true
        }
        return false
    }

    private func setHeader(header: String) async throws {
        _ = try await okResponse("AT SH " + header)
    }

    func stopConnection() {
        comm.disconnectPeripheral()
        connectionState = .disconnected
    }

    /// Reset all cached protocol and response state
    func resetState() {
        canProtocol = nil
        r100 = []
        lastProbeResponse = []
        refusedProbeReply = nil
        dialect = .classic
        expectedRespondersOnUDS = []
        vehicleIdentifier = nil
        // A new connection is a new vehicle until proven otherwise: never let the previous
        // (possibly VIN-less) car's advisory evidence apply to this one.
        connectionSessionID = UUID()
    }

    // MARK: - Message Sending

    func sendCommand(_ message: String, retries: Int = 1) async throws -> [String] {
        try await comm.sendCommand(message, retries: retries)
    }

    func sendCommand(_ message: String, retries: Int, responseTimeout: TimeInterval) async throws -> [String] {
        try await comm.sendCommand(message, retries: retries, responseTimeout: responseTimeout)
    }

    /// One send and as many write-free listen windows as `shouldContinueListening` asks for,
    /// under one hold of the transport's command mutex. See `CommProtocol.sendCommandTransaction`.
    func sendCommandTransaction(
        _ message: String,
        retries: Int,
        responseTimeout: TimeInterval?,
        shouldContinueListening: @escaping @Sendable ([String]) -> Bool,
        listenDeadline: TimeInterval
    ) async throws -> [String] {
        try await comm.sendCommandTransaction(
            message,
            retries: retries,
            responseTimeout: responseTimeout,
            shouldContinueListening: shouldContinueListening,
            listenDeadline: listenDeadline
        )
    }

    func okResponse(_ message: String) async throws -> [String] {
        let response = try await sendCommand(message)
        if response.contains("OK") {
            return response
        } else {
            // Never the reply's text, held or not: while a manufacturer batch's late answer may
            // still be on the stream, an unexpected reply to an adapter command can be that data.
            let description = Self.unexpectedReplyDescription(command: message, lines: response)
            logger.error("Invalid response to \(description)")
            throw ELM327Error.invalidResponse(message: description)
        }
    }

    /// The command and a neutral description of what came back: no reply text.
    static func unexpectedReplyDescription(command: String, lines: [String]) -> String {
        "\(command): unexpected reply (\(OBDReplyLogText.summary(lines)))"
    }

    func getStatus() async throws -> Result<DecodeResult, DecodeError> {
        logger.info("Getting status")
        if dialect == .onUDS { return .failure(.noData) }
        let statusCommand = OBDCommand.Mode1.status
        let statusResponse = try await sendCommand(statusCommand.properties.command)
        logger.debug("Status response: \(self.replyLogText(statusResponse))")
        // Only a `41 01` answer is the status; a late reply to another PID is no status at all.
        guard let statusData = try canProtocol?.parse(statusResponse)
            .first(where: { OBDResponseOwnership.isPositiveResponse($0, to: statusCommand.properties.command) })?.data
        else {
            return .failure(.noData)
        }
        return statusCommand.properties.decode(data: statusData)
    }

    /// Clears stored trouble codes and freeze-frame data, **verifying** the `44` positive
    /// response.
    ///
    /// The response used to be discarded (`_ = try await sendCommand`), so an ECU that refused
    /// the request — or an adapter that answered nothing at all — looked exactly like a
    /// successful clear. A clear is now a success only when at least one responder returned a
    /// verified `44`; a refusal or an unverifiable response throws.
    ///
    /// - Parameter authorization: When set, the transport checks it with its command mutex held
    ///   and hands the command's first bytes over inside it (see `OBDWriteAuthorization`); its
    ///   error ends the clear with nothing sent. `OBDService.clearTroubleCodes(on:)` binds the
    ///   clear to one vehicle link with it.
    func clearTroubleCodes(authorization: OBDWriteAuthorization? = nil) async throws {
        guard dialect.supportsClearing else { throw OBDClearUnsupportedError() }
        let command = OBDCommand.Mode4.CLEAR_DTC
        let response: [String]
        if let authorization {
            response = try await comm.sendCommand(command.properties.command, retries: 1, authorization: authorization)
        } else {
            response = try await sendCommand(command.properties.command)
        }
        switch DTCResponseParser.clearOutcome(lines: response, family: dtcProtocolFamily) {
        case .verified:
            obdInfo("Clear codes verified by a 44 positive response", category: .service)
        case let .refused(nrc):
            obdError("Clear codes refused by the vehicle (NRC \(nrc))", category: .service)
            throw ELM327Error.invalidResponse(message: "Vehicle refused mode 04 (NRC \(nrc))")
        case .unverified:
            obdError("Clear codes unverified — no 44 response", category: .service)
            throw ELM327Error.invalidResponse(message: "No 44 response to mode 04")
        }
    }

    func scanForPeripherals() async throws {
        try await comm.scanForPeripherals()
    }

    func requestVin() async -> String? {
        if dialect == .onUDS { return await requestVinOnUDS() }
        let command = OBDCommand.Mode9.VIN
        guard let vinResponse = try? await sendCommand(command.properties.command) else {
            return nil
        }

        // Only a positive `49 02` answer carries the VIN. CAN `data` is `02 <count> <17 chars>`;
        // legacy multi-frame `data` is the frames' data bytes with `49 02 <order>` already
        // removed (leading `00` padding). Anything else (a late Mode 01 reply, `7F 09 12`, a
        // `49 04` calibration id) is no VIN.
        guard let data = try? canProtocol?.parse(vinResponse)
            .first(where: { OBDResponseOwnership.isPositiveResponse($0, to: command.properties.command) })?.data,
              var vinString = String(bytes: data, encoding: .utf8)
        else {
            return nil
        }

        vinString = vinString
            .replacingOccurrences(of: "[^a-zA-Z0-9]",
                                  with: "",
                                  options: .regularExpression)

        return vinString
    }
}

extension ELM327 {
    private func populateECUMap(_ messages: [MessageProtocol]) -> [UInt8: ECUID]? {
        let engineTXID = 0
        let transmissionTXID = 1
        var ecuMap: [UInt8: ECUID] = [:]

        // If there are no messages, return an empty map
        guard !messages.isEmpty else {
            return nil
        }

        // If there is only one message, assume it's from the engine
        if messages.count == 1 {
            ecuMap[messages.first?.ecu.rawValue ?? 0] = .engine
            return ecuMap
        }

        // Find the engine and transmission ECU based on TXID
        var foundEngine = false

        for message in messages {
            let txID = message.ecu.rawValue

            if txID == engineTXID {
                ecuMap[txID] = .engine
                foundEngine = true
            } else if txID == transmissionTXID {
                ecuMap[txID] = .transmission
            }
        }

        // If engine ECU is not found, choose the one with the most bits
        if !foundEngine {
            var bestBits = 0
            var bestTXID: UInt8?

            for message in messages {
                guard let bits = message.data?.bitCount() else {
                    logger.error("parse_frame failed to extract data")
                    continue
                }
                if bits > bestBits {
                    bestBits = bits
                    bestTXID = message.ecu.rawValue
                }
            }

            if let bestTXID = bestTXID {
                ecuMap[bestTXID] = .engine
            }
        }

        // Assign transmission ECU to messages without an ECU assignment
        for message in messages where ecuMap[message.ecu.rawValue] == nil {
            ecuMap[message.ecu.rawValue] = .transmission
        }

        return ecuMap
    }
}

extension ELM327 {
    /// Get the supported PIDs
    /// - Returns: Array of supported PIDs
    func getSupportedPIDs() async -> [OBDCommand] {
        if dialect == .onUDS { return await supportOnUDS().commands }
        let pidGetters = OBDCommand.pidGetters
        var supportedPIDs: [OBDCommand] = []

        for pidGetter in pidGetters {
            do {
                logger.info("Getting supported PIDs for \(pidGetter.properties.command)")
                let response = try await sendCommand(pidGetter.properties.command)
                let supportedPidsByECU = parseResponse(response, to: pidGetter.properties.command)

                // A bitmap marks commands of its own service only (`0100` → `01xx`, `0900` →
                // `09xx`): matching on the PID alone let a Mode 01 bit mark `0902` or `0601`.
                let service = String(pidGetter.properties.command.prefix(2))
                let supportedRequests = Set(supportedPidsByECU.map { service + $0 })
                let supportedCommands = OBDCommand.allCommands
                    .filter { supportedRequests.contains($0.properties.command) }

                supportedPIDs.append(contentsOf: supportedCommands)
            } catch {
                logger.error("\(error.localizedDescription)")
            }
        }
        // filter out pidGetters
        supportedPIDs = supportedPIDs.filter { !pidGetters.contains($0) }

        // remove duplicates
        return Array(Set(supportedPIDs))
    }

    /// The bitmap of the positive answer to `command` (`41 00` for `0100`, `49 00` for `0900`),
    /// never another reply's bytes read as one.
    ///
    /// The bitmap covers the 32 PIDs after the request's own PID (its base): `0100` → 01–20,
    /// `0120` → 21–40, `0640` → 41–60. It is exactly the four bytes after the echoed PID; a reply
    /// declaring fewer is no bitmap, and nothing after the four is read.
    private func parseResponse(_ response: [String], to command: String) -> Set<String> {
        guard let base = OBDResponseOwnership.request(command)?.pid, let parser = canProtocol else { return [] }
        var supported: Set<String> = []
        // Each bitmap fits in one frame. Parse independently so a malformed frame or
        // multiple responders classified as .unknown cannot hide the valid answers.
        for line in response {
            guard let message = try? parser.parse([line]).first,
                  OBDResponseOwnership.isPositiveResponse(message, to: command),
                  let data = message.data, data.count >= 5 else { continue }
            let bits = BitArray(data: data.dropFirst().prefix(4)).binaryArray
            supported.formUnion(extractSupportedPIDs(bits, base: base))
        }
        return supported
    }

    /// The PIDs (two hex digits) whose bits are set, bit `i` (0-based) being PID `base + i + 1`.
    func extractSupportedPIDs(_ binaryData: [Int], base: UInt8 = 0) -> Set<String> {
        var supportedPIDs: Set<String> = []

        for (index, value) in binaryData.enumerated() {
            let pid = Int(base) + index + 1
            if value == 1, pid <= 0xFF {
                supportedPIDs.insert(String(format: "%02X", pid))
            }
        }
        return supportedPIDs
    }
}

/// Renders reply lines for upper-layer logs (above the transport's own `OBDWireLog`).
///
/// While the transport holds redaction, a reply to an ordinary command can be a manufacturer
/// batch's late answer, so only a neutral summary is rendered. A reply that carries a VIN (`49 02`,
/// `62 F1 90` or `62 F8 02`, e.g. a late `0902` or `22F190` answer in another command's slot) is never
/// rendered either: the same check as the wire log (`OBDWireLog.isIdentifying`). Error messages
/// never embed reply text, held or not: they use `summary`.
enum OBDReplyLogText {
    static func render(_ lines: [String], redactionHeld: Bool) -> String {
        redactionHeld || OBDWireLog.isIdentifying(command: nil, lines: lines) ? summary(lines) : "\(lines)"
    }

    /// The start of each line, enough to tell a refusal and a late answer to an earlier request
    /// apart, and never enough to hold a VIN. Only a whole diagnostic CAN frame (id `7xx` or
    /// `18DA`/`18DB`, with a length that fits) is repeated: its id and length, then at most the
    /// service and two bytes of a short reply, the service and one byte of a long one, and nothing
    /// of its continuation lines. Of the rest, only the adapter's own status texts are.
    static func outline(_ lines: [String], redactionHeld: Bool) -> String {
        guard !redactionHeld, !OBDWireLog.isIdentifying(command: nil, lines: lines) else { return summary(lines) }
        let shown = lines.prefix(4).map { frameStart($0) ?? statusText($0) ?? "other data" }
        return shown.joined(separator: ", ") + (lines.count > shown.count ? ", \(lines.count - shown.count) more" : "")
    }

    private static func frameStart(_ line: String) -> String? {
        let compact = line.uppercased().filter { !$0.isWhitespace }
        let idLength = compact.hasPrefix("18DA") || compact.hasPrefix("18DB") ? 8 : 3
        guard compact.isHex, idLength == 8 || compact.hasPrefix("7") else { return nil }
        let id = compact.prefix(idLength), bytes = compact.dropFirst(idLength)
        guard bytes.count >= 4, bytes.count <= 16, bytes.count.isMultiple(of: 2),
              let length = bytes.prefix(2).last?.hexDigitValue else { return nil }
        let kept: Int
        switch bytes.first {
        case "0" where length >= 1 && length <= 7 && bytes.count >= 2 + length * 2: kept = min(8, 2 + length * 2)
        case "1" where bytes.count == 16: kept = 8
        case "2": kept = 2
        default: return nil
        }
        return "\(id) \(bytes.prefix(kept))" + (bytes.count > kept ? "…" : "")
    }

    private static func statusText(_ line: String) -> String? {
        let text = line.uppercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces)
        return [
            "NO DATA", "SEARCHING", "UNABLE TO CONNECT", "BUS INIT", "BUS INIT ERROR", "BUS ERROR", "CAN ERROR",
            "BUS BUSY", "BUFFER FULL", "DATA ERROR", "RX ERROR", "FB ERROR", "STOPPED", "ERROR", "OK",
        ].contains(text) ? text : nil
    }

    /// How many lines came back, never what they said.
    static func summary(_ lines: [String]) -> String {
        lines.count == 1 ? "1 reply line" : "\(lines.count) reply lines"
    }
}

struct BatchedResponse {
    private let response: Data
    private let unit: MeasurementUnit

    init(response: Data, _ unit: MeasurementUnit) {
        self.response = response
        self.unit = unit
    }

    func decode(_ commands: [OBDCommand]) -> [OBDCommand: MeasurementResult] {
        var requested: [UInt8: OBDCommand] = [:]
        for command in commands {
            guard let pid = OBDResponseOwnership.request(command.properties.command)?.pid else { continue }
            requested[pid] = command
        }

        var readings: [OBDCommand: MeasurementResult] = [:]
        var remaining = response[...]
        // The ECU may omit or reorder PIDs. Each echoed PID determines the width.
        // Stop at an unexpected or truncated PID since the next boundary is unproven.
        while let pid = remaining.first, let command = requested[pid] {
            let size = command.properties.bytes
            guard size > 0, remaining.count >= size else { break }
            let valueData = remaining.prefix(size)
            remaining = remaining.dropFirst(size)
            guard readings[command] == nil else { continue }
            switch command.properties.decode(data: valueData, unit: unit) {
            case let .success(result):
                readings[command] = result.measurementResult
            case let .failure(error):
                obdError("Failed to decode command \(command.properties.command): \(error.localizedDescription)", category: .parsing)
            }
        }
        return readings
    }
}

extension String {
    var hexBytes: [UInt8] {
        var position = startIndex
        return (0 ..< count / 2).compactMap { _ in
            defer { position = index(position, offsetBy: 2) }
            return UInt8(self[position ... index(after: position)], radix: 16)
        }
    }

    var isHex: Bool {
        !isEmpty && allSatisfy(\.isHexDigit)
    }
}

extension Data {
    func bitCount() -> Int {
        count * 8
    }
}

enum ECUHeader {
    static let ENGINE = "7E0"
}

// Possible setup errors
// enum SetupError: Error {
//    case noECUCharacteristic
//    case invalidResponse(message: String)
//    case noProtocolFound
//    case adapterInitFailed
//    case timeout
//    case peripheralNotFound
//    case ignitionOff
//    case invalidProtocol
// }

public struct OBDInfo: Codable, Hashable {
    public var vin: String?
    public var supportedPIDs: [OBDCommand]?
    public var obdProtocol: PROTOCOL?
    public var ecuMap: [UInt8: ECUID]?
    /// CAN response headers that answered the functional `0100` (e.g. 7E8, 7E9), or `22F400` on
    /// a J1979-2 car.
    public var responderHeaders: [String]?
    /// Which diagnostic language the car proved. Nil only in values saved before it was recorded.
    public var dialect: OBDDialect?
    /// True when part of a J1979-2 car's list of supported data never arrived, so a reading
    /// missing from `supportedPIDs` may still exist. Nil otherwise.
    public var isSupportedDataPartial: Bool?

    public init(
        vin: String? = nil,
        supportedPIDs: [OBDCommand]? = nil,
        obdProtocol: PROTOCOL? = nil,
        ecuMap: [UInt8: ECUID]? = nil,
        responderHeaders: [String]? = nil,
        dialect: OBDDialect? = nil,
        isSupportedDataPartial: Bool? = nil
    ) {
        self.vin = vin
        self.supportedPIDs = supportedPIDs
        self.obdProtocol = obdProtocol
        self.ecuMap = ecuMap
        self.responderHeaders = responderHeaders
        self.dialect = dialect
        self.isSupportedDataPartial = isSupportedDataPartial
    }
}
