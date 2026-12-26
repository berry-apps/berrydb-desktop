import BerryDriverKit
import BerrySSHSupervisorCore
import Darwin
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// Connects through the `/usr/bin/ssh` that ships with macOS, which signs
/// in with RSA keys and accepts RSA host keys. It signs in with a private
/// key of any type the in-house decoder reads, and never with a password.
///
/// An outdated algorithm that ssh supports but no longer offers by default
/// (`SSHLegacyAlgorithmFamily`) is used only for a server it was allowed
/// for, after that server failed to negotiate without it, or refused an
/// RSA key that ssh would sign for only with SHA-1 `ssh-rsa`: the connect
/// throws `DriverError.sshLegacyAlgorithmsRequired`, naming that one
/// algorithm, and changes nothing. Once the user allows it, the next
/// connect adds it to that server's block alone. Each algorithm not yet
/// allowed for the server is asked about on its own, also after an
/// earlier consent for another family.
///
/// ssh runs under `berrydb-ssh-supervisor`, a helper in the app bundle that
/// the app starts in a session of its own: it runs ssh and ends it when the
/// app goes away. Each key is decrypted in this process by the in-house
/// decoder and never leaves it: ssh signs in through an ssh-agent this
/// process serves (`SSHAgentServer`), which makes the one signature ssh
/// asks for and stops serving as soon as ssh has signed in. No key reaches
/// the supervisor, ssh, a file, an argument or the environment.
///
/// Through jump hosts every server of the route signs in with a key of its
/// own, and ssh reaches each through the one before (`ProxyJump`). Each
/// server has an agent socket of its own, which serves only its key and
/// signs only for the host key pinned for it.
///
/// ssh forwards one Unix domain socket, in a folder only this user can
/// enter, to the target (`LocalForward`). Each channel the tunnel opens is
/// a connection to that socket, or to a port on 127.0.0.1 when the
/// socket's path is too long to connect to.
struct SystemSSHEngine: SSHTransportEngine {
    let supervisor: URL
    var processLog: SystemSSHProcessLog = .standard()
    /// How long ssh has to sign in and start listening.
    var readinessTimeout: Duration = .seconds(60)
    /// The same when a key is in the person's agent, which can wait for them
    /// to agree or to touch a device.
    var agentReadinessTimeout: Duration = .seconds(180)
    /// Where each connection's folder is made.
    var socketBase: String = NSTemporaryDirectory()
    /// The servers found to refuse an RSA key for a reason other than
    /// SHA-1, shared by every engine of the app.
    var signInDiagnoses: SSHSignInDiagnoses = .shared
    /// Told of the steps of each connect in the order they happen, so tests
    /// can check when the agent stops serving.
    var steps: (@Sendable (ConnectStep) -> Void)?

    enum ConnectStep: Equatable, Sendable {
        /// ssh has signed in to every server and its forward listens.
        case listening
        /// The agent has stopped listening and ended every connection.
        case agentClosed
        /// The supervisor of a failed connect has exited.
        case supervisorStopped
        /// The tunnel is about to be returned.
        case connected
    }

    static let executableName = "berrydb-ssh-supervisor"

    /// The supervisor in `Contents/Helpers` of the running app, or next to
    /// the running executable as SwiftPM builds it, or nil when neither has
    /// one.
    static func bundledSupervisor(in bundle: Bundle = .main) -> URL? {
        var candidates = [bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(executableName)")]
        if let executable = bundle.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent(executableName))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        let route = jumps + [hop]
        guard route.count <= SupervisorOptions.maximumAgentSockets else {
            throw DriverError.connectionFailed(
                "SSH: the system ssh engine connects through at most \(SupervisorOptions.maximumAgentSockets - 1) "
                    + "jump hosts")
        }
        try SSHRoute.refuseZonesBehindJumps(route)
        // A password would have to reach ssh through its askpass program,
        // another process, which a secret never does.
        var keys: [SSHIdentity] = []
        for (index, server) in route.enumerated() {
            guard let key = server.credential.systemIdentity else {
                throw SSHRoute.naming(
                    DriverError.connectionFailed("SSH: the system ssh engine signs in with a private key only"),
                    label: SSHRoute.label(index: index, count: route.count, hop: server))
            }
            keys.append(key)
        }
        let legacy = Self.supportedLegacyAlgorithms(route)
        let first: any Error
        let suspect: Int
        do {
            return try await attempt(route: route, keys: keys, target: target, legacy: legacy, diagnosing: nil)
        } catch let silent as SilentExit {
            first = silent.error
            suspect = silent.server
        } catch let denied as DeniedExit {
            return try await diagnoseSignIn(denied, route: route, keys: keys, target: target, legacy: legacy)
        }
        let stderr: String
        do {
            return try await attempt(route: route, keys: keys, target: target, legacy: legacy, diagnosing: suspect)
        } catch let diagnosed as DiagnosedExit {
            stderr = diagnosed.standardError
        } catch {
            throw Self.diagnosisError(error, first: first)
        }
        let server = route[suspect]
        guard let failure = SSHNegotiationFailure.last(in: stderr),
              failure.names(serverAt: suspect, port: server.port)
        else { throw first }
        let label = SSHRoute.label(index: suspect, count: route.count, hop: server)
        guard let name = SSHAlgorithmSupport.system().choose(failure.family, offer: failure.offer) else {
            let words = failure.family.failureWords ?? failure.family.directive
            throw SSHRoute.naming(DriverError.connectionFailed(
                "SSH: \(server.host) offers no \(words) the ssh of this Mac supports; it "
                    + "offers \(failure.offer.prefix(8).joined(separator: ", "))"), label: label)
        }
        // A consent covers the one algorithm the user was shown. ssh reports
        // one family per failure, so a server that needs several asks once
        // for each, and the next connect after each consent finds the next.
        // An algorithm that was already allowed and still fails is ssh's
        // own error.
        guard legacy[suspect].contains(name) else {
            throw DriverError.sshLegacyAlgorithmsRequired(host: server.host, port: server.port, algorithms: [name])
        }
        throw first
    }

