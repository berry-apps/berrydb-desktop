import Foundation

/// What the person reads whose server is a replica and refused a write.
public enum ReplicaText {
    /// - Parameter primary: where the replica says its primary is, as
    ///   `host:port`; nil when it did not say so.
    public static func takesNoWrites(primary: String?, throughTunnel: Bool) -> String {
        switch (primary, throughTunnel) {
        case (let primary?, true):
            String(
                localized: "The server behind the SSH tunnel is a replica and takes no writes, so nothing was changed. Its primary is \(primary). To write, set the host of the connection to the primary.",
                bundle: driverKitModuleBundle
            )
        case (nil, true):
            String(
                localized: "The server behind the SSH tunnel is a replica and takes no writes, so nothing was changed. To write, set the host of the connection to its primary.",
                bundle: driverKitModuleBundle
            )
        case (let primary?, false):
            String(
                localized: "This server is a replica and takes no writes, so nothing was changed. Its primary is \(primary). To write, set the host of the connection to the primary.",
                bundle: driverKitModuleBundle
            )
        case (nil, false):
            String(
                localized: "This server is a replica and takes no writes, so nothing was changed. To write, set the host of the connection to its primary.",
                bundle: driverKitModuleBundle
            )
        }
    }
}
