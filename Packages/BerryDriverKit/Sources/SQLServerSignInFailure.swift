import Foundation

extension DriverError {
    /// A host name or path that cannot be handed to FreeTDS as it is.
    package static func sqlServerSettingNotUsable(_ value: String) -> DriverError {
        .connectionFailed(String(
            localized: "“\(value)” cannot be used to connect to SQL Server: it is empty or too long, or has a character that is not allowed there. Check the host in the settings of the connection.",
            bundle: driverKitModuleBundle
        ))
    }

    /// SQL Server makes such a certificate where none is set up
    /// (https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/configure-sql-server-encryption),
    /// so no file of an authority goes with it.
    package static var sqlServerOwnCertificate: String {
        String(
            localized: "A server without a certificate of its own makes a new one at each start. The TLS setting “Automatic” shows it and asks before it signs in.",
            bundle: driverKitModuleBundle
        )
    }

    /// `address` is what the server said, with its port.
    package static func sqlServerNamesAnotherAddress(_ address: String) -> String {
        String(
            localized: "The server asks BerryDB to sign in at another address, “\(address)”. BerryDB does not do that. Ask whoever runs the server whether the address is right, and then enter it as the host.",
            bundle: driverKitModuleBundle
        )
    }

    /// Why a sign-in to SQL Server under `mode` ended without a reason of the
    /// server, and what to choose.
    package static func sqlServerEncryptionFailure(mode: TLSMode, certificateName: String?) -> String {
        switch mode {
        case .disable:
            String(
                localized: "The server closed the connection during the sign-in. It may accept only encrypted connections. Choose “Require” or “Verify certificate” in the TLS settings of the connection.",
                bundle: driverKitModuleBundle
            )
        case .prefer:
            String(
                localized: "The encrypted connection to the server could not be set up. The server may know only TLS versions that are too old. Update the server, or connect through an SSH tunnel with the TLS mode “Off”.",
                bundle: driverKitModuleBundle
            )
        case .require:
            String(
                localized: "BerryDB did not sign in, because the server did not agree to encrypt the whole connection. Set up encryption on the server. “Prefer” also connects without it.",
                bundle: driverKitModuleBundle
            )
        case .verifyCA:
            String(
                localized: "BerryDB did not sign in. Either the certificate of the server is not from the chosen certificate authority, or the server did not agree to encrypt the whole connection. Check the CA certificate file in the TLS settings of the connection. It has to hold the root certificate.",
                bundle: driverKitModuleBundle
            ) + " " + sqlServerOwnCertificate
        case .verifyFull:
            String(
                localized: "BerryDB did not sign in. Either the certificate of the server is not trusted or not for “\(certificateName ?? "")”, or the server did not agree to encrypt the whole connection. For a certificate of your own authority, choose the file with its root certificate in the TLS settings. If only the name differs, “Verify CA” with that file accepts it.",
                bundle: driverKitModuleBundle
            ) + " " + sqlServerOwnCertificate
        }
    }
}