    /// After `denied`, asks about SHA-1 `ssh-rsa` sign-in when the server
    /// ssh could not sign in to refused an RSA key that ssh skipped because
    /// the server accepts no other RSA signature (`SSHSignInFailure`). A
    /// run with that server's block at `LogLevel DEBUG` finds out; it runs
    /// only for an RSA key, a server not yet allowed SHA-1 sign-in and an
    /// ssh that still supports it. Any other refusal is `denied`'s error.
    /// The question comes after any about the key exchange, the host key
    /// and the cipher, which ssh negotiates before it signs in.
    ///
    /// The second run can sign in, when the server now accepts the key: its
    /// tunnel is returned as it is, with that server's ssh left at
    /// `LogLevel DEBUG`. Nothing reads ssh's standard error once the tunnel
    /// is up, and `SupervisorProcess` keeps only its last 64 KiB.
    private func diagnoseSignIn(
        _ denied: DeniedExit, route: [SSHHop], keys: [SSHIdentity], target: SSHForwardTarget, legacy: [[String]]
    ) async throws -> any SSHTransport {
        let name = SSHLegacyAlgorithm.rsaSHA1SignIn
        guard keys[denied.server].canSignWithSHA1, !legacy[denied.server].contains(name),
              !signInDiagnoses.needsNoSHA1(route: route, server: denied.server),
              SSHAlgorithmSupport.system().supports(name)
        else { throw denied.error }
        let diagnosed: DiagnosedExit
        do {
            return try await attempt(
                route: route, keys: keys, target: target, legacy: legacy, diagnosing: denied.server,
                diagnosis: .signIn)
        } catch let exit as DiagnosedExit {
            diagnosed = exit
        } catch {
            throw Self.diagnosisError(error, first: denied.error)
        }
        guard SSHSignInFailure.needsSHA1(stderr: diagnosed.standardError, publicKeyPath: diagnosed.publicKeyPath)
        else {
            // Only a run the same server refused again shows that SHA-1 is
            // not the reason; one that ended sooner, on a network error or
            // a changed host key, shows nothing.
            if diagnosed.refusedBy == denied.server {
                signInDiagnoses.recordNoSHA1Need(route: route, server: denied.server)
            }
            throw denied.error
        }
        let server = route[denied.server]
        throw DriverError.sshLegacyAlgorithmsRequired(host: server.host, port: server.port, algorithms: [name])
    }

    /// The error a connect ends with when the run diagnosing the failure
    /// `first`, of a negotiation or of a sign-in, threw `error` instead of
    /// exiting. A cancelled connect stays cancelled, and a host key that no
    /// longer matches its pin, found once ssh signed in, is reported as
    /// one; anything else says nothing about the first failure, which
    /// stands. A diagnosing run that ssh exits is read for nothing but
    /// `SSHNegotiationFailure` or `SSHSignInFailure`: its standard error
    /// holds text the server chose, such as its banner at `LogLevel DEBUG`,
    /// which must not pass for ssh's changed-key warning.
    static func diagnosisError(_ error: any Error, first: any Error) -> any Error {
        switch error {
        case is CancellationError, DriverError.sshHostKeyChanged: error
        default: first
        }
    }

    /// A connect that failed with ssh printing nothing at `LogLevel ERROR`,
    /// which is how a failed negotiation ends (`SSHNegotiationFailure`).
    /// `server` is the server of the route ssh had not signed in to.
    struct SilentExit: Error {
        let error: any Error
        let server: Int
    }

    /// A connect that failed with ssh printing that a server refused the
    /// key it offered ("berry@10.0.0.2: Permission denied (publickey).",
    /// `userauth()` in sshconnect2.c of OpenSSH 10.6p1). `server` is
    /// the server of the route ssh had not signed in to.
    struct DeniedExit: Error {
        let error: any Error
        let server: Int
    }

    /// A diagnosing connect that failed, with ssh's standard error, read for
    /// nothing but `SSHNegotiationFailure` or `SSHSignInFailure`, and the
    /// public key file of the server diagnosed, which ssh names when it
    /// skips the key. `refusedBy` is the server of the route ssh had not
    /// signed in to, when ssh printed that a server refused the key.
    struct DiagnosedExit: Error {
        let standardError: String
        let publicKeyPath: String
        let refusedBy: Int?
    }

    /// The server of the route ssh had not signed in to when it exited:
    /// the first jump host whose ssh left no signed-in mark, or the SSH
    /// host when every jump host's did. The ssh of a server reaches it
    /// only through the forward of the one before.
    static func firstNotSignedIn(signedIn: [Bool], count: Int) -> Int {
        signedIn.prefix(count - 1).firstIndex(of: false) ?? count - 1
    }

    /// The outdated algorithms allowed for each server of the route that
    /// this ssh supports. `ssh -Q` runs only when one is allowed.
    static func supportedLegacyAlgorithms(_ route: [SSHHop]) -> [[String]] {
        let allowed = route.map { $0.knownHosts.legacyAlgorithms(host: $0.host, port: $0.port) }
        guard allowed.contains(where: { !$0.isEmpty }) else { return allowed }
        let support = SSHAlgorithmSupport.system()
        return allowed.map { $0.filter(support.supports) }
    }

