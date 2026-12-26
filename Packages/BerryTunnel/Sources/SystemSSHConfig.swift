import BerryDriverKit
import Foundation

/// The ssh_config(5) file `/usr/bin/ssh` reads for one connection, passed
/// with `-F` so that no other configuration file is read, and the
/// known_hosts file it names.
///
/// Every value comes from a profile the user typed or from a path this app
/// chose, so each is checked before it is written, and written in double
/// quotes. A value with a quote, a backslash, a `#`, white space or a
/// control character could end the argument early or start another
/// directive; `%` and `$` are expanded by ssh as tokens and environment
/// variables in `User`, `HostName` and every path option (`ssh -G` of
/// OpenSSH 10.6 turns `User "a%hb${HOME}"` into the host name and the home
/// folder). Host names and paths are therefore limited to a list of allowed
/// characters; the user name, which may hold a backslash, white space or
/// letters outside ASCII, is escaped instead (`username`). Nothing
/// user-controlled reaches ssh's command line: it gets `-F <file>` and the
/// host alias only.
///
/// Each server of the route has a `Host` block of its own: the jump hosts
/// in order, then the SSH host. Each block after the first reaches its
/// server through the one before with `ProxyJump`, so ssh runs one ssh
/// per jump host (`ssh -W`), each with the same `-F` file and its own
/// block's settings.
///
/// The ssh of macOS 15.0, the oldest system the app runs on, is OpenSSH
/// 9.8p1 (Apple's OpenSSH-341). Every directive written here is in the
/// keyword table of its readconf.c, none of them as deprecated or
/// unsupported, and its `Ciphers`, `KexAlgorithms`, `HostKeyAlgorithms` and
/// `PubkeyAcceptedAlgorithms` take the `+` form. Its version.h reads
/// OpenSSH_9.8 p1. `SystemSSHConfigCompatibilityTests` reads the longest
/// route back with the ssh of the Mac it runs on, the macos-15 runner in CI.
struct SystemSSHConfig: Equatable {
    /// The name the `Host` block of the server at `index` of the route is
    /// known by. It is also the block's `HostKeyAlias`, so ssh looks that
    /// server's host key up under this name in the known_hosts file below,
    /// and nowhere else.
    static func alias(_ index: Int) -> String {
        "hop\(index)"
    }

    /// The alias of the SSH host, the one ssh is asked to connect to.
    var alias: String { Self.alias(jumps.count) }

    /// The empty file the ssh of the jump host known as `alias` creates in
    /// its working folder, the connection folder, once it has signed in.
    static func signedInMarker(_ alias: String) -> String {
        "signed-in-\(alias)"
    }

    /// A server the route passes through before `host`, signed in to with
    /// the key whose public half is at `publicKeyPath`, through the agent
    /// at `agentSocketPath`.
    struct Jump: Equatable {
        let host: String
        let port: Int
        let username: String
        let hostKeyCheck: HostKeyCheck
        let agentSocketPath: String
        let publicKeyPath: String
        /// The certificate to sign in with in place of the plain key.
        var certificatePath: String? = nil
        /// The outdated algorithms allowed for this server
        /// (`KnownHostsStore.legacyAlgorithms`) that this ssh supports.
        var legacyAlgorithms: [String] = []
        var connectTimeout = SystemSSHConfig.connectTimeout
    }

    /// Seconds a server has to accept the connection and to greet.
    static let connectTimeout = 15
    /// The same for a server behind one whose key is in the person's agent:
    /// it greets only once that one is signed in to, which can wait for the
    /// person. A server gives a sign-in two minutes (`LoginGraceTime` in
    /// sshd_config(5)).
    static let connectTimeoutBehindAgent = 120

    /// How ssh checks the server's host key, chosen from what
    /// `KnownHostsStore` holds for the hop.
    enum HostKeyCheck: Equatable {
        /// The full key is pinned and ssh can load it: it is the only line
        /// of the known_hosts file, and ssh refuses any other key without
        /// asking (`StrictHostKeyChecking yes`).
        case pinnedKey(SSHHostPublicKey)
        /// Only a fingerprint is pinned, which no known_hosts line can hold.
        /// ssh asks the askpass program, which answers with this
        /// fingerprint; ssh accepts the key only when it has this
        /// fingerprint.
        case pinnedFingerprint(String)
        /// Nothing is pinned. ssh asks the askpass program, which reports
        /// the key ssh shows and answers "no".
        case unknown

