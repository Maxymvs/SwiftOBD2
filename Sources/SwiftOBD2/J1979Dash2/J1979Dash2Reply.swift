//
//  J1979Dash2Reply.swift
//  SwiftOBD2
//
//  Turns raw adapter lines into typed J1979-2 answers. Pure: framing comes from
//  `DTCResponseParser`, which keeps every module apart and rejects damaged messages.
//

import Foundation

enum J1979Dash2Reply {
    /// What one module said.
    enum Answer: Equatable, Sendable {
        /// The bytes after the echoed request.
        case positive([UInt8])
        case negative(NegativeResponseCode)
        case malformed
    }

    enum Read: Equatable, Sendable {
        case silent
        /// Bytes arrived, but no module's answer could be recovered.
        case unusable
        case answered([(address: ECUAddress, answer: Answer)])

        static func == (lhs: Read, rhs: Read) -> Bool {
            switch (lhs, rhs) {
            case (.silent, .silent), (.unusable, .unusable): return true
            case let (.answered(left), .answered(right)):
                return left.map(\.address) == right.map(\.address) && left.map(\.answer) == right.map(\.answer)
            default: return false
            }
        }

        /// This read after a repeat. A module silent in the repeat keeps its answer. One that
        /// answered again is taken at its latest word, except that a list of supported data it
        /// already sent can't become untrue.
        func updated(with latest: Read, for request: J1979Dash2Request) -> Read {
            guard case let .answered(before) = self else { return latest }
            guard case let .answered(after) = latest else { return self }
            func keeps(_ old: Answer, over new: Answer) -> Bool {
                guard case .currentData = request, case .positive = old else { return false }
                if case .positive = new { return false }
                return true
            }
            var merged = before
            for entry in after {
                if let index = merged.firstIndex(where: { $0.address == entry.address }) {
                    if !keeps(merged[index].answer, over: entry.answer) { merged[index] = entry }
                } else {
                    merged.append(entry)
                }
            }
            return .answered(merged)
        }

        var positives: [(address: ECUAddress, bytes: [UInt8])] {
            guard case let .answered(answers) = self else { return [] }
            return answers.compactMap { entry in
                guard case let .positive(bytes) = entry.answer else { return nil }
                return (entry.address, bytes)
            }
        }
    }

    static func read(_ lines: [String], for request: J1979Dash2Request, family: DTCProtocolFamily) -> Read {
        switch DTCResponseParser.canMessages(lines: lines, family: family) {
        case .silent:
            return .silent
        case .unusable:
            return .unusable
        case let .responders(responders):
            let answers = responders.compactMap { responder -> (address: ECUAddress, answer: Answer)? in
                guard OBDDialect.isDiagnosticResponder(responder.address, family: family) else { return nil }
                return answer(responder.messages, service: request.service, positiveHead: request.positiveHead)
                    .map { (address: responder.address, answer: $0) }
            }
            return answers.isEmpty ? .unusable : .answered(answers)
        }
    }

    /// One module's answer, or nil when it only sent refusals of some other request. "Busy" and
    /// "pending" may be followed by the real answer; any other mix of messages is a contradiction.
    private static func answer(_ messages: [[UInt8]?], service: UInt8, positiveHead: [UInt8]) -> Answer? {
        let answers = messages.compactMap { message -> Answer? in
            guard let message else { return .malformed }
            if message.first == 0x7F {
                guard message.count == 3 else { return .malformed }
                return message[1] == service ? .negative(NegativeResponseCode(rawValue: message[2])) : nil
            }
            guard message.starts(with: positiveHead) else { return .malformed }
            return .positive(Array(message.dropFirst(positiveHead.count)))
        }
        guard let final = answers.last else { return nil }
        let isSuperseded = answers.dropLast().allSatisfy {
            if case let .negative(code) = $0 { return !code.isTerminal }
            return false
        }
        return isSuperseded ? final : .malformed
    }

    /// Whether a module still owes its answer after `7F … 78`.
    static func awaitsAnswer(_ lines: [String], for request: J1979Dash2Request, family: DTCProtocolFamily) -> Bool {
        holds(.responsePending, in: read(lines, for: request, family: family))
    }

    /// Whether to repeat a request. Never while another module still owes its answer: that late
    /// answer could be taken for the repeat's.
    static func shouldRepeat(_ read: Read, latest: Read) -> Bool {
        holds(.busyRepeatRequest, in: read) && !holds(.responsePending, in: latest)
    }

