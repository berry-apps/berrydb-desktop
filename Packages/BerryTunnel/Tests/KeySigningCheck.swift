import Crypto
import Foundation
import Testing
import _CryptoExtras

@testable import BerryTunnel

/// Signs `message` with the private half of a decoded key, through
/// CryptoKit and `_CryptoExtras` rather than any SSH library, and checks
/// the signature against `publicBlob`, the key blob `ssh-keygen` wrote. A
/// signature that verifies proves the private components were decoded
/// intact, not only the public ones: an RSA signature uses the private
/// exponent and both primes, an Ed25519 or ECDSA one the seed or scalar.
func expectSignsForPublicKey(_ key: SSHPrivateKey, publicBlob: [UInt8], message: Data) throws {
    #expect(key.publicKeyBlob == publicBlob)
    let other = Data("another message".utf8)
    switch key.material {
    case .ed25519(let seed, let publicKey):
        let signing = try seed.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
        let verifying = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        let signature = try signing.signature(for: message)
        #expect(verifying.isValidSignature(signature, for: message))
        #expect(!verifying.isValidSignature(signature, for: other))
    case .ecdsa(.p256, let scalar, let point):
        let signing = try scalar.withUnsafeBytes { try P256.Signing.PrivateKey(rawRepresentation: $0) }
        let verifying = try P256.Signing.PublicKey(x963Representation: point)
        let signature = try signing.signature(for: message)
        #expect(verifying.isValidSignature(signature, for: message))
        #expect(!verifying.isValidSignature(signature, for: other))
    case .ecdsa(.p384, let scalar, let point):
        let signing = try scalar.withUnsafeBytes { try P384.Signing.PrivateKey(rawRepresentation: $0) }
        let verifying = try P384.Signing.PublicKey(x963Representation: point)
        let signature = try signing.signature(for: message)
        #expect(verifying.isValidSignature(signature, for: message))
        #expect(!verifying.isValidSignature(signature, for: other))
    case .ecdsa(.p521, let scalar, let point):
        let signing = try scalar.withUnsafeBytes { try P521.Signing.PrivateKey(rawRepresentation: $0) }
        let verifying = try P521.Signing.PublicKey(x963Representation: point)
        let signature = try signing.signature(for: message)
        #expect(verifying.isValidSignature(signature, for: message))
        #expect(!verifying.isValidSignature(signature, for: other))
    case .rsa(let rsa):
        let signing = try rsa.privateExponent.withUnsafeBytes { d in
            try rsa.prime1.withUnsafeBytes { p in
                try rsa.prime2.withUnsafeBytes { q in
                    try _RSA.Signing.PrivateKey(n: rsa.modulus, e: rsa.publicExponent, d: d, p: p, q: q)
                }
            }
        }
        let verifying = try _RSA.Signing.PublicKey(n: rsa.modulus, e: rsa.publicExponent)
        let signature = try signing.signature(for: message, padding: .insecurePKCS1v1_5)
        #expect(verifying.isValidSignature(signature, for: message, padding: .insecurePKCS1v1_5))
        #expect(!verifying.isValidSignature(signature, for: other, padding: .insecurePKCS1v1_5))
    }
}