        /// What `KnownHostsStore` holds for `host:port`. A full key ssh
        /// cannot load (`SSHHostPublicKey.isLoadableByOpenSSH`) is checked by
        /// its fingerprint instead, since ssh would skip its line.
        static func from(_ store: KnownHostsStore, host: String, port: Int) -> HostKeyCheck {
            if let key = store.storedKey(host: host, port: port), key.isLoadableByOpenSSH {
                return .pinnedKey(key)
            }
            if let fingerprint = store.storedFingerprint(host: host, port: port) {
                return .pinnedFingerprint(fingerprint)
            }
            return .unknown
        }

        /// Whether ssh may ask the askpass program about the host key.
        var asks: Bool {
            if case .pinnedKey = self { return false }
            return true
        }
    }

    let host: String
    let port: Int
    let username: String
    let target: SSHForwardTarget
    /// The Unix domain socket ssh listens on for the connections it
    /// forwards to the target, created by ssh and removed by it on exit.
    /// Absolute, or `./name` relative to ssh's working folder.
    let forwardSocketPath: String
    let keepAlive: SSHKeepAlive
    let hostKeyCheck: HostKeyCheck
    /// The agent socket of `host`, each jump host having its own.
    /// Absolute, or `./name` relative to ssh's working folder.
    let agentSocketPath: String
    let publicKeyPath: String
    var certificatePath: String? = nil
    let knownHostsPath: String
    /// A port on 127.0.0.1 that ssh also forwards from, listed before the
    /// socket, for a client that cannot reach the socket by its path.
    /// `ssh_init_forwarding()` in ssh.c of OpenSSH 10.6p1 sets up the
    /// local forwards one after the other in the order of its list, which
    /// `ssh -G` of OpenSSH 10.6 prints in the order of this file, so the
    /// socket existing means this port listens too.
    var tcpForwardPort: Int? = nil
    /// The servers before `host`, in the order the route reaches them.
    var jumps: [Jump] = []
    /// The outdated algorithms allowed for `host` that this ssh supports.
    var legacyAlgorithms: [String] = []
    var connectTimeout = SystemSSHConfig.connectTimeout
    /// The index in the route of the server whose block logs at the level
    /// of `diagnosis`, for a run that finds out why ssh could not reach it
    /// or sign in to it.
    var diagnosedServer: Int? = nil
    var diagnosis: Diagnosis = .negotiation

    /// What a diagnosing run finds out, and so the `LogLevel` it needs.
    enum Diagnosis: Equatable {
        /// Which algorithm a server that shares none of a family with ssh
        /// offers (`SSHNegotiationFailure`), which ssh prints at `INFO`.
        case negotiation
        /// Whether an RSA key was skipped because the server accepts only
        /// SHA-1 `ssh-rsa` signatures (`SSHSignInFailure`), which ssh
        /// prints at `DEBUG` (debug1) only.
        case signIn

        var logLevel: String {
            switch self {
            case .negotiation: "INFO"
            case .signIn: "DEBUG"
            }
        }
    }

    /// The host key checks of the route's servers, in order.
    var hostKeyChecks: [HostKeyCheck] { jumps.map(\.hostKeyCheck) + [hostKeyCheck] }

