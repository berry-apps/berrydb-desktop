/// The supervisor's `check` command: `/usr/bin/ssh -G -F ./config <alias>`
/// in its working folder, with the environment the supervisor gives ssh,
/// ssh's standard output and error passed through, and ssh's exit status
/// as its own.
///
/// The helper traps at launch unless a sandboxed process starts it
/// (`com.apple.security.inherit`), so the release workflow cannot run it
/// from a shell; `scripts/check-sandboxed-ssh.sh` starts this command from
/// a sandboxed launcher to show that ssh can be started under the App
/// Sandbox and can read a configuration in the sandbox's temporary folder.
/// `ssh -G` prints the settings ssh would use and opens no connection.
///
/// The program, its options and the file it reads are fixed, and the
/// alias is that of a server a route may have, so no argument reaches ssh
/// as an option. `ssh -G` still runs a `Match exec` command of the file.
/// `supervise` already starts whatever program its caller names with
/// `--ssh`, and runs ssh on a file its caller wrote, whose `ProxyCommand`
/// or `LocalCommand` ssh runs, so this command lets its caller run nothing
/// that it could not before.
public struct SupervisorCheck: Equatable, Sendable {
    public static let command = "check"
    public static let sshPath = "/usr/bin/ssh"
    /// The file the engine writes in the connection folder,
    /// `SystemSSHFiles.configName`.
    public static let configName = "./config"

    public let alias: String

    /// nil unless `alias` is `hop<index>` for a server a route may have,
    /// the index written without leading zeros.
    public init?(alias: String) {
        guard alias.hasPrefix("hop"), let index = Int(alias.dropFirst(3)),
              (0..<SupervisorOptions.maximumAgentSockets).contains(index), alias == "hop\(index)"
        else { return nil }
        self.alias = alias
    }

    /// The supervisor's arguments after the program name.
    public var arguments: [String] { [Self.command, "--alias", alias] }

    /// Reads `arguments` as `arguments` writes them; nil for anything else.
    public init?(arguments: [String]) {
        guard arguments.count == 3, arguments[0] == Self.command, arguments[1] == "--alias" else { return nil }
        self.init(alias: arguments[2])
    }

    /// ssh's arguments, its program name first.
    public var sshArguments: [String] { ["ssh", "-G", "-F", Self.configName, alias] }
}

/// The variables the supervisor gives ssh: a clean PATH, through which ssh
/// finds the ssh it starts for each jump host by the bare name `ssh`, a
/// shell for the commands ssh runs, and the home and temporary folders of
/// the sandbox container the app passed on. None of the app's others.
///
/// No locale variable (LC_ALL, LC_CTYPE, LANG) reaches ssh, so it runs in
/// the C locale. `SystemSSHConfig.username` relies on that: OpenSSH 10.0
/// refuses a `-` after a byte `isspace()` holds for, which in a UTF-8
/// locale on macOS includes 0xA0, a byte of letters such as `à`.
public enum SupervisorEnvironment {
    public static func clean(from environment: [String: String]) -> [String: String] {
        var clean = ["PATH": "/usr/bin:/bin", "SHELL": "/bin/sh"]
        for key in ["HOME", "TMPDIR"] { clean[key] = environment[key] }
        return clean
    }
}