    /// One run of ssh for the route. `diagnosing`, the index of a server,
    /// has that server's block log at the level `diagnosis` needs, and a
    /// failure then throws `DiagnosedExit` instead of the error ssh's
    /// output names.
    private func attempt(
        route: [SSHHop], keys: [SSHIdentity], target: SSHForwardTarget, legacy: [[String]], diagnosing: Int?,
        diagnosis: SystemSSHConfig.Diagnosis = .negotiation
    ) async throws -> any SSHTransport {
        let jumps = Array(route.dropLast())
        let hop = route[route.count - 1]
        let checks = route.map { SystemSSHConfig.HostKeyCheck.from($0.knownHosts, host: $0.host, port: $0.port) }
        let connectTimeouts = route.indices.map { index in
            keys[..<index].contains(where: \.isInAgent)
                ? SystemSSHConfig.connectTimeoutBehindAgent : SystemSSHConfig.connectTimeout
        }
        let outcomes = route.map { _ in SSHAgentOutcome() }
        let directory = try SSHTunnel.makeSocketDirectory(in: socketBase, prefix: "bs-")
        do {
            let files = SystemSSHFiles(directory: directory)
            // ssh and the supervisor run in the connection folder and name
            // the sockets relative to it, so they fit in `sun_path` however
            // deep the folder is; the supervisor binds the agent sockets
            // there for the same reason. The app cannot change its own
            // working folder, which all its threads share, so when the
            // forward socket's full path does not fit, it reaches the
            // target through a port on 127.0.0.1 instead, as every tunnel's
            // own local listener already is.
            let tcpPort = files.forwardSocketFits ? nil : try Self.freeLoopbackPort()
            let config = SystemSSHConfig(
                host: hop.host, port: hop.port, username: hop.username, target: target,
                forwardSocketPath: SystemSSHFiles.forwardSocketName, keepAlive: hop.keepAlive ?? .standard,
                hostKeyCheck: checks[jumps.count], agentSocketPath: SupervisorOptions.agentSocketName(jumps.count),
                publicKeyPath: files.publicKey(at: jumps.count),
                certificatePath: keys[jumps.count].certificate == nil ? nil : files.certificate(at: jumps.count),
                knownHostsPath: files.knownHosts,
                tcpForwardPort: tcpPort,
                jumps: jumps.enumerated().map { index, jump in
                    SystemSSHConfig.Jump(
                        host: jump.host, port: jump.port, username: jump.username, hostKeyCheck: checks[index],
                        agentSocketPath: SupervisorOptions.agentSocketName(index), publicKeyPath: files.publicKey(at: index),
                        certificatePath: keys[index].certificate == nil ? nil : files.certificate(at: index),
                        legacyAlgorithms: legacy[index], connectTimeout: connectTimeouts[index])
                },
                legacyAlgorithms: legacy[jumps.count], connectTimeout: connectTimeouts[jumps.count],
                diagnosedServer: diagnosing, diagnosis: diagnosis)
            try files.write(config.render(), to: files.config)
            try files.write(config.knownHosts, to: files.knownHosts)
            for (index, key) in keys.enumerated() {
                try files.write(
                    "\(key.keyType) \(Data(key.publicKeyBlob).base64EncodedString())\n", to: files.publicKey(at: index))
                // What was checked, not the person's file, which can change
                // before ssh reads it.
                guard let certificate = key.certificate else { continue }
                try files.write(
                    "\(certificate.algorithm) \(Data(certificate.blob).base64EncodedString())\n",
                    to: files.certificate(at: index))
            }

            let steps = steps
            let agent = try SSHAgentServer(
                hops: Self.agentHops(route: route, keys: keys, legacy: legacy, checks: checks, outcomes: outcomes),
                onClose: { steps?(.agentClosed) })
            // Every path out of this function stops serving signatures.
            defer {
                agent.close()
                for index in route.indices { unlink(files.agentSocket(at: index)) }
            }

            let asked = checks.indices.filter { checks[$0].asks }.map { index in
                AskpassHost(alias: SystemSSHConfig.alias(index), pin: checks[index].pinnedFingerprint)
            }
            let options = SupervisorOptions(
                configPath: SystemSSHFiles.configName, alias: config.alias, agentSockets: route.count,
                askpass: asked.isEmpty ? nil : .init(hosts: asked, reportDirectory: directory))
            // The agent starts serving from the thread that reads the
            // supervisor's report, not from this task: ssh blocks on the
            // agent with no timeout of its own, and the ssh of a server
            // behind a jump host gives up on its banner after
            // `ConnectTimeout` while the jump host's ssh waits to sign in.
            // With every thread of the concurrency pool busy, this task can
            // resume only after both: observed in a full test run on a
            // three-core machine, where every pool thread stayed busy for
            // over 40 seconds.
            let peerCheck = try SSHAgentPeerCheck(requirement: SSHAgentPeerCheck.systemSSH)
            let process = try SupervisorProcess.start(
                supervisor, options: options, log: processLog, directory: directory, descriptors: agent.descriptors,
                onProcessGroup: { group in agent.start(peerCheck: peerCheck.admitting(processGroup: group)) })

            do {
                let timeout = keys.contains(where: \.isInAgent) ? agentReadinessTimeout : readinessTimeout
                try await process.waitUntilListening(onSocket: files.forwardSocket, timeout: timeout)
                steps?(.listening)
                // ssh has signed in to every server of the route: it asks the
                // agent for one signature per server at sign-in and never
                // again on the same connection (`ForwardAgent no`;
                // `pubkey_cleanup()` in sshconnect2.c of OpenSSH 10.6p1
                // closes its connection to the agent after authentication).
                agent.close()
                for index in route.indices where checks[index].asks {
                    do {
                        try Self.keepHostKey(files: files, alias: SystemSSHConfig.alias(index), hop: route[index])
                    } catch {
                        throw SSHRoute.naming(
                            error, label: SSHRoute.label(index: index, count: route.count, hop: route[index]))
                    }
                }
            } catch {
                // ssh's output so far, read before the agent closes: ssh then
                // falls back to the public key file and prints "Permission
                // denied (publickey)", which a timeout must not quote as its
                // reason.
                let printedBeforeStop = process.standardError
                let connectError = {
                    Self.connectError(
                        error, process: process, printedBeforeStop: printedBeforeStop, route: route, checks: checks,
                        files: files)
                }
                // The agent stops before the wait for the supervisor to end
                // ssh, which takes up to seven seconds.
                agent.close()
                await process.stop()
                steps?(.supervisorStopped)
                if !(error is CancellationError), let agentError = Self.agentError(outcomes, keys: keys, route: route) {
                    throw agentError
                }
                if case SupervisorProcess.Failure.exited = error {
                    let signedIn = jumps.indices.map {
                        FileManager.default.fileExists(atPath: files.signedIn(alias: SystemSSHConfig.alias($0)))
                    }
                    let server = Self.firstNotSignedIn(signedIn: signedIn, count: route.count)
                    let stderr = process.standardError
                    let denied = stderr.split(whereSeparator: \.isNewline)
                        .contains { $0.contains(": Permission denied (") }
                    if let diagnosing {
                        throw DiagnosedExit(
                            standardError: stderr, publicKeyPath: files.publicKey(at: diagnosing),
                            refusedBy: denied ? server : nil)
                    }
                    if stderr.allSatisfy(\.isWhitespace) {
                        throw SilentExit(error: connectError(), server: server)
                    }
                    if denied {
                        let error = Self.naming(
                            keys[server].certificate, username: route[server].username, in: connectError())
                        throw DeniedExit(
                            error: Self.askingForPassword(of: route[server], stderr: stderr, after: error),
                            server: server)
                    }
                }
                throw connectError()
            }
            let endpoint: SystemSSHTransport.Endpoint = tcpPort.map { .loopback(port: $0) } ?? .socket(files.forwardSocket)
            steps?(.connected)
            return SystemSSHTransport(
                process: process, endpoint: endpoint, target: target, directory: directory,
                servers: route.map { "\($0.host):\($0.port)" }, outdatedAlgorithms: legacy,
                certificates: zip(route, keys).compactMap { hop, key in
                    key.certificate.map { SSHCertificateInUse(server: "\(hop.host):\(hop.port)", certificate: $0) }
                })
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
    }

    /// What the agent serves for each server of the route: its user, its
    /// key and the host key it signs for. A server signs in with SHA-1
    /// `ssh-rsa` only once SHA-1 sign-in was allowed for it; allowing the
    /// `ssh-rsa` host key algorithm, the same name in ssh, allows no SHA-1
    /// signature from the key.
    static func agentHops(
        route: [SSHHop], keys: [SSHIdentity], legacy: [[String]], checks: [SystemSSHConfig.HostKeyCheck],
        outcomes: [SSHAgentOutcome]
    ) -> [SSHAgentHop] {
        route.indices.map { index in
            SSHAgentHop(
                username: route[index].username, identity: keys[index],
                allowsSHA1SignIn: legacy[index].contains(SSHLegacyAlgorithm.rsaSHA1SignIn), outcome: outcomes[index]
            ) { presented in
                trusts(presented, check: checks[index])
            }
        }
    }

    /// The question for a password in place of `error`, a refused key, where
    /// the key was only tried because of its name and the server also takes
    /// passwords: ssh prints the methods the server had left
    /// ("Permission denied (publickey,password).").
    static func askingForPassword(of server: SSHHop, stderr: String, after error: any Error) -> any Error {
        guard server.isUsualKey, case DriverError.connectionFailed(let message) = error else { return error }
        let takesPassword = stderr.split(whereSeparator: \.isNewline).contains { line in
            guard let list = line.range(of: ": Permission denied (") else { return false }
            let methods = line[list.upperBound...].prefix { $0 != ")" }
            return methods.split(separator: ",").contains("password")
        }
        guard takesPassword else { return error }
        return SSHSecretNeeded(
            kind: .password, wasWrong: false,
            server: SSHSecretNeeded.address(username: server.username, host: server.host, port: server.port),
            message: message, followsKey: true)
    }

    /// The error of a refused sign-in with what of `certificate` can be the
    /// reason. ssh itself says only that the server refused the key.
    static func naming(_ certificate: SSHCertificate?, username: String, in error: any Error) -> any Error {
        guard let certificate, case DriverError.connectionFailed(let message) = error else { return error }
        let names = certificate.userNames.isEmpty ? "(none)" : certificate.userNames.joined(separator: ", ")
        let reason = certificate.userNames.contains(username)
            ? "Its authority may not be trusted there"
            : "It is for the user names \(names), not for \(SystemSSHConfig.shown(username))"
        return DriverError.connectionFailed(
            "\(message) The server did not accept the certificate \(certificate.identity), signed by "
                + "\(certificate.authority). \(reason)")
    }

    /// The error of a connect the person's agent ended by giving no
    /// signature; ssh itself only prints that the server refused the key.
    /// It is not one that a later try mends (`SSHUnreachable`), so a
    /// connection that comes back by itself does not ask the agent, and with
    /// it the person, again and again.
    static func agentError(_ outcomes: [SSHAgentOutcome], keys: [SSHIdentity], route: [SSHHop]) -> (any Error)? {
        for (index, outcome) in outcomes.enumerated() {
            guard let problem = outcome.problem, case .agent(let key) = keys[index].signer else { continue }
            return SSHRoute.naming(
                DriverError.connectionFailed(
                    "SSH: no signature with the key \(key.key.comment) (\(key.key.fingerprint)): "
                        + "\(problem.localizedDescription)"),
                label: SSHRoute.label(index: index, count: route.count, hop: route[index]))
        }
        return nil
    }

    /// A port on 127.0.0.1 nothing listens on now. Another process could
    /// take it before ssh does; ssh then fails to listen and exits
    /// (`ExitOnForwardFailure yes`), and the connect fails with its error.
    static func freeLoopbackPort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw DriverError.connectionFailed("SSH: cannot choose a local port") }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw DriverError.connectionFailed("SSH: cannot choose a local port") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// Keeps the full key of a server pinned by its fingerprint, which ssh
    /// accepted because it has that fingerprint. ssh writes it to the
    /// known_hosts file under the alias (observed with
    /// OpenSSH 10.6p1: "Permanently added 'hop0' (RSA) to the list of known
    /// hosts"); the ssh of a jump host writes its own server's key to the
    /// same file under that server's alias. A server whose pin was changed
    /// or removed in the meantime is refused.
    static func keepHostKey(files: SystemSSHFiles, alias: String, hop: SSHHop) throws {
        guard let key = recordedKey(files: files, alias: alias) else {
            throw DriverError.connectionFailed("SSH: ssh accepted the host key but did not record it")
        }
        switch hop.knownHosts.evaluate(host: hop.host, port: hop.port, key: key) {
        case .trusted: return
        case .unknown:
            throw DriverError.sshHostKeyUnknown(
                host: hop.host, port: hop.port, keyType: key.typeName, fingerprint: key.fingerprint, listed: nil)
        case .mismatch(let stored):
            throw DriverError.sshHostKeyChanged(
                host: hop.host, port: hop.port, stored: stored, presented: key.fingerprint)
        }
    }