    /// The configuration file. Throws `DriverError.connectionFailed` naming
    /// the first value that cannot be written safely.
    func render() throws -> String {
        let target = try Self.forwardTarget(target)
        let listen = try Self.socket(forwardSocketPath)
        if let tcpForwardPort, !(1...65535).contains(tcpForwardPort) {
            throw Self.refused("the forwarding port \(tcpForwardPort)")
        }
        let interval = keepAlive.interval.components.seconds
        guard interval >= 1, keepAlive.maxMissed >= 1 else {
            throw Self.refused("a keepalive of \(keepAlive.interval) with \(keepAlive.maxMissed) missed replies")
        }
        var blocks: [[String]] = []
        for (index, jump) in jumps.enumerated() {
            blocks.append(try block(
                index: index, host: jump.host, port: jump.port, username: jump.username,
                hostKeyCheck: jump.hostKeyCheck, agentSocketPath: jump.agentSocketPath,
                publicKeyPath: jump.publicKeyPath, certificatePath: jump.certificatePath,
                legacyAlgorithms: jump.legacyAlgorithms, interval: interval, connectTimeout: jump.connectTimeout))
        }
        let tcpForward = tcpForwardPort.map { ["  LocalForward \"127.0.0.1:\($0)\" \(target)"] } ?? []
        blocks.append(try block(
            index: jumps.count, host: host, port: port, username: username, hostKeyCheck: hostKeyCheck,
            agentSocketPath: agentSocketPath, publicKeyPath: publicKeyPath, certificatePath: certificatePath,
            legacyAlgorithms: legacyAlgorithms, interval: interval, connectTimeout: connectTimeout
        ) + [
            "  ExitOnForwardFailure yes",
            "  StreamLocalBindUnlink yes",
            "  StreamLocalBindMask 0177",
        ] + tcpForward + [
            "  LocalForward \(listen) \(target)",
        ])
        return blocks.map { $0.joined(separator: "\n") + "\n" }.joined()
    }

    /// The `Host` block of the server at `index` of the route.
    private func block(
        index: Int, host: String, port: Int, username: String, hostKeyCheck: HostKeyCheck, agentSocketPath: String,
        publicKeyPath: String, certificatePath: String?, legacyAlgorithms: [String], interval: Int64,
        connectTimeout: Int
    ) throws -> [String] {
        // Every server after the first is connected to by `ssh -W` on the
        // server before it, where a zone of this Mac means nothing.
        let hostName = try Self.hostName(host, allowsZone: index == 0)
        let user = try Self.username(username)
        guard (1...65535).contains(port) else { throw Self.refused("the SSH port \(port)") }
        let asks = hostKeyCheck.asks
        var added = try Self.legacyLines(legacyAlgorithms)
        if let certificatePath { added.append("  CertificateFile \(try Self.path(certificatePath))") }
        let proxyJump = index > 0 ? ["  ProxyJump \(Self.alias(index - 1))"] : []
        // Marks that the ssh of a jump host signed in, which ssh's errors
        // do not always tell (`SystemSSHError`). ssh runs `LocalCommand`
        // after signing in and before reading any reply to the channels it
        // opened: `ssh_session2()` calls `ssh_local_cmd()` before
        // `client_loop()` in ssh.c of OpenSSH 10.0p1, and with OpenSSH
        // 10.6p1 the mark of a jump host that could not forward is there
        // when ssh exits (recorded against local sshd). The command is a
        // constant with no `%` token and nothing from a profile, run by
        // `SHELL`, which the supervisor sets to /bin/sh, as ssh already runs
        // the `ProxyCommand` that `ProxyJump` makes. `:` writes nothing, so
        // nothing reaches the standard output that carries the `ssh -W`
        // connection, and the shell's own errors go to /dev/null.
        // `PermitLocalCommand` also allows `!` on the escape command line,
        // which needs a session reading input; the ssh of a jump host runs
        // with `-W` and has none.
        let marker = index < jumps.count ? [
            "  PermitLocalCommand yes",
            "  LocalCommand : </dev/null 2>/dev/null >\(Self.signedInMarker(Self.alias(index)))",
        ] : []
        return [
            "Host \(Self.alias(index))",
            "  HostName \(hostName)",
            "  Port \(port)",
            "  User \(user)",
            "  HostKeyAlias \(Self.alias(index))",
        ] + proxyJump + added + [
            // ssh signs in only through the agent the app serves for this
            // server; the public key tells ssh which key to offer.
            "  IdentityAgent \(try Self.socket(agentSocketPath))",
            "  IdentityFile \(try Self.path(publicKeyPath))",
            "  IdentitiesOnly yes",
            "  AddKeysToAgent no",
            "  ForwardAgent no",
            // Public-key sign-in only: ssh has no password or passphrase to
            // ask for, so the askpass program never sees a secret prompt.
            "  PreferredAuthentications publickey",
            "  PasswordAuthentication no",
            "  KbdInteractiveAuthentication no",
            "  BatchMode \(asks ? "no" : "yes")",
            "  StrictHostKeyChecking \(asks ? "ask" : "yes")",
            "  UserKnownHostsFile \(try Self.path(knownHostsPath))",
            "  GlobalKnownHostsFile /dev/null",
            "  HashKnownHosts no",
            "  UpdateHostKeys no",
            "  CheckHostIP no",
            "  ControlMaster no",
            "  ControlPath none",
            "  ServerAliveInterval \(interval)",
            "  ServerAliveCountMax \(keepAlive.maxMissed)",
            "  ConnectTimeout \(connectTimeout)",
            // Errors only: a server's banner is printed at INFO and would
            // mix text the server chose into what `SystemSSHError` reads.
            // A run diagnosing this server logs at the level that shows
            // what it looks for; the other blocks keep their servers'
            // banners out (each ssh of the route reads its own block's
            // `LogLevel`, observed with OpenSSH 10.6p1).
            // Whatever the level, what ssh chose for this connection.
            "  \(SSHServerAlgorithms.logOption)",
            "  LogLevel \(diagnosedServer == index ? diagnosis.logLevel : "ERROR")",
        ] + marker
    }

