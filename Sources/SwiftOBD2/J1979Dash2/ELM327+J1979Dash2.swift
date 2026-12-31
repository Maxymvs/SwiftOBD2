//
//  ELM327+J1979Dash2.swift
//  SwiftOBD2
//
//  The J1979-2 conversation: proving the dialect, finding what a car supports, and reading it.
//  Classic cars never reach this file past the one proof request, and only after their own detection failed.
//

import Foundation

extension ELM327 {
    /// Gap before repeating a request a module was too busy for. ISO 15765-4 asks for 200 ms.
    private static let onUDSBusyDelay: UInt64 = 250_000_000
    private static let onUDSBusyAttempts = 3
    /// How long the proof request may take. The adapter gives up on a silent bus well within it.
    private static let onUDSProofTimeout: TimeInterval = 1.5
    /// For one protocol, repeats after "busy" and waiting after "pending" included.
    private static let onUDSProofBudget: TimeInterval = 3

    /// For the whole question, choosing protocols included. Nothing more is sent after it, so a
    /// slow adapter still fails with its classic error inside the time the app allows.
    private static let onUDSQuestionBudget: TimeInterval = 5

    private enum Proof {
        case proven
        /// Nothing on this protocol: the car may be on another one.
        case silent
        /// The car answered something else, or the adapter failed: another protocol won't help.
        case ruledOut
    }

    // MARK: Proof

    /// The CAN protocol on which some module answers `22 F8 10` with `62 F8 10 01`, or nil when
    /// none proves it. Called only after classic detection has failed.
    ///
    /// ELM adapters search for a protocol with `0100` only, so a car that ignores `0100` needs
    /// the protocol selected here. J1979-2 cars use 500 kbit/s CAN, with 11-bit or 29-bit ids.
    /// Everything goes out as an optional command, so a silent adapter doesn't replace the reason
    /// the classic connection failed in the compatibility report.
    /// - Parameter busAnswered: Whether the last `0100` brought back a bus frame. The adapter is
    ///   then already on the car's protocol, and no other one is tried.
    /// - Parameter connection: The adapter connection this setup runs on. Once a newer attempt has
    ///   taken over, nothing more is sent: it could move that attempt to another protocol.
    func detectOnUDS(busAnswered: Bool, on connection: OBDAdapterConnectionSnapshot) async throws -> PROTOCOL? {
        // While a failed manufacturer batch is being recovered, only `0100` may go out.
        guard !commManager.requiresStrictAddressingRecovery else { return nil }

        let started = ProcessInfo.processInfo.systemUptime
        func maySend() -> Bool {
            commManager.adapterConnection == connection
                && ProcessInfo.processInfo.systemUptime - started < Self.onUDSQuestionBudget
        }
        do {
            if busAnswered, let active = Self.protocolNumber(from: try await commManager.sendOptionalCommand("ATDPN")) {
                return try await provesOnUDS(active, on: connection, maySend: maySend) == .proven ? active : nil
            }
            for candidate in [PROTOCOL.protocol6, .protocol7] {
                guard maySend() else { break }
                guard try await commManager.sendOptionalCommand(candidate.cmd).contains("OK") else { continue }
                switch try await provesOnUDS(candidate, on: connection, maySend: maySend) {
                case .proven: return candidate
                case .silent: continue
                case .ruledOut: return nil
                }
            }
        } catch {
            // The adapter or the link failed. The classic error already says what went wrong.
            try Self.rethrowCancellation(error)
        }
        return nil
    }

    private func provesOnUDS(_ candidate: PROTOCOL, on connection: OBDAdapterConnectionSnapshot, maySend: () -> Bool) async throws -> Proof {
        let family = DTCProtocolFamily(elmID: candidate.rawValue)
        guard family.isCAN else { return .ruledOut }
        let read = try await readOnUDS(
            .protocolIdentification, family: family,
            responseTimeout: Self.onUDSProofTimeout, budget: Self.onUDSProofBudget, isOptional: true, maySend: maySend
        )
        if J1979Dash2Reply.provesJ1979Dash2(read), commManager.adapterConnection == connection {
            expectRespondersOnUDS(J1979Dash2Reply.provingModules(read))
            return .proven
        }
        if case .answered = read { return .ruledOut }
        return .silent
    }

    static func rethrowCancellation(_ error: Error) throws {
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
    }

    // MARK: Reading

    /// One request's raw lines. A module that answers "pending" is listened to, never asked again.
    /// Silence throws the transport's own no-data error.
    func linesOnUDS(
        _ request: J1979Dash2Request, family: DTCProtocolFamily, retries: Int = 1,
        responseTimeout: TimeInterval? = nil, listenDeadline: TimeInterval = ELM327.dtcPendingListenDeadline,
        isOptional: Bool = false
    ) async throws -> [String] {
        let awaitsAnswer: @Sendable ([String]) -> Bool = { J1979Dash2Reply.awaitsAnswer($0, for: request, family: family) }
        if isOptional {
            return try await commManager.sendOptionalCommandTransaction(
                request.wire, responseTimeout: responseTimeout,
                shouldContinueListening: awaitsAnswer, listenDeadline: listenDeadline
            )
        }
        return try await commManager.sendCommandTransaction(
            request.wire,
            retries: retries,
            responseTimeout: responseTimeout,
            shouldContinueListening: awaitsAnswer,
            listenDeadline: listenDeadline
        )
    }

