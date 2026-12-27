import Foundation

/// Why a private key file could not be loaded. Each case maps to one
/// message that names the problem the user can act on.
enum SSHKeyError: Error, Equatable, Sendable {
    /// The key is encrypted and no passphrase was given.
    case passphraseRequired
    /// Decryption failed its integrity check: the check integers of the
    /// private section differ, or an AEAD cipher's tag does not verify.
    case wrongPassphrase
    case unsupportedCipher(String)
    case unsupportedKDF(String)
    case unsupportedKeyType(String)
    /// More bcrypt rounds than `BcryptPBKDF.maximumRounds`.
    case kdfRoundsAboveLimit(UInt32)
    /// A key the classic PEM reader recognises but cannot use; the text is
    /// the complete sentence shown to the user.
    case unsupported(String)
    /// The file is not a private key, is damaged, or contradicts itself.
    case malformed
    /// Key derivations abandoned by cancelled connection attempts are still
    /// running, as many as `KeyDecodingPool` allows.
    case keyDerivationsBusy

    /// `ssh-keygen -p` loads a key in any format it reads and saves it in the
    /// OpenSSH format with OpenSSH's default cipher and KDF, which this app
    /// reads (`private_key_format` defaults to `SSHKEY_PRIVATE_OPENSSH` in
    /// ssh-keygen.c of OpenSSH 10.6; `-o` is accepted but no longer does
    /// anything there).
    static let conversionHint = "Rewrite it with `ssh-keygen -p -f <key>`, which saves it in the OpenSSH format. "
        + "The file is changed in place, so keep a copy first."

    var userMessage: String {
        switch self {
        case .passphraseRequired:
            return "The private key is protected by a passphrase. Enter the key passphrase in the SSH settings."
        case .wrongPassphrase:
            return "The key passphrase is wrong."
        case .unsupportedCipher(let name):
            return "The private key is encrypted with \(name), which is not supported. \(Self.conversionHint)"
        case .unsupportedKDF(let name):
            return "The private key's passphrase uses the \(name) key derivation, which is not supported. "
                + Self.conversionHint
        case .unsupportedKeyType(let name):
            if name.hasPrefix("sk-") {
                return "Hardware security key (FIDO) private keys are not supported. Use an Ed25519, ECDSA or RSA key."
            }
            if name.hasSuffix("-cert-v01@openssh.com") {
                return "The private key file holds a certificate. Use the plain Ed25519, ECDSA or RSA key and "
                    + "choose the certificate separately."
            }
            return "\(name) keys are not supported. Use an Ed25519, ECDSA or RSA key."
        case .kdfRoundsAboveLimit(let rounds):
            return "Unlocking the private key takes \(rounds) bcrypt rounds, and BerryDB runs at most "
                + "\(BcryptPBKDF.maximumRounds), which take about half a minute. Write the key again with fewer: "
                + "ssh-keygen -p -a 100 -f <key file>."
        case .unsupported(let sentence):
            return sentence
        case .keyDerivationsBusy:
            return "Cancelled connection attempts are still unlocking passphrase-protected private keys, "
                + "which cannot be stopped once started. Try again when they finish, or quit BerryDB to stop them."
        case .malformed:
            return "The private key file is damaged or is not a private key. Expected an OpenSSH key "
                + "(it begins with “-----BEGIN OPENSSH PRIVATE KEY-----”) or a PEM key."
        }
    }
}