    /// The one key the connection's known_hosts file holds under `alias`,
    /// nil when it holds none or several.
    static func recordedKey(files: SystemSSHFiles, alias: String) -> SSHHostPublicKey? {
        let text = (try? String(contentsOfFile: files.knownHosts, encoding: .utf8)) ?? ""
        let keys = text.split(separator: "\n").compactMap { line -> SSHHostPublicKey? in
            let fields = line.split(separator: " ")
            guard fields.count >= 3, fields[0] == alias,
                  let blob = Data(base64Encoded: String(fields[2])), let key = SSHHostPublicKey(wireBlob: blob),
                  key.algorithm == fields[1]
            else { return nil }
            return key
        }
        return keys.count == 1 ? keys.first : nil
    }

    /// Whether the agent signs for the server at `index` of the route, which
    /// presented `key` (its plain key, should it have shown a certificate)
    /// in `session-bind@openssh.com`. The decision is the one ssh was
    /// configured to make for that server (`SystemSSHConfig.HostKeyCheck`):
    /// - a full key pinned: that key, which ssh also checks strictly;
    /// - a fingerprint pinned: a key with that fingerprint, which is the
    ///   askpass program's only answer;
    /// - nothing pinned: none, and ssh does not get as far as asking.
    static func trusts(
        _ key: SSHHostPublicKey, check: SystemSSHConfig.HostKeyCheck
    ) -> Bool {
        switch check {
        case .pinnedKey(let pinned):
            return key.wireBlob == pinned.wireBlob
        case .pinnedFingerprint(let fingerprint):
            return key.fingerprint == fingerprint
        case .unknown:
            return false
        }
    }

    /// The error of a failed connect. A timeout quotes the last line of
    /// `printedBeforeStop`, ssh's standard error as read before the connect
    /// was torn down; an exit quotes all of it as read once the supervisor
    /// exited.
    static func connectError(
        _ error: any Error, process: SupervisorProcess, printedBeforeStop: String, route: [SSHHop],
        checks: [SystemSSHConfig.HostKeyCheck], files: SystemSSHFiles
    ) -> any Error {
        if case SupervisorProcess.Failure.timedOut = error {
            let detail = printedBeforeStop.split(whereSeparator: \.isNewline).last.map { ": \($0)" } ?? ""
            return SSHUnreachable(error: DriverError.connectionFailed(
                "SSH: ssh did not open the tunnel in time\(detail)"))
        }
        guard case SupervisorProcess.Failure.exited(let status) = error else { return error }
        let servers = route.enumerated().map { index, hop in
            let alias = SystemSSHConfig.alias(index)
            let reported = (try? String(contentsOfFile: files.presented(alias: alias), encoding: .utf8))
                .flatMap(Askpass.PresentedKey.init(report:))
            return SystemSSHError.Server(
                alias: alias, host: hop.host, port: hop.port, username: hop.username,
                label: SSHRoute.label(index: index, count: route.count, hop: hop),
                stored: hop.knownHosts.storedFingerprint(host: hop.host, port: hop.port), askpassPresented: reported,
                asksAboutHostKey: checks[index].asks,
                signedIn: FileManager.default.fileExists(atPath: files.signedIn(alias: alias)))
        }
        let stderr = process.standardError
        let failure = SystemSSHError.driverError(status: status, stderr: stderr, route: servers)
        return SystemSSHError.canPass(stderr: stderr) ? SSHUnreachable(error: failure) : failure
    }
}

extension SSHKeepAlive {
    /// The interval and count every tunnel asks for: a server that has not
    /// answered for 45 seconds is taken to be gone.
    static let standard = SSHKeepAlive(interval: .seconds(15), maxMissed: 3)
}

