import BerryDriverKit
// Citadel's SSHClient predates strict concurrency; it is thread-safe in
// practice (NIO event-loop bound) — treat its Sendable gaps as warnings.
@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Dev-only tracing, enabled with BERRYDB_TUNNEL_DEBUG=1.
@inline(__always)
func tunnelTrace(_ message: @autoclosure () -> String) {
    if ProcessInfo.processInfo.environment["BERRYDB_TUNNEL_DEBUG"] != nil {
        FileHandle.standardError.write(Data("[tunnel] \(message())\n".utf8))
    }
}

/// SSH tunnel: connects to a bastion via
/// Citadel and exposes a local 127.0.0.1 port; every accepted local socket is
/// piped through an SSH direct-tcpip channel to the target host.
///
/// Host keys are pinned trust-on-first-use: the first
/// key seen for a bastion is recorded; a later mismatch hard-fails the connect
/// (`DriverError.sshHostKeyChanged`) as MITM protection.
public final class SSHTunnel: Sendable {
    private let client: SSHClient
    private let serverChannel: Channel

    /// Local endpoint drivers should connect to.
    public let localPort: Int

    private init(client: SSHClient, serverChannel: Channel, localPort: Int) {
        self.client = client
        self.serverChannel = serverChannel
        self.localPort = localPort
    }

