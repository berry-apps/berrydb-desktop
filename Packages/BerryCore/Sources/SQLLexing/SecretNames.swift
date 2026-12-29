import Foundation

/// The words that name a password, a key or a token, in lower case and without
/// accents.
///
/// `ValueMask` refuses a text that has one anywhere, and adds words for
/// accounts and rights. `SQLSecretRedactor` masks the value behind such a name
/// in plain words and in the text of a routine. In any other statement it keeps
/// to `SecretWords`, since `token = 'x'` compares a column there.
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
        "secret", "session", "shared", "signing", "ssh", "symmetric",
    ]
    /// Before "key" as well. Apart from `keyKinds`, since `ValueMask` keeps back
    /// the whole statement that has one of those.
    private static let cipherKinds: Set<String> = ["aes", "cipher", "crypto", "enc", "hmac", "webhook"]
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

    /// `word` is folded. Only these names are taken for one of a parameter, as
    /// in `$DB_PASSWORD`: `$uperSecret1` can be a password.
    static func namesPassword(_ word: String) -> Bool {
        SecretWords.namesPassword(word.uppercased()) || word.hasSuffix("matkhau") || word.hasSuffix("mat_khau")
    }

    /// Whether the last of `words` names a password, a key or a token, as in
    /// `password`, `DB_PASS`, `clientSecret`, `API key` or `mat khau`. What
    /// `password_hash` names is none.
    static func namesSecret(_ words: [Substring.UnicodeScalarView]) -> Bool {
        var words = words
        if words.count > 2, words.suffix(2).map(folded) == ["dang", "nhap"] { words.removeLast(2) }
        guard let name = words.last else { return false }
        if namesPassword(folded(name)) { return true }
        var parts = parts(of: name)
        // The number of `DB_PASS_2` and of `pass2`.
        while parts.count > 1, let number = parts.last, number.allSatisfy({ $0.isNumber }) { parts.removeLast() }
        guard var last = parts.last else { return false }
        while last.last?.isNumber == true { last.removeLast() }
        // A secretary is a person.
        if contains(last), !last.hasPrefix("secretar") { return true }
        if last.hasSuffix("token") || (last == "phrase" && parts.dropLast().last == "pass") { return true }
        // Of a connection string of Azure storage
        // (https://learn.microsoft.com/en-us/azure/storage/common/storage-configure-connection-string).
        // `account_key` can be the key of a table.
        if folded(name) == "accountkey" { return true }
        guard last == "key" || last == "khau" else { return false }
        let before = parts.dropLast().last ?? words.dropLast().last.flatMap { Self.parts(of: $0).last } ?? ""
        guard last == "key" else { return "\(before) \(last)" == vietnamese }
        // `role_key` alone is the key of a table.
        if parts.suffix(3) == ["service", "role", "key"] { return true }
        return before != "public" && (keyKinds.contains(before) || cipherKinds.contains(before))
    }

    /// The words of `name` in lower case. Accents go first, since a mark of
    /// its own would end a word.
    static func parts(of name: Substring.UnicodeScalarView) -> [String] {
        var plain = String(name.suffix(longestName))
        if !isASCII(plain) { plain = plain.folding(options: .diacriticInsensitive, locale: nil) }
        return plain.unicodeScalars.split(separator: "_").flatMap { piece in
            let scalars = Array(piece)
            let starts = [0] + scalars.indices.dropFirst().filter { startsWord(scalars, at: $0) }
            return zip(starts, starts.dropFirst() + [scalars.count]).map { start, end in
                String(String.UnicodeScalarView(scalars[start..<end])).lowercased()
            }
        }
    }

    private static let longestName = 64

    /// In lower case and without accents.
    static func folded(_ word: Substring.UnicodeScalarView) -> String {
        let word = String(word)
        // Much faster, and a long text can have many names.
        guard !isASCII(word) else { return word.lowercased() }
        return word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "\u{111}", with: "d")
    }

    private static func isASCII(_ word: String) -> Bool { word.utf8.allSatisfy { $0 < 0x80 } }
}