    /// The lines that add `algorithms` to their families' lists. The `+`
    /// form appends to ssh's default list, so every default algorithm is
    /// still preferred and an outdated one is used only with a server that
    /// offers nothing else (`ssh -G` of OpenSSH 10.6p1 lists it last). It
    /// also leaves the host key pin as it is: an `ssh-rsa` host key is
    /// checked against the known_hosts line of its alias like any other.
    ///
    /// Without the sign-in signature allowed, the list of signatures an
    /// RSA key signs in with is ssh's default, rsa-sha2-512 and
    /// rsa-sha2-256 without SHA-1 `ssh-rsa` (`ssh -G` of OpenSSH 10.6p1,
    /// `KEX_DEFAULT_PK_ALG` in myproposal.h of 9.8p1), so ssh skips the key
    /// with a server that accepts only `ssh-rsa` (`SSHSignInFailure`).
    static func legacyLines(_ algorithms: [String]) throws -> [String] {
        var byFamily: [SSHLegacyAlgorithmFamily: [String]] = [:]
        for name in algorithms {
            guard let family = SSHLegacyAlgorithm.family(of: name) else {
                throw refused("the algorithm \(name.debugDescription)")
            }
            byFamily[family, default: []].append(family.sshName(name))
        }
        return SSHLegacyAlgorithmFamily.allCases.compactMap { family in
            byFamily[family].map { "  \(family.directive) +\($0.joined(separator: ","))" }
        }
    }

    /// The known_hosts file: one line under its alias for each server whose
    /// full key is pinned, so ssh asks the askpass program about the others.
    var knownHosts: String {
        hostKeyChecks.enumerated().compactMap { index, check -> String? in
            guard case .pinnedKey(let key) = check else { return nil }
            return "\(Self.alias(index)) \(key.openSSHString)\n"
        }.joined()
    }

    // MARK: - Validation

    private static let hostCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:")
    private static let pathCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/.-_+@ ")

    /// A host name, IPv4 or IPv6 address, with an IPv6 zone after `%`
    /// allowed when `allowsZone`. `HostName` expands `%h` and `%%`
    /// (ssh_config(5), TOKENS), so the zone's `%` is written as `%%`.
    static func hostName(_ host: String, allowsZone: Bool = true) throws -> String {
        let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard let address = parts.first, isPlainHost(address),
              parts.count == 1 || (allowsZone && address.contains(":") && isZone(parts[1]))
        else { throw refused("the SSH host \(host.debugDescription)") }
        return "\"" + host.replacingOccurrences(of: "%", with: "%%") + "\""
    }