extension SystemSSHConfig.HostKeyCheck {
    var pinnedFingerprint: String? {
        if case .pinnedFingerprint(let fingerprint) = self { return fingerprint }
        return nil
    }
}

/// The files of one connection, in a folder only this user can enter.
/// None holds a secret: the configuration, the servers' public host keys,
/// the user's public keys, the forward socket and the agent sockets.
struct SystemSSHFiles {
    let directory: String

    var forwardSocket: String { path("f") }
    /// The forward socket as ssh names it, relative to this folder, its
    /// working folder.
    static let forwardSocketName = "./f"
    /// The agent socket of the server at `index` of the route, which the
    /// supervisor binds as `SupervisorOptions.agentSocketName(index)`.
    func agentSocket(at index: Int) -> String {
        path(String(SupervisorOptions.agentSocketName(index).dropFirst(2)))
    }
    var config: String { path("config") }
    /// The configuration as ssh is given it, relative to this folder. ssh
    /// turns `ProxyJump` into a `ProxyCommand` that passes `-F <path>` on,
    /// unquoted, to the ssh it starts for each jump host, and expands the
    /// `%` tokens of that command, the path included. Observed with OpenSSH
    /// 10.6p1 and `ssh -v`: a path with `%h` in it reached the jump host's
    /// ssh as "exec ssh -F <path with %h replaced by the host> -W
    /// '[127.0.0.1]:42202' hop0". A full path with a space or a `%` in it
    /// would therefore name another file.
    static let configName = "./config"
    var knownHosts: String { path("known_hosts") }
    /// The public half of the key the server at `index` of the route signs
    /// in with.
    func publicKey(at index: Int) -> String { path("id\(index).pub") }
    func certificate(at index: Int) -> String { path("certificate\(index).pub") }
    /// The fingerprint ssh showed for the server known as `alias`, written
    /// by the askpass program.
    func presented(alias: String) -> String { path(Askpass.reportFileName(alias: alias)) }
    /// The mark the ssh of the jump host known as `alias` leaves once it
    /// has signed in.
    func signedIn(alias: String) -> String { path(SystemSSHConfig.signedInMarker(alias)) }

    /// `sun_path` holds 104 bytes on macOS (sys/un.h), the terminating zero
    /// included.
    static let socketPathLimit = 104

    /// Whether the app can connect to the forward socket by its full path.
    var forwardSocketFits: Bool { forwardSocket.utf8.count < Self.socketPathLimit }

    private func path(_ name: String) -> String { (directory as NSString).appendingPathComponent(name) }

    func write(_ text: String, to path: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw DriverError.connectionFailed("SSH: cannot write \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var text = text
        let written = text.withUTF8 { bytes in Darwin.write(descriptor, bytes.baseAddress, bytes.count) }
        guard written == text.utf8.count else {
            throw DriverError.connectionFailed("SSH: cannot write \(path)")
        }
    }
}

/// A running supervisor: its standard input, which ends it when closed,
/// and what it reports.
final class SupervisorProcess: @unchecked Sendable {
    enum Failure: Error {
        /// The supervisor exited with this status, as `waitpid` reports it.
        case exited(Int32)
        case timedOut
    }

    let pid: pid_t
    private let input: Int32
    private let log: SystemSSHProcessLog
    private let owner: ProcessIdentity?
    private let state = NIOLockedValueBox(State())
    private let ended = DisconnectSignal()
    private let outputRead = DispatchGroup()
    private let errorsRead = DispatchGroup()

    private struct State {
        var exitStatus: Int32?
        var standardError = Data()
        var standardOutput = Data()
        var recorded: [ProcessIdentity] = []
        var inputClosed = false
        /// The sentinel's PID, the process group of ssh.
        var processGroup: pid_t?
        /// Called once with `processGroup`. It holds the agent and its
        /// decoded keys, so it is released once it has run, or once the
        /// supervisor exits or is stopped without reporting a group:
        /// neither may live as long as the tunnel or this object.
        var onProcessGroup: (@Sendable (pid_t) -> Void)?
    }

    /// ssh's standard error is kept for the error a failed connect reports;
    /// a long run of messages keeps only its end.
    private static let standardErrorLimit = 64 * 1024

    private init(pid: pid_t, input: Int32, log: SystemSSHProcessLog, onProcessGroup: @escaping @Sendable (pid_t) -> Void) {
        self.pid = pid
        self.input = input
        self.log = log
        self.owner = ProcessIdentity.current()
        state.withLockedValue { $0.onProcessGroup = onProcessGroup }
    }

    /// Starts `executable` with `options`, in a session of its own and with
    /// only the variables it needs: a clean PATH, a shell, and the home and
    /// temporary folders, which in the sandbox are the container's.
    /// `descriptors`, the agent sockets, become its descriptors 3 and on.
    /// `onProcessGroup` is called once with the process group of ssh, as
    /// soon as the supervisor reports its stopped member, which it does
    /// after binding the agent sockets and before starting ssh. It runs on
    /// the thread that reads the supervisor's output, not on the
    /// concurrency pool, so it does not wait for a task to be scheduled.
    static func start(
        _ executable: URL, options: SupervisorOptions, log: SystemSSHProcessLog, directory: String? = nil,
        descriptors: [Int32] = [], onProcessGroup: @escaping @Sendable (pid_t) -> Void = { _ in }
    ) throws -> SupervisorProcess {
        let input = try Spawn.pipe()
        let output = try Spawn.pipe()
        let errors = try Spawn.pipe()
        let environment = [
            "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh", "HOME": NSHomeDirectory(),
            "TMPDIR": NSTemporaryDirectory(),
        ]
        let pid: pid_t
        do {
            pid = try Spawn.start(
                executable.path, arguments: [executable.path] + options.arguments, environment: environment,
                stdin: .descriptor(input.read), stdout: .descriptor(output.write), stderr: .descriptor(errors.write),
                newSession: true, directory: directory, descriptors: descriptors)
        } catch {
            for descriptor in [input.read, input.write, output.read, output.write, errors.read, errors.write] {
                close(descriptor)
            }
            throw DriverError.connectionFailed("SSH: \(error)")
        }
        close(input.read)
        close(output.write)
        close(errors.write)

        let process = SupervisorProcess(pid: pid, input: input.write, log: log, onProcessGroup: onProcessGroup)
        process.record(pid)
        process.read(output.read, until: process.outputRead) { process, data in process.received(output: data) }
        process.read(errors.read, until: process.errorsRead) { process, data in process.received(error: data) }
        let thread = Thread { process.reap() }
        thread.name = "berrydb-ssh-supervisor \(pid)"
        thread.start()
        return process
    }

    var exitStatus: Int32? { state.withLockedValue { $0.exitStatus } }
    /// Without what `SSHServerAlgorithms.logOption` adds, which says nothing
    /// about a failure.
    var standardError: String {
        SSHServerAlgorithms.withoutLog(output)
    }

    var algorithmLog: String { output }

