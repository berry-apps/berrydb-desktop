/// What the app tells the supervisor on its command line, and what the
/// supervisor reports back on its standard output. None of it is secret:
/// the private key reaches the supervisor only on its standard input
/// (`KeyFrame`), never in an argument or the environment, which other
/// processes of the same user can read.
public struct SupervisorOptions: Equatable, Sendable {
    public var sshPath: String
    public var sshAgentPath: String
    public var sshAddPath: String
    /// The ssh_config file ssh reads with `-F`, and the `Host` alias it
    /// connects to.
    public var configPath: String
    public var alias: String
    /// Where ssh-agent listens; the config's `IdentityAgent`.
    public var agentSocketPath: String
    /// How long the agent keeps the key (`ssh-add -t`): long enough to sign
    /// in, after which ssh never needs it again on the same connection.
    public var keyLifetimeSeconds: Int
    /// nil when ssh does not ask about the host key (the config's
    /// `StrictHostKeyChecking yes`).
    public var askpass: AskpassOptions?

    public struct AskpassOptions: Equatable, Sendable {
        /// The fingerprint pinned for the host, nil on first use.
        public var pin: String?
        /// The file the askpass program writes the fingerprint ssh showed
        /// to, so the app can report it when ssh refuses the key.
        public var reportPath: String

        public init(pin: String?, reportPath: String) {
            self.pin = pin
            self.reportPath = reportPath
        }
    }

    public init(
        sshPath: String = "/usr/bin/ssh", sshAgentPath: String = "/usr/bin/ssh-agent",
        sshAddPath: String = "/usr/bin/ssh-add", configPath: String, alias: String, agentSocketPath: String,
        keyLifetimeSeconds: Int, askpass: AskpassOptions?
    ) {
        self.sshPath = sshPath
        self.sshAgentPath = sshAgentPath
        self.sshAddPath = sshAddPath
        self.configPath = configPath
        self.alias = alias
        self.agentSocketPath = agentSocketPath
        self.keyLifetimeSeconds = keyLifetimeSeconds
        self.askpass = askpass
    }

    public static let command = "supervise"

    /// The supervisor's arguments after the program name.
    public var arguments: [String] {
        var arguments = [
            Self.command, "--ssh", sshPath, "--ssh-agent", sshAgentPath, "--ssh-add", sshAddPath,
            "--config", configPath, "--alias", alias, "--agent-socket", agentSocketPath,
            "--key-lifetime", String(keyLifetimeSeconds),
        ]
        if let askpass {
            arguments += ["--askpass-report", askpass.reportPath]
            if let pin = askpass.pin { arguments += ["--askpass-pin", pin] }
        }
        return arguments
    }

    /// Reads `arguments` as `arguments` writes them; nil for anything else.
    public init?(arguments: [String]) {
        guard arguments.first == Self.command, arguments.count % 2 == 1 else { return nil }
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let name = arguments[index]
            guard name.hasPrefix("--"), values[name] == nil else { return nil }
            values[name] = arguments[index + 1]
            index += 2
        }
        guard let ssh = values.removeValue(forKey: "--ssh"),
              let agent = values.removeValue(forKey: "--ssh-agent"),
              let add = values.removeValue(forKey: "--ssh-add"),
              let config = values.removeValue(forKey: "--config"),
              let alias = values.removeValue(forKey: "--alias"),
              let socket = values.removeValue(forKey: "--agent-socket"),
              let lifetime = values.removeValue(forKey: "--key-lifetime").flatMap(Int.init), lifetime > 0
        else { return nil }
        let report = values.removeValue(forKey: "--askpass-report")
        let pin = values.removeValue(forKey: "--askpass-pin")
        guard values.isEmpty, report != nil || pin == nil else { return nil }
        self.init(
            sshPath: ssh, sshAgentPath: agent, sshAddPath: add, configPath: config, alias: alias,
            agentSocketPath: socket, keyLifetimeSeconds: lifetime,
            askpass: report.map { AskpassOptions(pin: pin, reportPath: $0) })
    }
}

/// The environment ssh passes on to the askpass program it runs. Its
/// presence is what makes the supervisor's executable act as the askpass
/// program.
public enum AskpassEnvironment {
    public static let role = "BERRYDB_SSH_ROLE"
    public static let roleValue = "askpass"
    public static let alias = "BERRYDB_SSH_ASKPASS_ALIAS"
    public static let pin = "BERRYDB_SSH_ASKPASS_PIN"
    public static let report = "BERRYDB_SSH_ASKPASS_REPORT"
}

/// One line the supervisor writes to its standard output for each process
/// it starts, `sentinel <pid>`, `agent <pid>` or `ssh <pid>`, so the app
/// can record it and end it should the supervisor itself be killed.
public struct ChildReport: Equatable, Sendable {
    /// `sentinel` is the stopped process that keeps the others' process
    /// group able to be hung up when the supervisor dies.
    public enum Role: String, Sendable { case sentinel, agent, ssh }
    public let role: Role
    public let pid: Int32

    public init(role: Role, pid: Int32) {
        self.role = role
        self.pid = pid
    }

    public var line: String { "\(role.rawValue) \(pid)\n" }

    public init?(line: Substring) {
        let parts = line.split(separator: " ")
        guard parts.count == 2, let role = Role(rawValue: String(parts[0])), let pid = Int32(parts[1]), pid > 1
        else { return nil }
        self.init(role: role, pid: pid)
    }
}

/// The private key on the supervisor's standard input: its length as four
/// bytes, most significant first, then the key file. The input then stays
/// open; its end tells the supervisor the app has gone.
public enum KeyFrame {
    /// The byte the app writes after the key once ssh has signed in. ssh
    /// needs the agent for that one signature only, so the supervisor then
    /// ends the agent.
    public static let ready = UInt8(ascii: "R")

    /// Key files are a few kilobytes; anything far larger is refused.
    public static let maximumLength = 1 << 20

    public static func header(length: Int) -> [UInt8] {
        precondition((1...maximumLength).contains(length))
        return [UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
                UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)]
    }

    public static func length(header: [UInt8]) -> Int? {
        guard header.count == 4 else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        return (1...maximumLength).contains(length) ? length : nil
    }
}

/// Exit statuses of the supervisor other than ssh's own, which it passes
/// on when ssh ends.
public enum SupervisorExit {
    /// ssh-agent or ssh-add failed, or the key never arrived. Chosen
    /// outside the statuses ssh uses: 0, 255 and a remote command's own.
    public static let setupFailed: Int32 = 70
    /// The supervisor was started with arguments it does not read.
    public static let usage: Int32 = 64
}
