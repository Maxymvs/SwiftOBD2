import Foundation

/// Whether another app on this iPhone is probably connected to the adapter.
///
/// iOS runs every app over one Bluetooth link: both apps' commands reach the adapter and both
/// see every reply, so two OBD apps break each other's setup. No API names the other app, but
/// `retrieveConnectedPeripherals` lists links "connected by other applications". An adapter
/// listed there while this app has no link to it is held by someone else.
///
/// It is a hint. Our own link may stay listed for a moment after it ends, so a sighting right
/// after that changes nothing, but until it is settled the adapter must not be force-reset.
/// An adapter that isn't listed is never held.
struct BLESharedAdapterDetector {
    /// Shorter than the first automatic retry (3 s), so a retry can still tell.
    static let ownLinkSettling: TimeInterval = 2

    private(set) var isShared = false
    /// The last sighting came too soon after our own link to tell whose it was.
    private(set) var isUnclear = false
    private var peripheralID: UUID?
    /// Per adapter: a late disconnect of the previous one says nothing about this one, and a
    /// link iOS restored was never announced through `willConnect`.
    private var ownLinkEndedAt: [UUID: TimeInterval] = [:]

    /// - Parameters:
    ///   - isSystemConnected: iOS lists the adapter as connected, by any app.
    ///   - isOwnLink: This app's own connection to it isn't fully closed.
    mutating func willConnect(to id: UUID, isSystemConnected: Bool, isOwnLink: Bool, now: TimeInterval) {
        isUnclear = false
        if id != peripheralID {
            peripheralID = id
            isShared = false
        }
        guard isSystemConnected else {
            isShared = false
            return
        }
        if isOwnLink { return }
        if let endedAt = ownLinkEndedAt[id], now - endedAt < Self.ownLinkSettling {
            isUnclear = !isShared
            return
        }
        isShared = true
    }

    mutating func ownLinkEnded(_ id: UUID, now: TimeInterval) {
        ownLinkEndedAt[id] = now
    }
}
