import Foundation

/// Reads the PEM files of a profile's TLS client identity and words the
/// connection error when one cannot be used. The drivers parse the bytes
/// with their own TLS library; this keeps the file name and the reason in
/// the error the user sees.
public enum ClientIdentityFile {
    public enum Role: Sendable {
        case certificate, key

        var noun: String {
            switch self {
            case .certificate: return "client certificate"
            case .key: return "client key"
            }
        }
    }

    /// The file's bytes, or a `connectionFailed` naming the file and the
    /// system's reason, such as a missing file or a denied read.
    public static func read(_ path: String, role: Role) throws -> [UInt8] {
        do {
            return Array(try Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            throw DriverError.connectionFailed(
                "Could not read the \(role.noun) file \(path): \(error.localizedDescription)"
            )
        }
    }

    /// A `connectionFailed` for a file that was read but holds no usable
    /// certificate or key. `pem` is the file's bytes, `error` the parser's.
    public static func unparsable(_ path: String, role: Role, pem: [UInt8], error: Error?) -> DriverError {
        DriverError.connectionFailed("The \(role.noun) file \(path) could not be used: \(reason(role: role, pem: pem, error: error))")
    }

    static func reason(role: Role, pem: [UInt8], error: Error?) -> String {
        let text = String(decoding: pem, as: UTF8.self)
        switch role {
        case .certificate:
            guard text.contains("-----BEGIN CERTIFICATE-----") else {
                return "it holds no PEM certificate"
            }
        case .key:
            // PKCS #8 encrypted keys use the "ENCRYPTED PRIVATE KEY" label
            // (RFC 7468, section 11); traditional OpenSSL keys carry a
            // "Proc-Type: 4,ENCRYPTED" header (RFC 1421, section 4.6.1.1).
            // No passphrase is asked for, so such a key cannot be loaded.
            if text.contains("-----BEGIN ENCRYPTED PRIVATE KEY-----") || text.contains("Proc-Type: 4,ENCRYPTED") {
                return "the key is protected by a passphrase; use a key file without one"
            }
            guard text.contains("PRIVATE KEY-----") else {
                return "it holds no PEM private key"
            }
        }
        let parser = error.map { " (\(String(describing: $0)))" } ?? ""
        return role == .certificate
            ? "its PEM certificate is malformed\(parser)"
            : "its PEM private key is malformed or of an unsupported type\(parser)"
    }
}
