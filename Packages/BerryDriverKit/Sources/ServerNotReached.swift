import Foundation

/// Why no connection to a server came about, for a driver that saw only that
/// its connection ended.
public enum ServerNotReached: Sendable {
    case unknownName, refused, noAnswer, noRoute, other

    public func error(host: String, port: Int) -> DriverError {
        let port = String(port)
        let text = switch self {
        case .unknownName:
            String(localized: "“\(host)” cannot be found. Check the spelling of the host and the network.", bundle: driverKitModuleBundle)
        case .refused:
            String(
                localized: "“\(host)” refused the connection on port \(port). Check the port, and whether the server is running.",
                bundle: driverKitModuleBundle
            )
        case .noAnswer:
            String(
                localized: "“\(host)” did not answer on port \(port). Check the host, the port and the firewall.",
                bundle: driverKitModuleBundle
            )
        case .noRoute:
            String(localized: "“\(host)” cannot be reached from this network. Check the network and the VPN.", bundle: driverKitModuleBundle)
        case .other:
            String(localized: "The connection to “\(host)” on port \(port) failed.", bundle: driverKitModuleBundle)
        }
        return .connectionFailed(text)
    }
}
