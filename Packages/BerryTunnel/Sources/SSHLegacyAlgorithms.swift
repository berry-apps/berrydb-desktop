import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers

/// A family of algorithms the ssh of macOS still supports but no longer
/// offers by default, which old servers may offer alone. `ssh -F /dev/null
/// -G` of OpenSSH 10.6p1 lists no `ssh-rsa` host key algorithm, no SHA-1
/// key exchange, no CBC cipher and no SHA-1 `ssh-rsa` signature for an RSA
/// key, while `ssh -Q` still lists them.
public enum SSHLegacyAlgorithmFamily: String, CaseIterable, Sendable {
    case keyExchange
    case hostKey
    case cipher
    /// The signature an RSA key signs in with. A server older than OpenSSH
    /// 7.2 verifies only SHA-1 `ssh-rsa` signatures.
    case signIn

    /// The ssh_config(5) directive that takes the family's list.
    var directive: String {
        switch self {
        case .keyExchange: "KexAlgorithms"
        case .hostKey: "HostKeyAlgorithms"
        case .cipher: "Ciphers"
        case .signIn: "PubkeyAcceptedAlgorithms"
        }
    }

    /// The `ssh -Q` query that lists every algorithm of the family ssh
    /// supports. `key-sig` is the list `HostKeyAlgorithms` takes and `sig`
    /// the signature algorithms (ssh(1)); both are queries of OpenSSH 9.8p1
    /// and 10.6p1 (ssh.c).
    var query: String {
        switch self {
        case .keyExchange: "kex"
        case .hostKey: "key-sig"
        case .cipher: "cipher"
        case .signIn: "sig"
        }
    }

    /// The words ssh names the family with when no algorithm of it is in
    /// common: `ssh_err()` in ssherr.c of OpenSSH 10.6p1, which printed them
    /// so against an sshd of this Mac. nil for the sign-in signature, which
    /// ssh does not negotiate: it skips a key that has none in common with
    /// the server (`SSHSignInFailure`).
    var failureWords: String? {
        switch self {
        case .keyExchange: "key exchange method"
        case .hostKey: "host key type"
        case .cipher: "cipher"
        case .signIn: nil
        }
    }

    /// The outdated algorithms of the family that may be allowed, strongest
    /// first, by the names the store and the question use. DSA host keys
    /// are not among them: OpenSSH 10.0 removed them. The sign-in
    /// signature's name is not ssh's: `ssh-rsa` already names the host key
    /// algorithm, and allowing one does not allow the other.
    var allowed: [String] {
        switch self {
        case .keyExchange: ["diffie-hellman-group14-sha1", "diffie-hellman-group-exchange-sha1", "diffie-hellman-group1-sha1"]
        case .hostKey: ["ssh-rsa"]
        case .cipher: ["aes256-cbc", "aes192-cbc", "aes128-cbc", "3des-cbc"]
        case .signIn: [SSHLegacyAlgorithm.rsaSHA1SignIn]
        }
    }

    /// The name ssh knows the allowed algorithm `name` of this family by.
    func sshName(_ name: String) -> String {
        name == SSHLegacyAlgorithm.rsaSHA1SignIn ? "ssh-rsa" : name
    }
}

public enum SSHLegacyAlgorithm {
    /// Signing in with an RSA key by a SHA-1 `ssh-rsa` signature (RFC 4253
    /// section 6.6), which `PubkeyAcceptedAlgorithms +ssh-rsa` allows.
    public static let rsaSHA1SignIn = DriverError.sshSHA1SignInAlgorithm

    /// The family of an algorithm that may be allowed, nil for any other
    /// name. Every name written to the ssh configuration or kept in the
    /// store passes this check, so neither can carry anything else.
    public static func family(of name: String) -> SSHLegacyAlgorithmFamily? {
        SSHLegacyAlgorithmFamily.allCases.first { $0.allowed.contains(name) }
    }
}

/// What the installed ssh supports, as `ssh -Q` lists it.
struct SSHAlgorithmSupport: Sendable, Equatable {
    let lists: [SSHLegacyAlgorithmFamily: Set<String>]

