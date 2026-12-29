import Foundation

/// The words that name a password, a key or a token, in lower case and without
/// accents.
///
/// `ValueMask` refuses a text that has one anywhere, and adds words for
/// accounts and rights. `SQLSecretRedactor` masks the value behind such a name
/// in plain words. In a statement it keeps to `SecretWords`, since `token = 'x'`
/// compares a column there.
enum SecretNames {
    private static let words: Set<String> = [
        "apikey", "apikeys", "bearer", "cvc", "cvv", "hexkey", "jwt", "matkhau", "otp", "pass", "passe", "pin", "privatekey", "psw", "pswd", "pw",
        "pwd", "secretkey", "senha", "sshkey", "textkey",
    ]
    /// Also inside a word, as in `passwords`.
    private static let stems = ["passw", "pasw", "passphrase", "passcode", "kennwort", "contrase", "secret", "credential"]
    /// Before "key".
    static let keyKinds: Set<String> = [
        "access", "api", "asymmetric", "auth", "encryption", "gpg", "host", "license", "master", "pgp", "pragma", "private", "public", "rsa",
        "session", "shared", "signing", "ssh", "symmetric",
    ]
    /// Of two words.
    static let vietnamese = "mat khau"

    static func contains(_ word: String) -> Bool { words.contains(word) || stems.contains(where: word.contains) }

    /// Whether the word at `index` of a name such as `accessToken` or `APIKey`
    /// starts there.
    static func startsWord(_ name: [Unicode.Scalar], at index: Int) -> Bool {
        func isUpper(_ index: Int) -> Bool { name.indices.contains(index) && name[index].properties.isUppercase }
        func isLower(_ index: Int) -> Bool {
            name.indices.contains(index) && !isUpper(index) && (name[index].properties.isAlphabetic || ("0"..."9").contains(name[index]))
        }
        return isUpper(index) && (!isUpper(index - 1) || isLower(index + 1))
    }
}
