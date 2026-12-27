/// The answers of the askpass program ssh runs (`SSH_ASKPASS`, with
/// `SSH_ASKPASS_REQUIRE=force`), which gets the prompt as its only argument
/// and prints the answer.
///
/// The connections that run through it sign in with a key held by an
/// agent, so the only question it answers itself is whether to trust the
/// server's host key. Whether ssh may open another forward is for the app
/// to say. ssh accepts a fingerprint as the answer and compares it with
/// the key the server holds (`confirm()` in sshconnect.c of OpenSSH 10.6),
/// so the answer is a fingerprint, never "yes": a pinned host is answered
/// with the pin, and ssh refuses a server whose key does not match it. A host
/// without a pin is refused, and the app asks the person about the key.
public enum Askpass {
    public enum Reply: Equatable, Sendable {
        /// Printed on standard output, followed by a line break.
        case answer(String)
        /// The app decides. Its yes is printed as "yes", and anything else
        /// is a refusal: ssh takes an empty answer for a yes
        /// (`ask_permission()` in readpass.c of OpenSSH 10.6p1).
        case askApp
        /// Nothing is printed and the program exits with a failure, which
        /// ssh reads as a cancelled prompt.
        case refuse
    }

    /// How ssh begins the question whether it may open a local forward it was
    /// asked for on its control socket (`mux_master_process_open_fwd()` in
    /// mux.c of OpenSSH 10.6p1). Its questions about anything else that can
    /// be asked for there, such as a shell or a proxy, are refused.
    public static let forwardQuestion = "Open local forward "

    /// The app's answer to a question passed on to it: the number that came
    /// before the question, and 1 for a yes or 0.
    public static let answerLength = questionNumberLength + 1
    public static let questionNumberLength = 8

    /// The reply to `prompt`, and the host and the key ssh showed when the
    /// prompt is the host key question about one of `hosts`. Each host's
    /// `pin` is the fingerprint pinned for it, or nil when none is; the key
    /// ssh then records is checked against the pins before the connection is used. Through jump
    /// hosts, the ssh of each server asks about that server only, under its
    /// own alias.
    ///
    /// A host key question about another alias, one without a SHA-256
    /// fingerprint, ssh asking again because the answer did not match its
    /// key, and any other yes/no question are all answered "no": ssh asks
    /// the same question again and again until it gets yes, no or the
    /// fingerprint (observed with OpenSSH 10.6p1). Any other prompt, such as
    /// a passphrase or password prompt, is refused.
    public static func reply(
        to prompt: String, hosts: [AskpassHost], asksAppAboutForwards: Bool = false
    ) -> (reply: Reply, presented: (alias: String, key: PresentedKey)?) {
        if asksAppAboutForwards, prompt.hasPrefix(forwardQuestion) { return (.askApp, nil) }
        for host in hosts {
            if let presented = keyInQuestion(prompt, alias: host.alias) {
                return (.answer(host.pin ?? "no"), (host.alias, presented))
            }
        }
        if prompt.contains("(yes/no") || prompt.hasPrefix("Please type 'yes', 'no'") {
            return (.answer("no"), nil)
        }
        return (.refuse, nil)
    }

    /// The host key ssh asks about.
    public struct PresentedKey: Equatable, Sendable {
        /// As ssh names it, such as `ED25519`.
        public let type: String
        public let fingerprint: String

        public init(type: String, fingerprint: String) {
            self.type = type
            self.fingerprint = fingerprint
        }

        /// The one line of the report file, and back.
        public var report: String { "\(fingerprint) \(type)\n" }
        public init?(report: String) {
            let fields = report.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, isSHA256Fingerprint(fields[0]) else { return nil }
            self.init(type: String(fields[1]), fingerprint: String(fields[0]))
        }
    }

    /// The file in the report folder the askpass program writes the key ssh
    /// showed for `alias` to.
    public static func reportFileName(alias: String) -> String {
        "presented-\(alias)"
    }

    /// The key in ssh's question about an unknown host key, when
    /// `prompt` is that question about `alias`. OpenSSH 9.8 writes the
    /// fingerprint line as `ED25519 key fingerprint is SHA256:<hash>.`, and
    /// OpenSSH 10.6 as `RSA key fingerprint is: SHA256:<hash>`.
    static func keyInQuestion(_ prompt: String, alias: String) -> PresentedKey? {
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix("The authenticity of host '\(alias) ("),
              first.hasSuffix("can't be established."),
              let last = lines.last, last.hasPrefix("Are you sure you want to continue connecting (yes/no/[fingerprint])?")
        else { return nil }
        let keys = lines.compactMap { line -> PresentedKey? in
            guard let range = line.firstRange(of: " key fingerprint is") else { return nil }
            var rest = line[range.upperBound...]
            if rest.hasPrefix(":") { rest = rest.dropFirst() }
            guard rest.hasPrefix(" ") else { return nil }
            rest = rest.dropFirst()
            if rest.hasSuffix(".") { rest = rest.dropLast() }
            let type = line[..<range.lowerBound]
            guard isSHA256Fingerprint(rest), !type.isEmpty, !type.contains(where: \.isWhitespace) else { return nil }
            return PresentedKey(type: String(type), fingerprint: String(rest))
        }
        return keys.count == 1 ? keys[0] : nil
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

/// A host ssh may ask the askpass program about: its alias in the ssh
/// configuration, and the fingerprint pinned for it, nil when none is.
public struct AskpassHost: Equatable, Sendable {
    public var alias: String
    public var pin: String?

    public init(alias: String, pin: String? = nil) {
        self.alias = alias
        self.pin = pin
    }

    /// `hop0,hop1=SHA256:…`: neither an alias nor a fingerprint contains a
    /// comma or an equals sign.
    public static func encode(_ hosts: [AskpassHost]) -> String {
        hosts.map { host in host.pin.map { "\(host.alias)=\($0)" } ?? host.alias }.joined(separator: ",")
    }

    /// The hosts `encode` wrote; nil for anything else, an empty list
    /// included. An alias is `hop` and a number, so it can name a report
    /// file without leaving the report folder.
    public static func decode(_ text: String) -> [AskpassHost]? {
        var hosts: [AskpassHost] = []
        for entry in text.split(separator: ",", omittingEmptySubsequences: false) {
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let alias = parts[0]
            guard alias.hasPrefix("hop"), alias.count > 3, alias.dropFirst(3).allSatisfy(\.isASCII),
                  alias.dropFirst(3).allSatisfy(\.isNumber), !hosts.contains(where: { $0.alias == alias })
            else { return nil }
            if parts.count == 2 {
                guard Askpass.isSHA256Fingerprint(parts[1]) else { return nil }
                hosts.append(AskpassHost(alias: String(alias), pin: String(parts[1])))
            } else {
                hosts.append(AskpassHost(alias: String(alias)))
            }
        }
        return hosts.isEmpty ? nil : hosts
    }
}