    private var output: String { state.withLockedValue { String(decoding: $0.standardError, as: UTF8.self) } }

    func onExit(_ handler: @escaping @Sendable () -> Void) { ended.observe(handler) }

    /// Polls until ssh has created its forward socket, the supervisor exits
    /// or `timeout` passes. ssh sets up `LocalForward` listeners in
    /// `ssh_init_forwarding()`, called from `ssh_session2()`, which `main()`
    /// in ssh.c of OpenSSH 10.6p1 calls only after `ssh_login()`
    /// (sshconnect.c) has signed in, so the socket's existence already
    /// proves sign-in. Nothing connects to it: a probe connection would
    /// make ssh open a channel to the target and drop it, which a database
    /// logs as a failed connection and MySQL counts toward
    /// `max_connect_errors`.
    ///
    /// `unix_listener()` in misc.c of OpenSSH 10.6p1 calls bind(), which
    /// creates the file, and listen() right after it; the socket must be
    /// seen on two polls in a row, so listen() has run before the first
    /// client connects.
    ///
    /// The timeout is ssh's, not this task's: a poll that runs only after
    /// the deadline, because every thread of the concurrency pool was busy
    /// meanwhile, and finds the socket polls once more instead of timing
    /// out.
    func waitUntilListening(onSocket path: String, timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        var seen = false
        while true {
            if let status = exitStatus { throw Failure.exited(status) }
            if Self.isSocket(path) {
                if seen { return }
                seen = true
            } else {
                seen = false
            }
            guard seen || ContinuousClock.now < deadline else { throw Failure.timedOut }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func isSocket(_ path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK
    }

    /// Closes the supervisor's input, which makes it end ssh and exit, and
    /// waits for that. A supervisor still running after five seconds gets
    /// SIGTERM, and SIGKILL two seconds later. ssh is in a process group of
    /// its own, which the kernel hangs up once the supervisor's exit
    /// orphans it.
    ///
    /// The waits end on the exit or on a timer, never on cancellation: a
    /// connect the user cancels calls this from a cancelled task, where
    /// `Task.sleep` returns at once and the supervisor would be killed
    /// before it could end ssh and remove the agent sockets' files.
    func stop() async {
        // The callback is released outside the lock, so nothing it frees
        // runs under it, and before the waits for the exit.
        let alreadyClosed: Bool
        do {
            let (closed, released) = state.withLockedValue { state -> (Bool, (@Sendable (pid_t) -> Void)?) in
                defer {
                    state.inputClosed = true
                    state.onProcessGroup = nil
                }
                return (state.inputClosed, state.onProcessGroup)
            }
            alreadyClosed = closed
            _ = released
        }
        if !alreadyClosed { close(input) }
        for (wait, signal) in [(5000, SIGTERM), (2000, SIGKILL)] {
            if await waitForExit(milliseconds: wait) { return }
            let signalled = state.withLockedValue { state -> Bool in
                guard state.exitStatus == nil else { return false }
                kill(-pid, signal)
                return true
            }
            guard signalled else { break }
        }
        _ = await waitForExit(milliseconds: nil)
    }

    /// Whether the exit was recorded within `milliseconds`, or at all when
    /// nil.
    private func waitForExit(milliseconds: Int?) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let resumed = NIOLockedValueBox(false)
            let resume: @Sendable (Bool) -> Void = { exited in
                let first = resumed.withLockedValue { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: exited) }
            }
            ended.observe { resume(true) }
            if let milliseconds {
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { resume(false) }
            }
        }
    }

    // MARK: Reading and reaping

    /// Reads `descriptor` on a thread of its own until end of file, which
    /// comes once every process holding the pipe's other end has exited.
    /// The supervisor alone holds its standard output; ssh shares its
    /// standard error.
    private func read(
        _ descriptor: Int32, until done: DispatchGroup, _ handle: @escaping @Sendable (SupervisorProcess, Data) -> Void
    ) {
        done.enter()
        let thread = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count > 0 {
                    handle(self, Data(buffer[0..<count]))
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(descriptor)
            done.leave()
        }
        thread.name = "berrydb-ssh-supervisor output"
        thread.start()
    }

    private func received(output data: Data) {
        let (reports, handOver) = state.withLockedValue {
            state -> ([ChildReport], (callback: @Sendable (pid_t) -> Void, group: pid_t)?) in
            state.standardOutput += data
            guard let last = state.standardOutput.lastIndex(of: UInt8(ascii: "\n")) else { return ([], nil) }
            let complete = state.standardOutput[...last]
            state.standardOutput = Data(state.standardOutput[(last + 1)...])
            let reports = String(decoding: complete, as: UTF8.self).split(separator: "\n")
                .compactMap(ChildReport.init(line:))
            guard state.processGroup == nil, let sentinel = reports.first(where: { $0.role == .sentinel }) else {
                return (reports, nil)
            }
            state.processGroup = sentinel.pid
            let callback = state.onProcessGroup
            state.onProcessGroup = nil
            return (reports, callback.map { ($0, sentinel.pid) })
        }
        for report in reports { record(report.pid) }
        if let handOver { handOver.callback(handOver.group) }
    }

    private func received(error data: Data) {
        state.withLockedValue { state in
            state.standardError += data
            if state.standardError.count > Self.standardErrorLimit {
                state.standardError = Data(state.standardError.suffix(Self.standardErrorLimit))
            }
        }
        tunnelTrace("ssh: \(String(decoding: data, as: UTF8.self))")
    }

    /// Adds `pid` to the process log, so a later launch can end it if this
    /// run cannot.
    private func record(_ pid: pid_t) {
        guard let owner, let identity = ProcessIdentity.of(pid: pid) else { return }
        state.withLockedValue { $0.recorded.append(identity) }
        log.add(identity, owner: owner)
    }

    /// Runs on its own thread: `waitpid` blocks until the supervisor exits.
    /// The supervisor ends its children before it exits, so they leave the
    /// log with it.
    ///
    /// The supervisor is reaped only together with recording its status,
    /// under the lock `stop` signals under. Until then it is a zombie, so
    /// its PID, which is also its process group ID, cannot be given to
    /// another process that `stop` would then signal.
    private func reap() {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
        // Every PID the supervisor reported is read before its survivors are
        // looked for.
        outputRead.wait()
        let recorded = state.withLockedValue { $0.recorded }
        // A supervisor killed with SIGKILL cannot end its children; the
        // kernel hangs up their process group when the supervisor's exit
        // orphans it (see `startSentinel` in the supervisor). Any child
        // still running here is ended as well: they are this run's own
        // processes, checked by start time and path, which this run may
        // signal.
        let survivors = recorded.filter { $0.pid != pid && $0.isRunning }
        for survivor in survivors { kill(survivor.pid, SIGTERM) }
        for _ in 0..<50 where survivors.contains(where: \.isRunning) { usleep(20_000) }
        for survivor in survivors where survivor.isRunning { kill(survivor.pid, SIGKILL) }
        // The exit is reported once ssh's last words are read, so the error
        // of a failed connect can quote them.
        _ = errorsRead.wait(timeout: .now() + 2)
        // Every report was read above, so the callback can no longer run.
        // It is released outside the lock, so nothing it frees runs under
        // it, and before the exit is announced.
        do {
            let released = state.withLockedValue { state -> (@Sendable (pid_t) -> Void)? in
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                state.exitStatus = status
                defer { state.onProcessGroup = nil }
                return state.onProcessGroup
            }
            _ = released
        }
        log.remove(recorded)
        ended.fire()
    }

