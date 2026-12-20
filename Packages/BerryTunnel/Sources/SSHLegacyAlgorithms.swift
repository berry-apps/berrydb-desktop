import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers

/// A family of algorithms the ssh of macOS still supports but no longer
/// offers by default, which old servers may offer alone. `ssh -F /dev/null
/// -G` of OpenSSH 10.6p1 lists no `ssh-rsa` host key algorithm, no SHA-1
/// key exchange and no CBC cipher, while `ssh -Q` still lists them.
public enum SSHLegacyAlgorithmFamily: String, CaseIterable, Sendable {
    case keyExchange
    case hostKey
    case cipher

    /// The ssh_config(5) directive that takes the family's list.
    var directive: String {
        switch self {
        case .keyExchange: "KexAlgorithms"
        case .hostKey: "HostKeyAlgorithms"
        case .cipher: "Ciphers"
        }
    }

    /// The `ssh -Q` query that lists every algorithm of the family ssh
    /// supports. `key-sig` is the list `HostKeyAlgorithms` takes (ssh(1)).
    var query: String {
        switch self {
        case .keyExchange: "kex"
        case .hostKey: "key-sig"
        case .cipher: "cipher"
        }
    }

    /// The words ssh names the family with when no algorithm of it is in
    /// common: `ssh_err()` in ssherr.c of OpenSSH, as OpenSSH 10.6p1 printed
    /// them against an sshd of this Mac.
    var failureWords: String {
        switch self {
        case .keyExchange: "key exchange method"
        case .hostKey: "host key type"
        case .cipher: "cipher"
        }
    }

    /// The outdated algorithms of the family that may be allowed, strongest
    /// first. DSA host keys are not among them: OpenSSH 10.0 removed them.
    var allowed: [String] {
        switch self {
        case .keyExchange: ["diffie-hellman-group14-sha1", "diffie-hellman-group-exchange-sha1", "diffie-hellman-group1-sha1"]
        case .hostKey: ["ssh-rsa"]
        case .cipher: ["aes256-cbc", "aes192-cbc", "aes128-cbc", "3des-cbc"]
        }
    }
}

public enum SSHLegacyAlgorithm {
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
        return lists[family]?.contains(name) == true
    }

    /// The strongest outdated algorithm of `family` that the server offers
    /// and this ssh supports, nil when there is none.
    func choose(_ family: SSHLegacyAlgorithmFamily, offer: [String]) -> String? {
        family.allowed.first { offer.contains($0) && lists[family]?.contains($0) == true }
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

    /// The standard output of `path`, waited for with `waitpid`.
    /// `Foundation.Process` is not used: its wait runs the calling thread's
    /// run loop.
    private static func run(_ path: String, _ arguments: [String]) throws -> String {
        let output = try Spawn.pipe()
        let pid: pid_t
        do {
            pid = try Spawn.start(
                path, arguments: arguments, environment: [:], stdin: .devNull, stdout: .descriptor(output.write),
                stderr: .devNull, newSession: false)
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
              let family = SSHLegacyAlgorithmFamily.allCases.first(where: { $0.failureWords == reason[..<found.lowerBound] })
        else { return nil }
        let names = reason[found.upperBound...].split(separator: ",", omittingEmptySubsequences: false)
        guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty && $0.count <= 64 && $0.allSatisfy(Self.nameCharacters.contains) })
        else { return nil }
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
