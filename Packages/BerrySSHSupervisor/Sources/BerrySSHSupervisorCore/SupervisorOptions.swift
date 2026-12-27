/// What the app tells the supervisor on its command line, and what the
/// supervisor reports back on its standard output. None of it is secret,
/// and no secret reaches the supervisor at all: ssh signs in through the
/// agent the app serves on the sockets the supervisor binds.
public struct SupervisorOptions: Equatable, Sendable {
    public var sshPath: String
    /// The ssh_config file ssh reads with `-F`, and the `Host` alias it
    /// connects to: the SSH host, behind any jump hosts the file chains to
    /// it with `ProxyJump`.
    public var configPath: String
    public var alias: String
    /// How many agent sockets the app passes, one for each server of the
    /// route in its order, as descriptors 3 and on. The supervisor binds
    /// each at `agentSocketName(_:)` in its working folder, listens and
    /// closes its copy; the app accepts on its own.
    public var agentSockets: Int
    /// nil when ssh does not ask about the host key (the config's
    /// `StrictHostKeyChecking yes`).
    public var askpass: AskpassOptions?
    /// Whether the app decides about each forward ssh is asked for while it
    /// runs (`ControlMaster ask`). One more descriptor then follows the agent
    /// sockets: a connected socket that becomes ssh's standard input, which
    /// ssh itself does not read (`-N`) and its askpass program inherits.
    public var asksAppAboutForwards: Bool

    /// A route signs in to at most this many servers, one agent socket
    /// each. The bound keeps the descriptors the supervisor takes from its
    /// parent to a small, fixed range.
    public static let maximumAgentSockets = 16

    /// The agent socket of the server at `index` of the route, relative to
    /// the working folder of the supervisor and ssh, so it fits in
    /// `sun_path` however deep that folder is: the config's
    /// `IdentityAgent` of that server's `Host` block.
    public static func agentSocketName(_ index: Int) -> String {
        "./a\(index)"
    }

    public struct AskpassOptions: Equatable, Sendable {
        /// The servers ssh may ask about, each with its pin.
        public var hosts: [AskpassHost]
        /// The folder the askpass program writes the fingerprint ssh showed
        /// for each host to (`Askpass.reportFileName`), so the app can
        /// report it when ssh refuses the key.
        public var reportDirectory: String

        public init(hosts: [AskpassHost], reportDirectory: String) {
            self.hosts = hosts
            self.reportDirectory = reportDirectory
        }
    }

    public init(
        sshPath: String = "/usr/bin/ssh", configPath: String, alias: String, agentSockets: Int = 1,
        askpass: AskpassOptions?, asksAppAboutForwards: Bool = false
    ) {
        self.sshPath = sshPath
        self.configPath = configPath
        self.alias = alias
        self.agentSockets = agentSockets
        self.askpass = askpass
        self.asksAppAboutForwards = asksAppAboutForwards
    }

    public static let command = "supervise"

    /// The supervisor's arguments after the program name.
    public var arguments: [String] {
        var arguments = [
            Self.command, "--ssh", sshPath, "--config", configPath, "--alias", alias,
            "--agent-sockets", String(agentSockets),
        ]
        if let askpass {
            arguments += [
                "--askpass-report", askpass.reportDirectory, "--askpass-hosts", AskpassHost.encode(askpass.hosts),
            ]
        }
        if asksAppAboutForwards { arguments += ["--forwards", "ask"] }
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
              let config = values.removeValue(forKey: "--config"),
              let alias = values.removeValue(forKey: "--alias"),
              let sockets = values.removeValue(forKey: "--agent-sockets").flatMap(Int.init),
              (1...Self.maximumAgentSockets).contains(sockets)
        else { return nil }
        let report = values.removeValue(forKey: "--askpass-report")
        let hosts = values.removeValue(forKey: "--askpass-hosts")
        let forwards = values.removeValue(forKey: "--forwards")
        guard values.isEmpty, forwards == nil || forwards == "ask", (report == nil) == (hosts == nil) else { return nil }
        var askpass: AskpassOptions?
        if let report, let hosts {
            guard let decoded = AskpassHost.decode(hosts) else { return nil }
            askpass = AskpassOptions(hosts: decoded, reportDirectory: report)
        }
        self.init(
            sshPath: ssh, configPath: config, alias: alias, agentSockets: sockets, askpass: askpass,
            asksAppAboutForwards: forwards != nil)
    }
}

/// The environment ssh passes on to the askpass program it runs. Its
/// presence is what makes the supervisor's executable act as the askpass
/// program.
public enum AskpassEnvironment {
    public static let role = "BERRYDB_SSH_ROLE"
    public static let roleValue = "askpass"
    /// `AskpassHost.encode` of the hosts ssh may ask about.
    public static let hosts = "BERRYDB_SSH_ASKPASS_HOSTS"
    /// The report folder.
    public static let report = "BERRYDB_SSH_ASKPASS_REPORT"
    /// Set to 1 when standard input leads to the app, which decides about
    /// forwards.
    public static let forwards = "BERRYDB_SSH_ASKPASS_FORWARDS"
}

/// One line the supervisor writes to its standard output for each process
/// it starts, `sentinel <pid>` or `ssh <pid>`, so the app can record it and
/// end it should the supervisor itself be killed. The sentinel's PID is
/// also the process group of ssh, which the app's agent admits connections
/// from; the supervisor reports it once the agent sockets listen.
public struct ChildReport: Equatable, Sendable {
    /// `sentinel` is the stopped process that keeps the others' process
    /// group able to be hung up when the supervisor dies.
    public enum Role: String, Sendable { case sentinel, ssh }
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

/// Exit statuses of the supervisor other than ssh's own, which it passes
/// on when ssh ends.
public enum SupervisorExit {
    /// An agent socket could not be bound, or a process could not start.
    /// Chosen outside the statuses ssh uses: 0, 255 and a remote command's
    /// own.
    public static let setupFailed: Int32 = 70
    /// The supervisor was started with arguments it does not read.
    public static let usage: Int32 = 64
}