    /// The input stays open until `stop` or release, never closed when the
    /// supervisor exits on its own, so `stop` never closes a descriptor
    /// number the process has since reused.
    deinit {
        if !state.withLockedValue({ $0.inputClosed }) { close(input) }
    }
}

final class SystemSSHTransport: SSHTransport {
    /// Where ssh listens for the channels it forwards.
    enum Endpoint: Equatable {
        case socket(String)
        case loopback(port: Int)
    }

    private let process: SupervisorProcess
    let endpoint: Endpoint
    private let target: SSHForwardTarget
    private let directory: String
    private let servers: [String]
    let outdatedAlgorithms: [[String]]
    let certificates: [SSHCertificateInUse]
    private let foundAlgorithms = NIOLockedValueBox<[SSHServerAlgorithms]>([])

    init(
        process: SupervisorProcess, endpoint: Endpoint, target: SSHForwardTarget, directory: String,
        servers: [String] = [], outdatedAlgorithms: [[String]] = [], certificates: [SSHCertificateInUse] = []
    ) {
        self.process = process
        self.endpoint = endpoint
        self.target = target
        self.directory = directory
        self.servers = servers
        self.outdatedAlgorithms = outdatedAlgorithms
        self.certificates = certificates
        _ = algorithms
    }

    /// Kept once found: ssh logs each new key exchange too, and only the end
    /// of what it printed is held. What it logged may still be on its way
    /// when the connection stands, so an empty answer is asked for again.
    var algorithms: [SSHServerAlgorithms] {
        foundAlgorithms.withLockedValue { found in
            if found.isEmpty { found = SSHServerAlgorithms.read(log: process.algorithmLog, servers: servers) }
            return found
        }
    }

    var isConnected: Bool { process.exitStatus == nil }

    /// ssh takes the target when it starts. Another one would need a control
    /// socket, which ssh makes only under a name in the file system, or a
    /// SOCKS port, and either opens every host behind the server to every
    /// process of this user. A tunnel to another target therefore signs in
    /// with an ssh of its own.
    var onlyTarget: SSHForwardTarget? { target }

    /// ssh takes no such question from outside. Its own keepalives find a
    /// dead connection within about a minute.
    func probe() {}

    /// Fires when the supervisor exits, which it does when ssh exits: the
    /// server or the network ending the connection, missed keepalives, or
    /// `close()`.
    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        process.onExit(handler)
    }

    /// ssh ends the connection on its own only for a reason this process
    /// does not learn: it handles key exchanges the server starts itself.
    var endReason: SSHTunnelEnd { .connectionClosed }

    func openChannel(
        to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws {
        guard target == self.target else {
            throw DriverError.connectionFailed("SSH: this connection forwards to another server")
        }
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer(initializer)
        switch endpoint {
        case .socket(let path):
            _ = try await bootstrap.connect(unixDomainSocketPath: path).get()
        case .loopback(let port):
            _ = try await bootstrap.connect(host: "127.0.0.1", port: port).get()
        }
    }

    func close() async {
        await process.stop()
        try? FileManager.default.removeItem(atPath: directory)
    }
}

/// The `DriverError` for a supervisor that exited before ssh was ready,
/// read from its exit status and ssh's standard error.
enum SystemSSHError {
    /// A server of the route, as ssh's errors name it.
    struct Server {
        /// Its `Host` block's alias, which ssh's changed-key warning names.
        let alias: String
        let host: String
        let port: Int
        let username: String
        /// "jump host 1 (edge:22)", nil when the route has one server.
        let label: String?
        /// The fingerprint the store pins for it.
        let stored: String?
        /// The key the askpass program saw for it, for a server
        /// checked by fingerprint, where ssh itself prints none.
        let askpassPresented: Askpass.PresentedKey?
        /// Whether ssh asks the askpass program about its host key, which
        /// it does for every such server it reaches. False for a server
        /// whose full key is pinned, which ssh checks without asking.
        var asksAboutHostKey = false
        /// Whether its ssh marked that it signed in to it, which only the
        /// ssh of a jump host does (`SystemSSHConfig.signedInMarker`).
        var signedIn = false
    }

    static func driverError(status: Int32, stderr: String, route: [Server]) -> DriverError {
        if stderr.contains("Host key verification failed.") {
            return hostKeyError(stderr: stderr, route: route)
        }
        let prefix = SystemSSHEngine.executableName + ": "
        let lines = stderr.split(whereSeparator: \.isNewline)
            .map { $0.hasPrefix(prefix) ? $0.dropFirst(prefix.count) : $0 }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else {
            let exit = status & 0x7f == 0 ? "status \((status >> 8) & 0xff)" : "signal \(status & 0x7f)"
            return .connectionFailed("SSH: ssh exited with \(exit)")
        }
        if last == "stdio forwarding failed", route.count > 1 {
            return forwardingFailed(route: route)
        }
        // ssh names the server it could not reach or sign in to by its host
        // name, its port and its user ("ssh: connect to host 10.0.0.2 port
        // 22: Connection refused", "berry@10.0.0.2: Permission denied
        // (publickey)."), the user as `printed` writes it. The server is
        // named when only one matches.
        let matching = route.filter { server in
            last.contains("host \(server.host) port \(server.port):") || last.contains("hostname \(server.host):")
                || (!server.username.isEmpty && last.hasPrefix("\(printed(server.username))@\(server.host): "))
        }
        guard matching.count == 1, let label = matching[0].label else { return .connectionFailed("SSH: \(last)") }
        return .connectionFailed("SSH, \(label): \(last)")
    }

    /// Whether ssh printed nothing but that a server could not be reached or
    /// left early, which can pass by itself. The words are those of ssh.c,
    /// packet.c, kex.c and channels.c in OpenSSH 10.6p1. Any other line
    /// stops the tries: behind a jump host that refused the key, the last
    /// line also says that the connection was closed.
    static func canPass(stderr: String) -> Bool {
        let signs = [
            "ssh: connect to host ", "Could not resolve hostname ", "stdio forwarding failed", "open failed: connect failed",
            "Connection closed by ", "Connection reset by ", "Connection timed out during banner exchange",
            "kex_exchange_identification: ", "Timeout, server ", "Broken pipe",
        ]
        let lines = stderr.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
        return !lines.isEmpty && lines.allSatisfy { line in signs.contains { line.contains($0) } }
    }