    func supports(_ name: String) -> Bool {
        guard let family = SSHLegacyAlgorithm.family(of: name) else { return false }
        return lists[family]?.contains(family.sshName(name)) == true
    }

    /// The strongest outdated algorithm of `family` that the server offers
    /// and this ssh supports, nil when there is none.
    func choose(_ family: SSHLegacyAlgorithmFamily, offer: [String]) -> String? {
        family.allowed.first { offer.contains(family.sshName($0)) && supports($0) }
    }

    /// Asks `ssh` with `ssh -Q`, a fixed program and fixed arguments, run
    /// with an empty environment. A query that fails lists nothing, so
    /// nothing of that family is allowed.
    static func query(ssh: String = "/usr/bin/ssh") -> SSHAlgorithmSupport {
        var lists: [SSHLegacyAlgorithmFamily: Set<String>] = [:]
        for family in SSHLegacyAlgorithmFamily.allCases {
            let output = (try? run(ssh, ["ssh", "-Q", family.query])) ?? ""
            lists[family] = Set(output.split(whereSeparator: \.isNewline).map(String.init))
        }
        return SSHAlgorithmSupport(lists: lists)
    }

    private static let cached = NIOLockedValueBox<SSHAlgorithmSupport?>(nil)

    /// `query()` once per run of the app: it is asked only when a server
    /// needs an outdated algorithm, and the ssh of macOS changes only with
    /// the system.
    static func system() -> SSHAlgorithmSupport {
        cached.withLockedValue { cached in
            if let cached { return cached }
            let support = query()
            cached = support
            return support
        }
    }

    /// What `ssh -V` prints, on its standard error, such as "OpenSSH_10.6p1,
    /// LibreSSL 3.3.6". Empty when it cannot be asked.
    static func version(ssh: String = "/usr/bin/ssh") -> String {
        (try? run(ssh, ["ssh", "-V"], readsErrors: true)) ?? ""
    }

    /// The standard output of `path`, or its standard error, waited for with
    /// `waitpid`. `Foundation.Process` is not used: its wait runs the calling
    /// thread's run loop.
    private static func run(_ path: String, _ arguments: [String], readsErrors: Bool = false) throws -> String {
        let output = try Spawn.pipe()
        let pid: pid_t
        do {
            pid = try Spawn.start(
                path, arguments: arguments, environment: [:], stdin: .devNull,
                stdout: readsErrors ? .devNull : .descriptor(output.write),
                stderr: readsErrors ? .descriptor(output.write) : .devNull, newSession: false)
        } catch {
            close(output.read)
            close(output.write)
            throw error
        }
        close(output.write)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(output.read, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        close(output.read)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return String(decoding: data, as: UTF8.self)
    }
}

/// The line the system ssh prints when a server shares no algorithm of a
/// family with it, for instance "Unable to negotiate with 127.0.0.1 port
/// 42911: no matching key exchange method found. Their offer:
/// diffie-hellman-group14-sha1,ext-info-s" (OpenSSH 10.6p1,
/// `sshpkt_vfatal()` in packet.c). ssh prints it at `LogLevel INFO` and
/// exits.
struct SSHNegotiationFailure: Equatable {
    let family: SSHLegacyAlgorithmFamily
    /// The address ssh connected to, or `UNKNOWN` with port 65535 for a
    /// server it reached through `ProxyJump`, whose connection is a pipe
    /// (observed with OpenSSH 10.6p1).
    let remoteHost: String
    let remotePort: Int
    let offer: [String]

    private static let nameCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@.-_+")

    /// Whether `text` can be the name of an algorithm or a method (RFC 4251,
    /// section 6).
    static func isName(_ text: Substring) -> Bool {
        !text.isEmpty && text.count <= 64 && text.allSatisfy(nameCharacters.contains)
    }