    /// The user name, in double quotes with each backslash doubled, so that
    /// a Windows domain account (`CORP\alice`), white space and letters
    /// outside ASCII reach ssh as typed. Inside a quoted value
    /// `argv_split()` in misc.c (identical in OpenSSH 9.8p1 and 10.6p1)
    /// takes `\\`, `\"` and `\'` as escapes and keeps every other
    /// byte up to the closing quote, `#` and white space included; only a
    /// newline ends the line. `SystemSSHUserNameTests` reads every name
    /// back with `ssh -G`.
    ///
    /// Refused, with the reason in the error:
    /// - a control character, which could end the line or hide text;
    /// - a line or paragraph separator (U+2028, U+2029), which ends the
    ///   line of an error message;
    /// - a format character (Unicode category Cf, e.g. U+202E, U+200B,
    ///   U+FEFF, U+00AD), which is not seen or reorders the text around
    ///   it, so the name an error shows would differ from the bytes the
    ///   server is sent. This also refuses U+200C and U+200D, which some
    ///   scripts and emoji sequences use;
    /// - `%`: OpenSSH 10.0 and later expand `%` tokens and `${…}` in `User`
    ///   (release-10.0, bz#3477) and read `%%` as `%`, while 9.8 and 9.9,
    ///   the ssh of macOS 15, expand nothing, so no spelling reaches both
    ///   as the same name;
    /// - what `valid_ruser()` of ssh.c in OpenSSH 10.0p1 refuses: any of
    ///   ``' ` " ; & < > | ( ) { }``, a leading `-`, a `-` after white space
    ///   and a trailing backslash. That release checks every configured
    ///   `User`, and macOS 26.0 to 26.2 ship it (Apple's OpenSSH-354.0.3,
    ///   version.h OpenSSH_10.0). From 10.1 on, a literal name is not
    ///   checked (release-10.1). The `{` rule also covers `${`, for which
    ///   ssh has no escape.
    static func username(_ user: String) throws -> String {
        func refuse(_ reason: String) -> DriverError {
            refused("the SSH user name \"\(shown(user))\"", because: reason)
        }
        let bytes = Array(user.utf8)
        guard !bytes.isEmpty else { throw refuse("it is empty") }
        guard bytes.count <= 255 else { throw refuse("it is longer than 255 bytes") }
        guard bytes[0] != UInt8(ascii: "-") else { throw refuse("it starts with -, \(refusedByOpenSSH10)") }
        let categories = user.unicodeScalars.map(\.properties.generalCategory)
        if categories.contains(.control) { throw refuse("it contains a control character") }
        if categories.contains(.lineSeparator) || categories.contains(.paragraphSeparator) {
            throw refuse("it contains a line or paragraph separator")
        }
        if categories.contains(.format) { throw refuse("it contains an invisible formatting character") }
        if bytes.contains(UInt8(ascii: "%")) {
            throw refuse(
                "it contains %, which OpenSSH 10.0 and later expand as a token and OpenSSH 9.8 and 9.9 (the ssh of "
                    + "macOS 15) keep as typed")
        }
        if let scalar = user.unicodeScalars.first(where: { userRefusedByOpenSSH10.contains($0) }) {
            throw refuse("it contains \(scalar), \(refusedByOpenSSH10)")
        }
        if bytes.last == UInt8(ascii: "\\") {
            throw refuse("it ends with \\, \(refusedByOpenSSH10)")
        }
        // `valid_ruser()` of OpenSSH 10.0p1 refuses a `-` after any byte
        // `isspace()` holds for, which depends on the locale:
        // `msetlocale()` in utf8.c of that release calls
        // `setlocale(LC_CTYPE, "")`, which reads LC_ALL, LC_CTYPE and LANG.
        // The supervisor passes ssh none of them (`SupervisorEnvironment`),
        // so ssh runs in the C locale, where the space is the only such
        // byte left once control characters are refused. In a UTF-8 locale
        // macOS's `isspace()` also holds for byte 0xA0 (measured on macOS
        // 27.3 with LANG=en_US.UTF-8), the last byte of U+00A0 (C2 A0) and
        // of `à` (C3 A0), so 10.0 would refuse `à-b` there and this check
        // would not.
        if zip(bytes, bytes.dropFirst()).contains(where: { $0 == UInt8(ascii: " ") && $1 == UInt8(ascii: "-") }) {
            throw refuse("it has - after white space, \(refusedByOpenSSH10)")
        }
        var quoted = String.UnicodeScalarView()
        for scalar in user.unicodeScalars {
            if scalar == "\\" { quoted.append(scalar) }
            quoted.append(scalar)
        }
        return "\"" + String(quoted) + "\""
    }