    public static func open(
        _ ssh: SSHConfig,
        targetHost: String,
        targetPort: Int,
        knownHosts: KnownHostsStore = .standard()
    ) async throws -> SSHTunnel {
        let validator = TOFUHostKeyValidator(store: knownHosts, host: ssh.host, port: ssh.port)
        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: ssh.host,
                port: ssh.port,
                authenticationMethod: try authMethod(for: ssh),
                hostKeyValidator: .custom(validator),
                reconnect: .never
            )
        } catch let error as DriverError {
            throw error
        } catch {
            // A host-key mismatch surfaces as a generic handshake failure; turn
 // it into the precise, actionable error.
            if let mismatch = validator.mismatch {
                throw DriverError.sshHostKeyChanged(
                    host: ssh.host, port: ssh.port,
                    stored: mismatch.stored, presented: mismatch.presented
                )
            }
            throw DriverError.connectionFailed("SSH: \(error)")
        }

        // Local listener on an ephemeral port; each accepted connection gets
        // its own direct-tcpip channel glued to it. The local glue attaches
        // SYNCHRONOUSLY on accept (no autoRead games — early bytes are
        // buffered by the SSH-side glue until its channel opens).
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { localChannel in
                tunnelTrace("accepted local connection, opening direct-tcpip…")
                let (localGlue, remoteGlue) = GlueHandler.matchedPair()
                localGlue.label = "local"
                remoteGlue.label = "ssh"
                do {
                    try localChannel.pipeline.syncOperations.addHandler(localGlue)
                } catch {
                    return localChannel.eventLoop.makeFailedFuture(error)
                }

                Task {
                    do {
                        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                        _ = try await client.createDirectTCPIPChannel(
                            using: SSHChannelType.DirectTCPIP(
                                targetHost: targetHost,
                                targetPort: targetPort,
                                originatorAddress: originator
                            )
                        ) { channel in
                            // Citadel already installs its DataToBufferCodec on
                            // direct-tcpip channels — the child speaks raw
                            // ByteBuffer, so the glue attaches directly.
                            channel.pipeline.addHandler(remoteGlue)
                        }
                        tunnelTrace("direct-tcpip open, glue complete")
                    } catch {
                        tunnelTrace("direct-tcpip FAILED: \(error)")
                        localChannel.close(promise: nil)
                    }
                }
                return localChannel.eventLoop.makeSucceededVoidFuture()
            }

        let serverChannel: Channel
        do {
            serverChannel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        } catch {
            try? await client.close()
            throw DriverError.connectionFailed("SSH tunnel bind failed: \(error)")
        }
        guard let localPort = serverChannel.localAddress?.port else {
            try? await client.close()
            throw DriverError.connectionFailed("SSH tunnel has no local port")
        }
        return SSHTunnel(client: client, serverChannel: serverChannel, localPort: localPort)
    }

    public func close() async {
        try? await serverChannel.close()
        try? await client.close()
    }

    // MARK: - Authentication

    static func authMethod(for ssh: SSHConfig) throws -> SSHAuthenticationMethod {
        if let keyPath = ssh.privateKeyPath, !keyPath.isEmpty {
            let pem: String
            do {
                pem = try String(contentsOfFile: (keyPath as NSString).expandingTildeInPath, encoding: .utf8)
            } catch {
                throw DriverError.connectionFailed("SSH: cannot read private key at \(keyPath)")
            }
            return try keyAuth(pem: pem, ssh: ssh)
        }
        guard let password = ssh.password else {
            throw DriverError.connectionFailed("SSH: missing password or private key")
        }
        return .passwordBased(username: ssh.username, password: password)
    }

    /// Public-key auth from a private key file. OpenSSH-format keys go through
    /// Citadel (ed25519, RSA) and `OpenSSHECDSAKey` (unencrypted ECDSA);
    /// classic PEM keys (PKCS#1, SEC1, PKCS#8, encrypted or not) are read by
    /// `PEMPrivateKey`, so no other process ever sees the key or passphrase.
    static func keyAuth(pem rawPEM: String, ssh: SSHConfig) throws -> SSHAuthenticationMethod {
        // Key files saved by editors or copied from chat tools often start with
        // a blank line; the armor check below and Citadel both need the BEGIN line first.
        let pem = rawPEM.trimmingCharacters(in: .whitespacesAndNewlines)
        let passphrase = ssh.keyPassphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
        if !pem.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"), pem.contains("PRIVATE KEY-----") {
            return try pemKeyAuth(pem: pem, ssh: ssh)
        }

        let keyType: SSHKeyType
        do {
            keyType = try SSHKeyDetection.detectPrivateKeyType(from: pem)
        } catch {
            throw DriverError.connectionFailed(
                "SSH: unreadable private key — expected an OpenSSH key "
                    + "(begins with “-----BEGIN OPENSSH PRIVATE KEY-----”)"
            )
        }

        do {
            if keyType == .ed25519 {
                let key = try Curve25519.Signing.PrivateKey(sshEd25519: pem, decryptionKey: passphrase)
                return .ed25519(username: ssh.username, privateKey: key)
            } else if keyType == .rsa {
                let key = try Insecure.RSA.PrivateKey(sshRsa: pem, decryptionKey: passphrase)
                // rsa-sha2-512/256 (RFC 8332) first, falling back to legacy
                // ssh-rsa (SHA-1) — OpenSSH 8.8+ rejects ssh-rsa by default, so
 // plain.rsa(...) fails against any stock modern server.
                return .rsaSHA2(username: ssh.username, privateKey: key)
            } else if keyType == .ecdsaP256 || keyType == .ecdsaP384 || keyType == .ecdsaP521 {
                // Citadel can't parse OpenSSH ECDSA keys — our own parser
                // (unencrypted only) feeds its p256/p384/p521 auth methods.
                switch try OpenSSHECDSAKey.parse(pem: pem) {
                case .p256(let key): return .p256(username: ssh.username, privateKey: key)
                case .p384(let key): return .p384(username: ssh.username, privateKey: key)
                case .p521(let key): return .p521(username: ssh.username, privateKey: key)
                }
            } else {
                throw DriverError.connectionFailed(
                    "SSH: \(keyType) keys aren't supported yet — use an ed25519, RSA, or ECDSA key"
                )
            }
        } catch let error as DriverError {
            throw error
        } catch OpenSSHECDSAKey.ParseError.encrypted {
            throw DriverError.connectionFailed(
                "SSH: passphrase-protected ECDSA keys aren't supported yet — remove the passphrase or use ed25519/RSA"
            )
        } catch {
            // Usually a wrong/missing passphrase for an encrypted key.
            throw DriverError.connectionFailed(
                "SSH: could not load the \(keyType) private key — check the passphrase"
            )
        }
    }

    private static func pemKeyAuth(pem: String, ssh: SSHConfig) throws -> SSHAuthenticationMethod {
        do {
            switch try PEMPrivateKey.parse(pem: pem, passphrase: ssh.keyPassphrase) {
            case .ed25519(let key):
                return .ed25519(username: ssh.username, privateKey: key)
            case .rsa(let key):
                return .rsaSHA2(username: ssh.username, privateKey: key)
            case .ecdsa(.p256(let key)):
                return .p256(username: ssh.username, privateKey: key)
            case .ecdsa(.p384(let key)):
                return .p384(username: ssh.username, privateKey: key)
            case .ecdsa(.p521(let key)):
                return .p521(username: ssh.username, privateKey: key)
            }
        } catch PEMPrivateKey.Error.wrongPassphrase {
            throw DriverError.connectionFailed("SSH: could not decrypt the private key — check the passphrase")
        } catch PEMPrivateKey.Error.unsupported(let reason) {
            throw DriverError.connectionFailed("SSH: \(reason)")
        } catch {
            throw DriverError.connectionFailed("SSH: unreadable private key — the PEM file is damaged or not a private key")
        }
    }
}