    /// `text` as ssh writes it to standard error: through `strnvis()` with
    /// `VIS_SAFE | VIS_OCTAL` (`LOG_STDERR_VIS` in log.c of OpenSSH 9.8p1
    /// and 10.6p1), which doubles a backslash and writes each byte of a
    /// character outside ASCII as a backslash and three octal digits.
    /// OpenSSH 10.6p1 printed the user `CORP\alice dé` as
    /// `CORP\\alice d\303\251` (recorded against a local sshd). A user name
    /// with a control character, which `VIS_SAFE` treats apart, is never
    /// written to the configuration (`SystemSSHConfig.username`).
    static func printed(_ text: String) -> String {
        var printed = ""
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\\"): printed += "\\\\"
            case 0x20...0x7E: printed.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                let octal = String(byte, radix: 8)
                printed += "\\" + String(repeating: "0", count: 3 - octal.count) + octal
            }
        }
        return printed
    }

    /// The error for a jump host whose ssh could not open its `ssh -W`
    /// connection to the next server. OpenSSH 10.6p1 prints only "stdio
    /// forwarding failed" at `LogLevel ERROR`, the same line whichever jump
    /// host it was (recorded through two jump hosts against local sshd).
    /// That jump host is the last server whose ssh signed in: the ssh of a
    /// server reaches it only through the forward of the one before. Each
    /// ssh marks that it signed in (`SystemSSHConfig.signedInMarker`), so
    /// the last mark names the jump host. Without any mark, the askpass
    /// program's reports narrow it down: ssh asks about the host key of
    /// each server it reaches unless that server's full key is pinned, and
    /// never about one it does not reach. A server pinned in full then
    /// leaves no trace, so the error lists every jump host that may have
    /// failed.
    private static func forwardingFailed(route: [Server]) -> DriverError {
        let jumps = Array(route.indices.dropLast())
        var candidates: [Int]
        if let lastSignedIn = route.indices.last(where: { route[$0].signedIn }) {
            candidates = jumps.contains(lastSignedIn) ? [lastSignedIn] : []
        } else {
            let lastReached = route.indices.last { route[$0].asksAboutHostKey && route[$0].askpassPresented != nil }
                ?? 0
            let firstNotReached = route.indices.first {
                route[$0].asksAboutHostKey && route[$0].askpassPresented == nil
            } ?? route.count
            candidates = jumps.filter { $0 >= lastReached && $0 < firstNotReached }
        }
        // Marks or reports that cannot come from one route say nothing
        // about which jump host failed.
        if candidates.isEmpty { candidates = jumps }
        if candidates.count == 1, let jump = route[candidates[0]].label, let next = route[candidates[0] + 1].label {
            return .connectionFailed("SSH, \(jump): could not open a connection to \(next)")
        }
        let labels = candidates.compactMap { route[$0].label }.joined(separator: ", ")
        return .connectionFailed(
            "SSH: one of these jump hosts could not open a connection to the server after it: \(labels)")
    }

    /// The server whose key ssh refused: the one its changed-key warning
    /// names ("Host key for hop1 has changed", OpenSSH 10.6p1), else the
    /// one checked by fingerprint whose askpass program saw another key.
    private static func hostKeyError(stderr: String, route: [Server]) -> DriverError {
        if let server = route.first(where: { $0.stored == nil && $0.askpassPresented != nil }),
           let key = server.askpassPresented {
            return .sshHostKeyUnknown(
                host: server.host, port: server.port, keyType: key.type, fingerprint: key.fingerprint, listed: nil)
        }
        let named = changedAlias(in: stderr).flatMap { alias in route.first { $0.alias == alias } }
        let refusedPin = route.first { server in
            server.stored != nil && server.askpassPresented != nil && server.askpassPresented?.fingerprint != server.stored
        }
        guard let server = named ?? refusedPin ?? (route.count == 1 ? route.first : nil) else {
            return .connectionFailed("SSH: host key verification failed")
        }
        let presented = (named != nil || route.count == 1 ? presentedFingerprint(in: stderr) : nil)
            ?? server.askpassPresented?.fingerprint
        if let stored = server.stored, let presented, presented != stored {
            return .sshHostKeyChanged(host: server.host, port: server.port, stored: stored, presented: presented)
        }
        return .connectionFailed("SSH: host key verification failed for \(server.host):\(server.port)")
    }

    /// The alias in "Host key for hop1 has changed and you have requested
    /// strict checking." (OpenSSH 10.6p1, `check_host_key()` in
    /// sshconnect.c).
    static func changedAlias(in stderr: String) -> String? {
        for line in stderr.split(whereSeparator: \.isNewline) where line.hasPrefix("Host key for ") {
            let rest = line.dropFirst("Host key for ".count)
            guard let end = rest.range(of: " has changed") else { continue }
            return String(rest[..<end.lowerBound])
        }
        return nil
    }

    /// The fingerprint in ssh's changed-key warning, which ends with "The
    /// fingerprint for the RSA key sent by the remote host is" and the
    /// fingerprint on the next line, followed by a full stop (OpenSSH
    /// 10.6p1, `warn_changed_key()` in sshconnect.c). Only that one line is
    /// read, and only a SHA-256 fingerprint is taken.
    static func presentedFingerprint(in stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline)
        guard let index = lines.firstIndex(where: {
            $0.hasPrefix("The fingerprint for the ") && $0.hasSuffix(" key sent by the remote host is")
        }), index + 1 < lines.count else { return nil }
        var candidate = lines[index + 1]
        if candidate.hasSuffix(".") { candidate = candidate.dropLast() }
        return Askpass.isSHA256Fingerprint(candidate) ? String(candidate) : nil
    }
}

/// The servers that a run diagnosing a refused RSA key showed refuse it
/// for a reason other than SHA-1 (`SSHSignInFailure`): a key or a user the
/// server does not authorize, or a server that accepts no RSA signature.
/// Each diagnosis costs the server a second failed sign-in, which sshd logs
/// and penalises like any other (`PerSourcePenalties authfail` in
/// sshd_config(5) of OpenSSH 10.6p1) and which tools that ban an address
/// after failed sign-ins count; a server found so is not diagnosed again
/// while the app runs, so each later refused connect fails once.
///
/// A server is known by the address of every server of the route up to it:
/// the same address behind another jump host may be another machine. The
/// lock is held only to read or change the set, never across a connect.
final class SSHSignInDiagnoses: Sendable {
    static let shared = SSHSignInDiagnoses()

    private struct Server: Hashable {
        let host: String
        let port: Int
    }

    private let noSHA1Need = NIOLockedValueBox(Set<[Server]>())

    private static func path(_ route: [SSHHop], to server: Int) -> [Server] {
        route.prefix(server + 1).map { Server(host: $0.host, port: $0.port) }
    }

    func needsNoSHA1(route: [SSHHop], server: Int) -> Bool {
        let path = Self.path(route, to: server)
        return noSHA1Need.withLockedValue { $0.contains(path) }
    }

    func recordNoSHA1Need(route: [SSHHop], server: Int) {
        let path = Self.path(route, to: server)
        noSHA1Need.withLockedValue { _ = $0.insert(path) }
    }
}
