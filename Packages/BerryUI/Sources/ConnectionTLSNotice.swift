import BerryDriverKit
import SwiftUI

/// What the connection sheet says about a TLS mode. The same mode promises
/// different things on different drivers, so each text goes by both.
enum ConnectionTLSText {
    static func name(of mode: TLSMode, driver: DriverID) -> String {
        switch mode {
        case .disable: L("Off")
        case .prefer: mode.checksServer(on: driver) ? L("Prefer") : L("Prefer (no verify)")
        case .require: mode.checksServer(on: driver) ? L("Require") : L("Require (no verify)")
        case .verifyCA: L("Verify CA (skip hostname)")
        case .verifyFull: L("Verify certificate")
        }
    }

    /// Nil for a mode whose name says it all.
    static func caption(of mode: TLSMode, driver: DriverID) -> String? {
        guard mode == .prefer || mode == .require else { return nil }
        guard mode.checksServer(on: driver) else {
            return mode == .prefer
                ? L("Encrypted only when the server offers TLS, and its certificate isn't checked. Use “Verify certificate” for production.")
                : L("Encrypted, but the server's certificate isn't checked. Use “Verify certificate” for production.")
        }
        if driver == .mongodb, mode == .prefer {
            return L("Encrypted when the server offers TLS, and its certificate is checked. Without TLS, BerryDB signs in only to a server on this Mac or through an SSH tunnel.")
        }
        return L("Always encrypted, and the server's certificate is checked.")
    }

    /// What the workspace says about a connection that is open.
    struct OpenNotice: Equatable {
        let title: String
        let detail: String
        var symbol = "exclamationmark.shield"
    }

    /// Nil for a connection that is encrypted to a server that was checked,
    /// and where no network lies between: on this Mac, and through an SSH
    /// tunnel.
    static func openNotice(for config: ConnectionConfig) -> OpenNotice? {
        guard config.driver != .sqlite, config.host?.isEmpty == false, !config.isNearServer else { return nil }
        if config.tlsMode == .disable {
            return OpenNotice(title: L("Not encrypted"), detail: L("Others on the network can read what this connection sends and receives. An SSH tunnel or TLS on the server prevents that."), symbol: "lock.open")
        }
        // Some drivers check the server in every mode, but not for this one.
        if case .encryptedOnly? = config.recognition?.known {
            return OpenNotice(title: L("Not verified"), detail: L("This connection is encrypted. BerryDB cannot recognize the server by its certificate, so another server could answer in its place. A certificate of its own on the server, or an SSH tunnel, prevents that."))
        }
        guard !config.tlsMode.checksServer(on: config.driver) else { return nil }
        if config.recognition == .earlier {
            return OpenNotice(title: L("Not verified"), detail: L("BerryDB could not find out yet which certificate this server has, and the connection may not be encrypted. BerryDB tries again the next time you open the connection."))
        }
        return OpenNotice(title: L("Not verified"), detail: L("BerryDB does not check the certificate of this server. The TLS setting “Automatic” does."))
    }

    /// The "Automatic" setting, with what is remembered of the server.
    static func caption(ofAutomatic recognition: ServerRecognition?, driver: DriverID) -> String {
        if recognition == .earlier {
            return L("BerryDB encrypts the connection when the server offers it. The next time the connection is opened, BerryDB remembers the server, and it asks when that changes.")
        }
        return switch recognition?.known {
        case .verified:
            L("The server showed a valid certificate. BerryDB checks it at every connection.")
        case .trusted(let certificates) where certificates.passesAnyName(on: driver):
            L("BerryDB accepts every certificate of the authority that issued the ones you trusted, because those have no name in common. It asks when one from elsewhere appears.")
        case .trusted:
            L("BerryDB remembers the certificate of this server. It asks when another one appears, unless the same authority issued it for the same name.")
        case .encryptedOnly:
            L("Always encrypted. BerryDB cannot recognize this server by its certificate, and checks it as soon as the server has one that can be verified.")
        case .withoutTLS:
            L("This server does not offer encryption. Over a network, BerryDB checks again each time the connection is opened, and encrypts once the server offers it.")
        case .unchecked:
            L("Encrypted. The certificate is not checked, because no network lies before the server.")
        case nil:
            L("BerryDB encrypts the connection and checks the certificate of the server. It asks before it signs in when the certificate cannot be verified or the server does not offer encryption.")
        }
    }

    /// What can happen to the password on the way to `host`; nil where the
    /// server shows a certificate first, and where the way needs none: on
    /// this Mac, and through an SSH tunnel, which encrypts and checks the
    /// key of its server. DynamoDB signs its requests and sends no secret.
    static func passwordRisk(driver: DriverID, mode: TLSMode, host: String, usesTunnel: Bool) -> String? {
        guard driver != .dynamodb, !usesTunnel, !host.isEmpty, !ConnectionConfig.isThisMac(host) else { return nil }
        guard !mode.checksServer(on: driver) else { return nil }
        if mode == .disable {
            return L("This connection is not encrypted. Others on the network can read what is sent and may get the password.")
        }
        return L("BerryDB does not check that this is the right server. Another one in its place could get the password. “Verify certificate” prevents that.")
    }
}

/// A line about the TLS choice, with the way to the tab that changes it.
struct ConnectionTLSNotice: View {
    let text: String
    /// Nothing is saved or connected with this choice.
    let isRefusal: Bool
    var showSettings: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: isRefusal ? "xmark.shield" : "exclamationmark.shield")
                    .foregroundStyle(isRefusal ? Color.red : Color.orange)
                    .accessibilityHidden(true)
            }
            .font(.callout)
            if let showSettings {
                Button(L("Show TLS Settings"), action: showSettings)
                    .controlSize(.small)
            }
        }
    }
}