    private static let userRefusedByOpenSSH10 = Set("'`\";&<>|(){}".unicodeScalars)

    /// The end of the reason for a name `valid_ruser()` of OpenSSH 10.0p1
    /// refuses. The macOS releases are named because a user knows the
    /// version of macOS more readily than that of the ssh it ships.
    private static let refusedByOpenSSH10 = "which OpenSSH 10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name"

    /// `user` as typed, for an error message, with each character that
    /// would not be seen written as an escape: a control character, a line
    /// or paragraph separator, which would break the message's line, and a
    /// format character such as U+202E, which would reorder or hide the
    /// text around it. A backslash or quote is kept as it is, so that
    /// `CORP\` and `o'brien` read as they were typed.
    static func shown(_ user: String) -> String {
        var shown = ""
        for scalar in user.unicodeScalars {
            switch scalar {
            case "\n": shown += "\\n"
            case "\r": shown += "\\r"
            case "\t": shown += "\\t"
            case "\0": shown += "\\0"
            default:
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator, .format:
                    shown += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
                default: shown.unicodeScalars.append(scalar)
                }
            }
        }
        return shown
    }

    /// The target of the forward, `host:port`, an IPv6 address in brackets
    /// (`LocalForward` in ssh_config(5)). The forward is opened from the
    /// server, where an interface zone of this machine means nothing, so
    /// no `%` is allowed.
    static func forwardTarget(_ target: SSHForwardTarget) throws -> String {
        guard isPlainHost(Substring(target.host)), (1...65535).contains(target.port) else {
            throw refused("the forwarding target \(target.host.debugDescription) port \(target.port)")
        }
        let host = target.host.contains(":") ? "[\(target.host)]" : target.host
        return "\"\(host):\(target.port)\""
    }

    /// An absolute path this app chose. A path with `%` or `$` would be
    /// expanded, and `~` is expanded at the start, so neither is allowed.
    static func path(_ path: String) throws -> String {
        guard path.hasPrefix("/"), path.allSatisfy(pathCharacters.contains) else {
            throw refused("the path \(path.debugDescription)")
        }
        return "\"\(path)\""
    }

    /// A socket path: absolute, or a single name after `./`, relative to
    /// the working folder of ssh and the supervisor. `LocalForward` takes a
    /// value as a socket path only when it contains a `/` (`ssh -G` of
    /// OpenSSH 10.6 prints `./f` back as the listening path).
    static func socket(_ path: String) throws -> String {
        if path.hasPrefix("./") {
            let name = path.dropFirst(2)
            guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), name.allSatisfy(pathCharacters.contains),
                  !name.contains(" ")
            else { throw refused("the socket \(path.debugDescription)") }
            return "\"\(path)\""
        }
        return try Self.path(path)
    }

    private static func isPlainHost(_ host: Substring) -> Bool {
        !host.isEmpty && host.count <= 255 && !host.hasPrefix("-") && host.allSatisfy(hostCharacters.contains)
    }

    private static func isZone(_ zone: Substring) -> Bool {
        !zone.isEmpty && zone.count <= 64
            && zone.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
    }

    private static func refused(_ what: String, because reason: String? = nil) -> DriverError {
        .connectionFailed("SSH: \(what) cannot be passed to the system ssh" + (reason.map { ": \($0)" } ?? ""))
    }
}