    init?(line: Substring) {
        let prefix = "Unable to negotiate with "
        guard line.hasPrefix(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count)
        guard let colon = rest.range(of: ": no matching ") else { return nil }
        let remote = rest[..<colon.lowerBound]
        guard let portRange = remote.range(of: " port ", options: .backwards),
              let port = Int(remote[portRange.upperBound...]), (1...65535).contains(port)
        else { return nil }
        let host = remote[..<portRange.lowerBound]
        guard !host.isEmpty, !host.contains(" ") else { return nil }
        let reason = rest[colon.upperBound...]
        let offerMarker = " found. Their offer: "
        guard let found = reason.range(of: offerMarker),
              let family = SSHLegacyAlgorithmFamily.allCases.first(where: {
                  $0.failureWords.map { $0 == reason[..<found.lowerBound] } ?? false
              })
        else { return nil }
        let names = reason[found.upperBound...].split(separator: ",", omittingEmptySubsequences: false)
        guard !names.isEmpty, names.allSatisfy(Self.isName) else { return nil }
        self.family = family
        self.remoteHost = String(host)
        self.remotePort = port
        self.offer = names.map(String.init)
    }

    init?(line: String) {
        self.init(line: Substring(line))
    }

    /// The failure on the last line of `stderr`, the only line read: ssh
    /// exits right after printing it, and any earlier line could be a
    /// banner, text the server chose.
    static func last(in stderr: String) -> SSHNegotiationFailure? {
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last.flatMap { SSHNegotiationFailure(line: $0) }
    }

    /// Whether the line can be about the server at `index` of the route,
    /// whose port is `port`: only the first server is reached over TCP.
    func names(serverAt index: Int, port: Int) -> Bool {
        index == 0 ? remoteHost != "UNKNOWN" && remotePort == port : remoteHost == "UNKNOWN" && remotePort == 65535
    }
}

/// Why ssh did not sign in with an RSA key, read from what it prints at
/// `LogLevel DEBUG` for that server alone. ssh skips the key, and never
/// asks the agent to sign, when the only RSA signature the server accepts
/// is SHA-1 `ssh-rsa` and `ssh-rsa` is not in its
/// `PubkeyAcceptedAlgorithms` (`key_sig_algorithm()` in sshconnect2.c of
/// OpenSSH 9.8p1 and 10.6p1). It prints one of two lines, depending on the
/// server:
/// - a server that lists signatures in `server-sig-algs` without
///   rsa-sha2-256 or rsa-sha2-512: "Skipping ssh-rsa key <file> -
///   corresponding algorithm not supported by server" (`pubkey_prepare()`;
///   observed with ssh 10.6p1 against sshd 10.6p1 restricted with
///   `PubkeyAcceptedAlgorithms ssh-rsa`);
/// - a server that sends no `server-sig-algs`, as one older than OpenSSH
///   7.2: "send_pubkey_test: no mutual signature algorithm"
///   (`send_pubkey_test()`; observed with ssh 10.6p1 against sshd
///   6.6.1p1 of the ubuntu:14.04 image, which signed in once `ssh-rsa`
///   was allowed).
///
/// At DEBUG ssh also prints text the server chose, such as its banner,
/// which may hold line breaks. Only whole lines equal to these are read;
/// a server that forges one gets a question the user can decline, never a
/// signature.
enum SSHSignInFailure {
    private static let serverSigAlgsPrefix = "debug1: kex_ext_info_client_parse: server-sig-algs=<"
    private static let noMutualSignature = "debug1: send_pubkey_test: no mutual signature algorithm"

    /// Whether `stderr` shows that the server accepts no RSA signature but
    /// SHA-1 `ssh-rsa` from the key whose public half ssh read from
    /// `publicKeyPath`.
    static func needsSHA1(stderr: String, publicKeyPath: String) -> Bool {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        // ssh keeps the last list the server sent (`kex_ext_info_client_parse()`
        // in kex.c of OpenSSH 10.6p1); this sshd sent it twice.
        let serverSigAlgs = lines.last { $0.hasPrefix(serverSigAlgsPrefix) && $0.hasSuffix(">") }
            .map { $0.dropFirst(serverSigAlgsPrefix.count).dropLast().split(separator: ",").map(String.init) }
        guard let serverSigAlgs else { return lines.contains(noMutualSignature) }
        let skipped = "debug1: Skipping ssh-rsa key \(publicKeyPath) - corresponding algorithm not supported by server"
        return serverSigAlgs.contains("ssh-rsa") && !serverSigAlgs.contains("rsa-sha2-256")
            && !serverSigAlgs.contains("rsa-sha2-512") && lines.contains(skipped)
    }
}