    private static func holds(_ code: NegativeResponseCode, in read: Read) -> Bool {
        guard case let .answered(answers) = read else { return false }
        return answers.contains { $0.answer == .negative(code) }
    }

    // MARK: Service 22

    /// `62 F8 10 01`, nothing shorter or longer, is the only proof of J1979-2.
    static func provesJ1979Dash2(_ read: Read) -> Bool { !provingModules(read).isEmpty }

    static func provingModules(_ read: Read) -> [ECUAddress] {
        read.positives.filter { $0.bytes == [0x01] }.map(\.address)
    }

    /// Each module's four-byte supported-PIDs page.
    static func supportedPage(_ read: Read) -> [ECUAddress: [UInt8]] {
        Dictionary(read.positives.filter { $0.bytes.count == 4 }.map { ($0.address, $0.bytes) }) { first, _ in first }
    }

    /// The first module's value whose length fits the PID.
    static func value(_ read: Read, lengths: Set<Int>) -> [UInt8]? {
        read.positives.first { lengths.contains($0.bytes.count) }?.bytes
    }

    /// Exactly 17 characters a VIN may contain.
    static func vin(_ read: Read) -> String? {
        for (_, bytes) in read.positives where bytes.count == 17 {
            let text = String(decoding: bytes, as: UTF8.self)
            let isVIN = text.utf8.allSatisfy { (0x30 ... 0x39).contains($0) || (0x41 ... 0x5A).contains($0) }
            if isVIN, !text.contains(where: { "IOQ".contains($0) }) { return text }
        }
        return nil
    }

    // MARK: Service 19: codes

    /// J2012-DA format 04: a five-character code plus a failure type byte.
    private static let j2012Format: UInt8 = 0x04

    /// The codes each module listed.
    static func codes(_ lines: [String], service: DTCService, family: DTCProtocolFamily) -> DTCServiceResult {
        let request = J1979Dash2Request.codes(service)
        switch read(lines, for: request, family: family) {
        case .silent: return .noResponse
        case .unusable: return .invalidResponse
        case let .answered(answers):
            var outcomes: [ECUAddress: DTCResponderOutcome] = [:]
            for (address, answer) in answers {
                switch answer {
                case let .positive(bytes):
                    outcomes[address] = observations(bytes, request: request, service: service, address: address)
                        .map { .responded(codes: $0) } ?? .malformed
                case let .negative(code): outcomes[address] = .negativeResponse(code)
                case .malformed: outcomes[address] = .malformed
                }
            }
            return DTCResponders(outcomes).map { .answered($0) } ?? .invalidResponse
        }
    }

    /// The codes in one module's list, or nil when the list can't be trusted. Nil is never clean.
    ///
    /// `19 42`: status availability, severity availability, format, then severity + code + status.
    /// `19 55`: status availability, format, then code + status.
    private static func observations(
        _ bytes: [UInt8], request: J1979Dash2Request, service: DTCService, address: ECUAddress
    ) -> [DTCObservation]? {
        let hasSeverity = request.statusBit != nil
        let headerLength = hasSeverity ? 3 : 2
        let recordLength = hasSeverity ? 5 : 4
        guard bytes.count >= headerLength else { return nil }
        let records = Array(bytes.dropFirst(headerLength))
        guard records.count % recordLength == 0, bytes[headerLength - 1] == j2012Format else { return nil }
        let severity = J1979Dash2Request.emissionsSeverity
        if let bit = request.statusBit {
            // A module that doesn't track the state or class asked for can't say there is none.
            guard bytes[0] & bit != 0, bytes[1] & severity != 0 else { return nil }
        }

        var observations: [DTCObservation] = []
        for start in stride(from: 0, to: records.count, by: recordLength) {
            let record = Array(records[start ..< start + recordLength])
            let code = hasSeverity ? Array(record[1 ... 3]) : Array(record[0 ... 2])
            if let bit = request.statusBit {
                guard record[4] & bit != 0, record[0] & severity != 0 else { return nil }
            }
            guard let named = parseDTC(Data(code[0 ... 1])) else { return nil }
            observations.append(DTCObservation(
                code: named.code, kind: service.kind, ecuAddress: address,
                description: named.description, failureType: code[2]
            ))
        }
        return observations
    }
}
