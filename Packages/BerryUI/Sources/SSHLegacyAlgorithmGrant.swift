import BerryStore
import Foundation

/// A server of a profile's SSH route for which outdated algorithms are
/// allowed, shown in the connection sheet so the consent can be revoked.
struct SSHLegacyAlgorithmGrant: Identifiable, Equatable {
    let host: String
    let port: Int
    let algorithms: [String]

    var id: String { "\(host):\(port)" }

    /// The servers of the route with an algorithm allowed, in the order the
    /// tunnel reaches them, each once. `lookup` reads what is allowed for a
    /// host and port. Hosts are looked up as the profile keeps them, which
    /// is how the tunnel names them to the store.
    static func grants(
        sshHost: String, sshPort: String, jumpHosts: [SSHJumpHostProfile], lookup: (String, Int) -> [String]
    ) -> [SSHLegacyAlgorithmGrant] {
        let route = jumpHosts.map { ($0.host, $0.port) } + [(sshHost, Int(sshPort) ?? 22)]
        var seen = Set<String>()
        return route.compactMap { host, port in
            guard !host.isEmpty, seen.insert("\(host):\(port)").inserted else { return nil }
            let algorithms = lookup(host, port)
            return algorithms.isEmpty ? nil : SSHLegacyAlgorithmGrant(host: host, port: port, algorithms: algorithms)
        }
    }
}
