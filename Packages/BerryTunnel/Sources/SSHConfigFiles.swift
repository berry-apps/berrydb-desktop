import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers

/// What a name of the person's OpenSSH configuration stands for now.
public struct SSHConfigRoute: Equatable, Sendable {
    public struct Server: Equatable, Sendable {
        /// As `ssh` would be given it.
        public let name: String
        public let host: String
        public let port: Int
        public let username: String
        /// The first of the server's key files that exists.
        public let keyPath: String?
        /// Whether no setting names a key, so that ssh would try those with
        /// the usual names.
        public let isUsualKey: Bool
        /// Key files ssh would try as well. BerryDB signs in with one.
        public let otherKeys: [String]
        /// The fingerprint of the key in an ssh-agent, where the file names
        /// the public half of a key. `keyPath` is nil then.
        public let agentKey: String?
        /// The agent an `IdentityAgent` names, nil for the one of this login.
        public let agentSocket: String?
        /// The certificates that can go with the key. ssh looks for one next
        /// to the key when the file names none.
        public let certificatePaths: [String]
    }

    public let jumpHosts: [Server]
    public let server: Server
    /// The settings that hold for a server of the route in ssh and that
    /// BerryDB does not use.
    public let unused: [SSHConfigUnused]
}

/// The person's OpenSSH configuration, `~/.ssh/config` and the file of the
/// system. It is read anew each time and never written.
public struct SSHConfigFiles: Sendable {
    let surroundings: SSHConfigReader.Surroundings
    let userFile: String
    let systemFile: String?

    init(surroundings: SSHConfigReader.Surroundings, userFile: String, systemFile: String?) {
        self.surroundings = surroundings
        self.userFile = userFile
        self.systemFile = systemFile
    }

