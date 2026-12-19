// Citadel predates strict concurrency; its key types are used here only
// within one synchronous call.
@preconcurrency import Citadel
import Crypto
import Foundation
import NIOSSH

/// A decoded key in the types Citadel signs with, while Citadel is the SSH
/// transport. Every other part of key handling uses `SSHPrivateKey`.
enum CitadelPrivateKey {
    case ed25519(Curve25519.Signing.PrivateKey)
    case rsa(Insecure.RSA.PrivateKey)
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)

    init(_ key: SSHPrivateKey) throws {
        do {
            switch key.material {
            case .ed25519(let seed, _):
                self = .ed25519(try seed.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) })
            case .ecdsa(.p256, let scalar, _):
                self = .p256(try scalar.withUnsafeBytes { try P256.Signing.PrivateKey(rawRepresentation: $0) })
            case .ecdsa(.p384, let scalar, _):
                self = .p384(try scalar.withUnsafeBytes { try P384.Signing.PrivateKey(rawRepresentation: $0) })
            case .ecdsa(.p521, let scalar, _):
                self = .p521(try scalar.withUnsafeBytes { try P521.Signing.PrivateKey(rawRepresentation: $0) })
            case .rsa(let components):
                self = .rsa(try Insecure.RSA.PrivateKey(
                    sshRsa: OpenSSHKeyEncoding.rsaPrivateKeyFile(components), decryptionKey: nil))
            }
        } catch {
            // The components were validated when decoded; a refusal here
            // means Citadel's own parser disagrees with them.
            throw SSHKeyError.malformed
        }
    }

    func authenticationMethod(username: String) -> SSHAuthenticationMethod {
        switch self {
        case .ed25519(let key):
            return .ed25519(username: username, privateKey: key)
        case .rsa(let key):
            // rsa-sha2-512/256 (RFC 8332) first, falling back to legacy
            // ssh-rsa (SHA-1): OpenSSH 8.8 and later refuse ssh-rsa by
            // default, so `.rsa(...)` alone fails against current servers.
            return .rsaSHA2(username: username, privateKey: key)
        case .p256(let key):
            return .p256(username: username, privateKey: key)
        case .p384(let key):
            return .p384(username: username, privateKey: key)
        case .p521(let key):
            return .p521(username: username, privateKey: key)
        }
    }
}
