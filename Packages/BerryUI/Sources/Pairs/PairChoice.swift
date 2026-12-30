import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Which two saved connections stand beside each other. A screen that also
/// takes a file or an earlier date for a side keeps that itself.
@MainActor @Observable
public final class PairChoice {
    private var chosen: [SchemaComparison.Side: UUID] = [:]
    @ObservationIgnored private let offered: OfferedConnections

    /// - Parameters:
    ///   - profiles: the saved connections as they are now.
    ///   - isOffered: whether connections of a driver can be a side.
    public init(source: UUID?, profiles: @escaping @MainActor () -> [ConnectionProfile], isOffered: @escaping (DriverID) -> Bool) {
        offered = OfferedConnections(profiles: profiles, isOffered: isOffered)
        chosen[.source] = source
    }

    /// Nil also once the connection was deleted. A new source of another
    /// engine takes the target away.
    public var source: UUID? {
        get { id(on: .source) }
        set {
            chosen[.source] = newValue
            if target == nil { chosen[.target] = nil }
        }
    }

    public var target: UUID? {
        get { id(on: .target) }
        set { chosen[.target] = newValue }
    }

    private func id(on side: SchemaComparison.Side) -> UUID? {
        guard let id = chosen[side], connections(on: side).contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// What can be chosen: for the target those of the engine of the source,
    /// once that is chosen.
    func connections(on side: SchemaComparison.Side) -> [ConnectionProfile] {
        offered.list(of: side == .target ? offered.engine(of: source)?.family : nil)
    }

    /// The name of a connection, with more where another one has the same.
    public func label(of profile: ConnectionProfile) -> String { offered.label(of: profile) }

    public func swap() {
        let (one, other) = (source, target)
        chosen[.source] = other
        chosen[.target] = one
    }

    /// Both sides are the same database of the same server, as far as the
    /// profiles tell. The accounts can differ.
    public var isSameTwice: Bool {
        guard let both = profiles, let one = both[.source], let other = both[.target] else { return false }
        return one.leadsToSamePlace(as: other)
    }

    /// Nil until both sides are chosen.
    public var profiles: [SchemaComparison.Side: ConnectionProfile]? {
        guard let one = offered.profile(source), let other = offered.profile(target) else { return nil }
        return [.source: one, .target: other]
    }
}

/// The saved connections that can be a side of a pair.
@MainActor
struct OfferedConnections {
    let profiles: @MainActor () -> [ConnectionProfile]
    var isOffered: (DriverID) -> Bool = { _ in true }

    /// Those of one engine, or of every engine with nil.
    func list(of family: SchemaSnapshot.Engine? = nil) -> [ConnectionProfile] {
        profiles().filter { profile in
            guard let driver = profile.driver, isOffered(driver), let own = SchemaSnapshot.Engine(driver: driver) else { return false }
            return family == nil || own == family
        }
    }

    func profile(_ id: UUID?) -> ConnectionProfile? { profiles().first { $0.id == id } }

    /// As far as it is known before a server is asked.
    func engine(of id: UUID?) -> SchemaSnapshot.Engine? {
        profile(id)?.driver.flatMap { SchemaSnapshot.Engine(driver: $0) }
    }

    func label(of profile: ConnectionProfile) -> String { SchemaCompareText.label(of: profile, among: list()) }
}

extension ConnectionProfile {
    /// Whether both name the same database of the same server, whatever the
    /// account.
    func leadsToSamePlace(as other: ConnectionProfile) -> Bool { place == other.place }

    private var place: [String?] {
        let tunnel = sshEnabled ? sshHost?.lowercased() : nil
        return [driverID, host?.lowercased(), port.map(String.init), database, filePath, tunnel]
    }
}
