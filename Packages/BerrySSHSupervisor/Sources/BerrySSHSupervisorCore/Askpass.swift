/// The answers of the askpass program ssh runs (`SSH_ASKPASS`, with
/// `SSH_ASKPASS_REQUIRE=force`), which gets the prompt as its only argument
/// and prints the answer.
///
/// The connections that run through it sign in with a key held by an
/// agent, so the only question it answers is whether to trust the server's
/// host key. ssh accepts a fingerprint as the answer and compares it with
/// the key the server holds (`confirm()` in sshconnect.c of OpenSSH 10.6),
/// so the answer is a fingerprint, never "yes": a pinned host is answered
/// with the pin, and ssh refuses a server whose key does not match it.
public enum Askpass {
    public enum Reply: Equatable, Sendable {
        /// Printed on standard output, followed by a line break.
        case answer(String)
        /// Nothing is printed and the program exits with a failure, which
        /// ssh reads as a cancelled prompt.
        case refuse
    }

    /// The reply to `prompt` for the host ssh knows as `alias`, and the
    /// fingerprint ssh showed when the prompt is the host key question.
    /// `pin` is the fingerprint pinned for the host, or nil on first use,
    /// when the fingerprint shown is the answer; the key ssh then records is
    /// checked against the pins before the connection is used.
    ///
    /// A host key question about another alias, one without a SHA-256
    /// fingerprint, ssh asking again because the answer did not match its
    /// key, and any other yes/no question are all answered "no": ssh asks
    /// the same question again and again until it gets yes, no or the
    /// fingerprint (observed with OpenSSH 10.6p1). Any other prompt, such as
    /// a passphrase or password prompt, is refused.
    public static func reply(to prompt: String, alias: String, pin: String?) -> (reply: Reply, presented: String?) {
        if let presented = hostKeyQuestionFingerprint(prompt, alias: alias) {
            return (.answer(pin ?? presented), presented)
        }
        if prompt.contains("(yes/no") || prompt.hasPrefix("Please type 'yes', 'no'") {
            return (.answer("no"), nil)
        }
        return (.refuse, nil)
    }

    /// The fingerprint in ssh's question about an unknown host key, when
    /// `prompt` is that question about `alias`. OpenSSH 9.8 writes the
    /// fingerprint line as `ED25519 key fingerprint is SHA256:<hash>.`, and
    /// OpenSSH 10.6 as `RSA key fingerprint is: SHA256:<hash>`.
    static func hostKeyQuestionFingerprint(_ prompt: String, alias: String) -> String? {
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix("The authenticity of host '\(alias) ("),
              first.hasSuffix("can't be established."),
              let last = lines.last, last.hasPrefix("Are you sure you want to continue connecting (yes/no/[fingerprint])?")
        else { return nil }
        let fingerprints = lines.compactMap { line -> String? in
            guard let range = line.firstRange(of: " key fingerprint is") else { return nil }
            var rest = line[range.upperBound...]
            if rest.hasPrefix(":") { rest = rest.dropFirst() }
            guard rest.hasPrefix(" ") else { return nil }
            rest = rest.dropFirst()
            if rest.hasSuffix(".") { rest = rest.dropLast() }
            return isSHA256Fingerprint(rest) ? String(rest) : nil
        }
        return fingerprints.count == 1 ? fingerprints[0] : nil
    }

    /// `SHA256:` and the 43 characters of unpadded base64 of a 32-byte
    /// hash, as ssh prints it.
    public static func isSHA256Fingerprint(_ text: Substring) -> Bool {
        guard text.hasPrefix("SHA256:") else { return false }
        let hash = text.dropFirst("SHA256:".count)
        return hash.count == 43 && hash.utf8.allSatisfy { byte in
            (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "+")
                || byte == UInt8(ascii: "/")
        }
    }
}
