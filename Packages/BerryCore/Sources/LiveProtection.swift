import BerryDriverKit
import os

/// The protection of an open connection. Every copy of a session shares one,
/// so a stricter setting reaches all that runs on the connection, work that
/// already waits for an answer included.
public final class LiveProtection: Sendable {
    private let state: OSAllocatedUnfairLock<ConnectionProtection>

    public init(_ protection: ConnectionProtection) {
        state = OSAllocatedUnfairLock(initialState: protection)
    }

    public var current: ConnectionProtection { state.withLock { $0 } }

    /// See `ConnectionProtection.tightened(by:)`.
    public func tighten(by saved: ConnectionProtection) {
        state.withLock { $0 = $0.tightened(by: saved) }
    }
}

/// An open connection of any family of drivers.
package protocol ProtectedSession {
    var liveProtection: LiveProtection { get }
}

extension ProtectedSession {
    package var protection: ConnectionProtection { liveProtection.current }
    package var isProduction: Bool { protection.isProduction }

    /// Takes over what became stricter in the saved connection.
    package func tightenProtection(by saved: ConnectionProtection) { liveProtection.tighten(by: saved) }
}
