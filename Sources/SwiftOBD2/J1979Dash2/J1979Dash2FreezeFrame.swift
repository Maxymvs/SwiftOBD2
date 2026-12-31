//
//  J1979Dash2FreezeFrame.swift
//  SwiftOBD2
//

import Foundation

/// What a module answered when asked for one freeze frame of one code.
public enum J1979Dash2FreezeFrameRead: Equatable, Sendable {
    case frame(J1979Dash2FreezeFrame)
    /// The module confirmed the code and holds no such frame for it.
    case notStored
    case noResponse
    case refused(NegativeResponseCode)
    case unreadable
}

/// One freeze frame: `F4pp` identifiers, each followed by the bytes Mode 01 PID `pp` would carry.
public struct J1979Dash2FreezeFrame: Equatable, Sendable {
    public struct Value: Equatable, Sendable {
        public let pid: UInt8
        public let data: [UInt8]
    }

    public let values: [Value]
    /// Part of the frame couldn't be read: an identifier of unknown length, or lengths that
    /// could be split more than one way. `values` holds only what is certain.
    public let isIncomplete: Bool

    /// Decodes what follows `59 04 <code>`: a status byte, then nothing (no frame), or the record
    /// number, the number of identifiers and the identifiers with their data.
    ///
    /// The message gives no length per identifier, so lengths come from the Mode 01 table and
    /// the whole must fit exactly.
    static func decode(_ bytes: [UInt8], record: J1979Dash2FreezeFrameRecord) -> J1979Dash2FreezeFrameRead {
        guard !bytes.isEmpty else { return .unreadable }
        guard bytes.count > 1 else { return .notStored }
        guard bytes.count > 3, bytes[1] == record.rawValue, bytes[2] > 0 else { return .unreadable }

        var parses: [Parse] = []
        walk(bytes[3...], left: Int(bytes[2]), values: [], into: &parses)
        let complete = parses.filter(\.isComplete)
        // A split that ends at an `F4xx` nobody can size is as believable as one that fits.
        let ambiguous = parses.filter { $0.end == .unknownIdentifier(isCurrentData: true) }
        if complete.count == 1, ambiguous.isEmpty { return .frame(J1979Dash2FreezeFrame(values: complete[0].values, isIncomplete: false)) }

        // Several readings, or none to the end: keep only the values every reading agrees on. With
        // none to the end, a reading that broke off counts too: it shows the start is ambiguous.
        guard !complete.isEmpty || parses.contains(where: \.isUnknown) else { return .unreadable }
        let candidates = complete.isEmpty ? parses : complete + ambiguous
        guard var certain = candidates.first?.values else { return .unreadable }
        for other in candidates.dropFirst() {
            certain = zip(certain, other.values).prefix { $0 == $1 }.map(\.0)
        }
        return certain.isEmpty
            ? .unreadable
            : .frame(J1979Dash2FreezeFrame(values: certain, isIncomplete: true))
    }

    private struct Parse {
        let values: [Value]
        let end: End
        var isComplete: Bool { end == .complete }
        var isUnknown: Bool {
            if case .unknownIdentifier = end { return true }
            return false
        }
    }

    private enum End: Equatable { case complete, unknownIdentifier(isCurrentData: Bool), doesNotFit }

    /// Every way to split the data. Only some fuel trims have two possible lengths. A split that
    /// runs past the end, or has data left over, doesn't fit; one that meets an identifier of
    /// unknown length stops there.
    private static func walk(_ bytes: ArraySlice<UInt8>, left: Int, values: [Value], into parses: inout [Parse]) {
        if left == 0 {
            parses.append(Parse(values: values, end: bytes.isEmpty ? .complete : .doesNotFit))
            return
        }
        guard bytes.count > 2 else {
            parses.append(Parse(values: values, end: .doesNotFit))
            return
        }
        let identifier = Array(bytes.prefix(2))
        guard identifier[0] == 0xF4, let lengths = valueLengths[identifier[1]] else {
            parses.append(Parse(values: values, end: .unknownIdentifier(isCurrentData: identifier[0] == 0xF4)))
            return
        }
        for length in lengths.sorted() {
            guard bytes.count >= 2 + length else {
                parses.append(Parse(values: values, end: .doesNotFit))
                continue
            }
            let rest = bytes.dropFirst(2)
            let value = Value(pid: identifier[1], data: Array(rest.prefix(length)))
            walk(rest.dropFirst(length), left: left - 1, values: values + [value], into: &parses)
        }
    }

    private static let valueLengths: [UInt8: Set<Int>] = {
        var lengths: [UInt8: Set<Int>] = [:]
        for command in OBDCommand.allCommands {
            guard let pid = command.mode01PID, !OBDCommand.notMirroredOnUDS.contains(pid) else { continue }
            let known = OBDCommand.mode01ValueLengths(command)
            if !known.isEmpty { lengths[pid] = known }
        }
        return lengths
    }()
}