    /// One request's typed answers, asked again only while a module says it is busy.
    /// - Parameter budget: Seconds for the whole exchange, repeats included. A transport counts the
    ///   wait after "pending" from the first answer, so the wait for that answer is taken off
    ///   first; without a `responseTimeout` it comes on top. Nil gives every attempt the usual wait.
    /// - Parameter maySend: Asked before every send, repeats included.
    func readOnUDS(
        _ request: J1979Dash2Request, family: DTCProtocolFamily? = nil, retries: Int = 1,
        responseTimeout: TimeInterval? = nil, budget: TimeInterval? = nil, isOptional: Bool = false,
        maySend: () -> Bool = { true }
    ) async throws -> J1979Dash2Reply.Read {
        let family = family ?? dtcProtocolFamily
        let started = ProcessInfo.processInfo.systemUptime
        var read = J1979Dash2Reply.Read.silent
        for attempt in 1 ... Self.onUDSBusyAttempts {
            let left = budget.map { $0 - (ProcessInfo.processInfo.systemUptime - started) }
            if let left, left <= 0 { break }
            guard maySend() else { break }
            do {
                let lines = try await linesOnUDS(
                    request, family: family, retries: retries,
                    responseTimeout: responseTimeout.map { min($0, left ?? $0) },
                    listenDeadline: left.map { max(0, $0 - (responseTimeout ?? 0)) } ?? Self.dtcPendingListenDeadline,
                    isOptional: isOptional
                )
                let latest = J1979Dash2Reply.read(lines, for: request, family: family)
                read = read.updated(with: latest, for: request)
                guard J1979Dash2Reply.shouldRepeat(read, latest: latest), attempt < Self.onUDSBusyAttempts else { break }
            } catch {
                // The link still being up is not in question here: only an explicit no-data is silence.
                guard case .noResponse = DTCTransportDisposition(error: error, linkIsUp: true) else { throw error }
                // Silence on a repeat never hides what the busy module said first.
                return read
            }
            try await Task.sleep(nanoseconds: Self.onUDSBusyDelay)
        }
        return read
    }

    func requestVinOnUDS() async -> String? {
        guard let read = try? await readOnUDS(.vin) else { return nil }
        return J1979Dash2Reply.vin(read)
    }

    // MARK: Supported data

    struct OnUDSSupport {
        /// The modules that answered the first page.
        var responders: [ECUAddress] = []
        /// The modules that answered any page.
        var allResponders: Set<ECUAddress> = []
        var pids: Set<UInt8> = []
        /// False when a module announced another page that never arrived: what it holds is unknown.
        var isComplete = true

        /// Bitmaps list the same numbers as Mode 01, so the car's data maps onto Mode 01 commands.
        var commands: [OBDCommand] {
            OBDCommand.allCommands.filter { command in
                guard let pid = command.mode01PID, !pid.isMultiple(of: 0x20),
                      !OBDCommand.notMirroredOnUDS.contains(pid) else { return false }
                return pids.contains(pid)
            }
        }
    }

    /// Walks the supported-PIDs pages `F400`, `F420`, … while a module says there is a next one.
    /// A page that stays silent ends the walk: what was read before it still counts.
    func supportOnUDS() async -> OnUDSSupport {
        var support = OnUDSSupport()
        /// The modules that announced this page. Every module that proved the dialect should have the first one.
        var expected = expectedRespondersOnUDS
        for base in stride(from: UInt8(0), through: 0xE0, by: 0x20) {
            var page: [ECUAddress: [UInt8]] = [:]
            for _ in 1 ... 2 where page.isEmpty && !Task.isCancelled {
                guard let read = try? await readOnUDS(.currentData(pid: base)) else { continue }
                page = J1979Dash2Reply.supportedPage(read)
            }
            // A module missing here, or first heard on a later page, has data nobody listed.
            if !expected.isSubset(of: page.keys) || (base > 0 && !expected.isSuperset(of: page.keys)) {
                support.isComplete = false
            }
            support.allResponders.formUnion(page.keys)
            guard !page.isEmpty else { break }
            if base == 0 { support.responders = page.keys.sorted { $0.raw < $1.raw } }
            expected = []
            for (address, bitmap) in page {
                for index in 0 ..< 32 where bitmap[index / 8] & (0x80 >> UInt8(index % 8)) != 0 {
                    let pid = Int(base) + index + 1
                    if pid <= 0xFF { support.pids.insert(UInt8(pid)) }
                    if index == 31 { expected.insert(address) }
                }
            }
            guard !expected.isEmpty else { break }
        }
        return support
    }

    /// The engine is the module at the lowest address; the names follow `populateECUMap`.
    static func ecuMapOnUDS(_ responders: [ECUAddress]) -> [UInt8: ECUID] {
        var map: [UInt8: ECUID] = [:]
        for address in responders.sorted(by: { $0.raw < $1.raw }) {
            let id = (ECUID(rawValue: UInt8(address.raw & 0x07)) ?? .unknown).rawValue
            if map[id] == nil { map[id] = map.isEmpty ? .engine : .transmission }
        }
        return map
    }
}
