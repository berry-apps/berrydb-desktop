import CBcryptPBKDF
import Foundation

/// OpenSSH's bcrypt_pbkdf, the KDF of passphrase-protected `openssh-key-v1`
/// keys (PROTOCOL.key section 2), from the C sources vendored in
/// Sources/CBcryptPBKDF.
///
/// Its cost grows linearly with `rounds` and the C loop cannot be
/// interrupted. OpenSSH 10.6 writes 32 rounds by default; `ssh-keygen -y`
/// took 0.23 s to open such a key (aes256-ctr) on an Apple silicon Mac.
/// Callers run it off the main actor.
enum BcryptPBKDF {
    /// The most rounds a key may ask for, 128 times the default of OpenSSH:
    /// about half a minute for an aes256-ctr key. OpenSSH itself goes up to
    /// 1 << 20 (`MAX_KDF_ROUNDS` in sshkey.c of 10.6), which takes hours.
    static let maximumRounds: UInt32 = 1 << 12

    static func deriveKey(
        passphrase: [UInt8], salt: UnsafeRawBufferPointer, length: Int, rounds: UInt32
    ) throws -> SecretBytes {
        guard !passphrase.isEmpty else { throw SSHKeyError.passphraseRequired }
        guard rounds <= maximumRounds else { throw SSHKeyError.kdfRoundsAboveLimit(rounds) }
        // The limits bcrypt_pbkdf.c enforces itself, checked first so its
        // failure path (which fills the output with random bytes) never runs.
        guard rounds >= 1, !salt.isEmpty, salt.count <= 1 << 20, length >= 1, length <= 1024 else {
            throw SSHKeyError.malformed
        }
        return try SecretBytes(count: length) { output in
            let status = passphrase.withUnsafeBufferPointer { pass in
                pass.withMemoryRebound(to: CChar.self) { pass in
                    berrydb_bcrypt_pbkdf(
                        pass.baseAddress, pass.count,
                        salt.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                        output.baseAddress?.assumingMemoryBound(to: UInt8.self), output.count,
                        rounds)
                }
            }
            guard status == 0 else { throw SSHKeyError.malformed }
        }
    }

    static func deriveKey(passphrase: [UInt8], salt: [UInt8], length: Int, rounds: UInt32) throws -> SecretBytes {
        try salt.withUnsafeBytes { try deriveKey(passphrase: passphrase, salt: $0, length: length, rounds: rounds) }
    }
}