    /// Those ssh reads for the person who runs the app.
    public static let standard: SSHConfigFiles = {
        let entry = getpwuid(getuid())?.pointee
        let home = entry.flatMap { $0.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
        let user = entry.flatMap { $0.pw_name.map { String(cString: $0) } } ?? NSUserName()
        var name = [CChar](repeating: 0, count: 256)
        let hasName = gethostname(&name, name.count - 1) == 0
        let hostName = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let surroundings = SSHConfigReader.Surroundings(
            home: home, user: user, userID: getuid(), hostName: hasName ? hostName : "localhost",
            variables: ProcessInfo.processInfo.environment)
        return SSHConfigFiles(
            surroundings: surroundings, userFile: home + "/.ssh/config", systemFile: "/etc/ssh/ssh_config")
    }()

    /// The folder a sandboxed app has to be let into.
    public var folder: String { (userFile as NSString).deletingLastPathComponent }

    /// Where a tunnel finds the files: they need a permission in a sandboxed
    /// app, and `provide` throws without it. Set once, at launch.
    private static let provider = NIOLockedValueBox<@Sendable () throws -> SSHConfigFiles>({ SSHConfigFiles.standard })
    public static func read(with provide: @escaping @Sendable () throws -> SSHConfigFiles) {
        provider.withLockedValue { $0 = provide }
    }

    /// `ssh` with the values its `configHost` stands for now, or unchanged
    /// without one.
    static func resolving(_ ssh: SSHConfig) throws -> SSHConfig {
        guard ssh.configHost != nil else { return ssh }
        do {
            return try provider.withLockedValue { $0 }().resolved(ssh)
        } catch let problem as SSHConfigProblem {
            throw DriverError.connectionFailed("SSH: \(problem.message)")
        }
    }

    /// Every host the files name without a pattern, in the order of the
    /// files.
    public func names() throws -> [String] {
        var reader = SSHConfigReader(name: "", surroundings: surroundings)
        reader.isListing = true
        try reader.read(userFile: userFile, systemFile: systemFile)
        return reader.names
    }

    // MARK: - A name's servers

    /// `ssh` with every value it leaves open filled in from the files.
    func resolved(_ ssh: SSHConfig) throws -> SSHConfig {
        guard let name = ssh.configHost else { return ssh }
        let found = try route(
            to: name, host: ssh.host, port: ssh.port, username: ssh.username, hasOwnJumpHosts: !ssh.jumpHosts.isEmpty)
        // The file can name another server than the one the password was
        // saved for.
        let address = SSHSecretNeeded.address(
            username: found.server.username, host: found.server.host, port: found.server.port)
        let password = ssh.passwordServer == address ? ssh.password : nil
        var (keyPath, agentKey) = (ssh.privateKeyPath, ssh.agentKey)
        var isUsualKey = false
        if keyPath == nil, agentKey == nil, !found.server.isUsualKey || password == nil {
            (keyPath, agentKey) = (found.server.keyPath, found.server.agentKey)
            isUsualKey = found.server.isUsualKey
        }
        let hasKey = keyPath != nil || agentKey != nil
        let isFilesKey = Self.isSameFile(keyPath, found.server.keyPath) && agentKey == found.server.agentKey
        var certificatePaths = ssh.certificatePaths
        if certificatePaths.isEmpty, hasKey, isFilesKey { certificatePaths = found.server.certificatePaths }
        let jumpHosts = found.jumpHosts.map { jump in
            // A passphrase typed for a key file opens it wherever it is used.
            SSHJumpHost(
                host: jump.host, port: jump.port, username: jump.username, privateKeyPath: jump.keyPath,
                keyPassphrase: Self.isSameFile(jump.keyPath, keyPath) ? ssh.keyPassphrase : nil, agentKey: jump.agentKey,
                agentSocket: jump.agentSocket, certificatePaths: jump.certificatePaths, isUsualKey: jump.isUsualKey)
        }
        return SSHConfig(
            host: found.server.host, port: found.server.port, username: found.server.username, password: password,
            privateKeyPath: keyPath, keyPassphrase: ssh.keyPassphrase,
            jumpHosts: ssh.jumpHosts.isEmpty ? jumpHosts : ssh.jumpHosts, acceptsNewHostKeys: ssh.acceptsNewHostKeys,
            configHost: name, agentKey: agentKey, agentSocket: ssh.agentSocket ?? found.server.agentSocket,
            certificatePaths: certificatePaths, isUsualKey: isUsualKey, passwordServer: ssh.passwordServer)
    }

    /// Also in another spelling: with `~`, or through a link.
    private static func isSameFile(_ one: String?, _ other: String?) -> Bool {
        func resolved(_ path: String) -> String {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().path
        }
        return one == other || one.map(resolved) == other.map(resolved)
    }

    /// What `name` stands for. An empty `host` or `username` and a `port` of
    /// 0 are taken from the files; `hasOwnJumpHosts` leaves out the way the
    /// files describe.
    public func route(
        to name: String, host: String = "", port: Int = 0, username: String = "", hasOwnJumpHosts: Bool = false
    ) throws -> SSHConfigRoute {
        var preset = SSHConfigOptions()
        if !host.isEmpty { preset.hostName = SSHConfigReader.literal(host) }
        if !username.isEmpty { preset.user = SSHConfigReader.literal(username) }
        if port > 0 { preset.port = port }
        if hasOwnJumpHosts { preset.proxy = .direct }
        var unused: [SSHConfigUnused] = []
        var servers: [SSHConfigRoute.Server] = []
        var next: (name: String, preset: SSHConfigOptions)? = (name, preset)
        while let current = next {
            guard servers.count < SupervisorOptions.maximumAgentSockets else {
                throw SSHConfigProblem(message: "ProxyJump for \(name) leads through too many servers, or in a circle")
            }
            var reader = SSHConfigReader(name: current.name, preset: current.preset, surroundings: surroundings)
            try reader.read(userFile: userFile, systemFile: systemFile)
            if servers.isEmpty {
                guard reader.options.isNamed else {
                    throw SSHConfigProblem(message: "\(userFile) has no host named \(name)")
                }
            }
            if let place = reader.options.canonicalizes, current.preset.hostName == nil {
                throw place.problem(
                    "CanonicalizeHostname can turn the name into another one, which BerryDB does not support")
            }
            servers.insert(try server(current.name, reader), at: 0)
            for setting in reader.options.unused where !unused.contains(setting) { unused.append(setting) }
            next = try jump(before: reader)
        }
        let last = servers.removeLast()
        return SSHConfigRoute(jumpHosts: servers, server: last, unused: unused)
    }

    /// The server that leads to `reader`'s, with what is decided for it. ssh
    /// signs in to the last one of a `ProxyJump` list and passes the others
    /// on to it, which then count in place of its own `ProxyJump`.
    private func jump(before reader: SSHConfigReader) throws -> (name: String, preset: SSHConfigOptions)? {
        switch reader.options.proxy {
        case nil, .direct?:
            return nil
        case .command(let place)?:
            throw place.problem(
                "ProxyCommand would run a program, which BerryDB never does. "
                    + "Use ProxyJump to connect through another server")
        case .jumps(let jumps)?:
            guard let last = jumps.last else { return nil }
            let tokens = try reader.tokens()
            var preset = SSHConfigOptions()
            preset.user = try last.user.map { try SSHConfigReader.expand($0, tokens: tokens, variables: nil) }
            preset.port = last.port
            if jumps.count > 1 { preset.proxy = .jumps(Array(jumps.dropLast())) }
            return (try SSHConfigReader.expand(last.host, tokens: tokens, variables: nil), preset)
        }
    }

    /// `add_identity_file()` in readconf.c of OpenSSH adds these when no
    /// `IdentityFile` is set. Keys of security keys are left out: they sign
    /// only through the hardware.
    private static let usualKeys = ["id_rsa", "id_ecdsa", "id_ed25519"]

    private func server(_ name: String, _ reader: SSHConfigReader) throws -> SSHConfigRoute.Server {
        let options = reader.options
        let isUsual = options.identityFiles.isEmpty
        var paths: [String]
        if isUsual {
            paths = Self.usualKeys.map { "\(surroundings.home)/.ssh/\($0)" }
        } else {
            paths = try options.identityFiles.filter { $0.lowercased() != "none" }.map(reader.path)
        }
        let certificates = try options.certificateFiles.filter { $0.lowercased() != "none" }.map(reader.path)
        for (setting, files) in [("IdentityFile", paths), ("CertificateFile", certificates)] {
            guard let relative = files.first(where: { !$0.hasPrefix("/") }) else { continue }
            throw SSHConfigProblem(
                message: "\(setting) \(relative) depends on the folder ssh is started in. Write the whole path")
        }
        let first = paths.first
        // One that may not be read counts, so that the error names it.
        func exists(_ path: String) -> Bool { access(path, F_OK) == 0 || errno != ENOENT }
        paths = paths.filter { exists($0) || exists($0 + ".pub") }
        var keyPath = paths.first ?? (isUsual ? nil : first)
        // Those that are there, or the first, so that the error names it.
        var certificatePaths = certificates.filter(exists)
        if certificatePaths.isEmpty { certificatePaths = Array(certificates.prefix(1)) }
        if options.certificateFiles.isEmpty, let key = keyPath {
            let usual = SSHCertificate.usualPath(forKeyAt: key)
            if access(usual, F_OK) == 0 { certificatePaths = [usual] }
        }
        var agentKey: String?
        if let path = keyPath, let publicFile = [path, path + ".pub"].first(where: { $0.hasSuffix(".pub") && exists($0) }),
           path == publicFile || !exists(path) {
            // ssh signs with the agent's key where only the public half is
            // there.
            guard options.identityAgent?.lowercased() != "none" else {
                throw SSHConfigProblem(
                    message: "\(publicFile) is a public key, and IdentityAgent none leaves no agent to sign with it")
            }
            agentKey = try Self.fingerprint(inPublicKeyFile: publicFile)
            keyPath = nil
        }
        return SSHConfigRoute.Server(
            name: name, host: try reader.resolvedHost(), port: options.port ?? 22,
            username: try reader.resolvedUser(), keyPath: keyPath, isUsualKey: isUsual,
            otherKeys: Array(paths.dropFirst()), agentKey: agentKey, agentSocket: try agentSocket(reader),
            certificatePaths: certificatePaths)
    }

    private static func fingerprint(inPublicKeyFile path: String) throws -> String {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw SSHConfigProblem(message: "cannot read \(path)", unreadable: path)
        }
        let line = String(decoding: bytes.prefix(1 << 16), as: UTF8.self)
        guard let blob = SSHHostPublicKey.wireBlob(fromOpenSSHLine: line), let key = SSHHostPublicKey(wireBlob: blob)
        else { throw SSHConfigProblem(message: "\(path) does not hold a public key") }
        return key.fingerprint
    }

    /// The socket `IdentityAgent` names, in the forms ssh.c reads: a path, a
    /// variable that holds one, `SSH_AUTH_SOCK` or `none`. nil for the agent
    /// of this login, also for `none`: an agent key chosen for the connection
    /// counts in place of the file's setting.
    private func agentSocket(_ reader: SSHConfigReader) throws -> String? {
        guard let written = reader.options.identityAgent, written.lowercased() != "none", written != "SSH_AUTH_SOCK"
        else { return nil }
        if written.hasPrefix("$"), !written.hasPrefix("${") {
            let name = String(written.dropFirst())
            guard let path = surroundings.variables[name] else {
                throw SSHConfigProblem(
                    message: "IdentityAgent needs the variable \(name), which is not set for BerryDB. "
                        + "Apps do not see what a shell sets")
            }
            return path
        }
        return try reader.path(written)
    }
}
