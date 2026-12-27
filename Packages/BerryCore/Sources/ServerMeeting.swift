import BerryDriverKit
import Foundation
import os

/// Connecting in the "Automatic" TLS setting: the server is recognised before
/// anything about the account is sent, and a person is asked only where that
/// is needed.
extension ConnectionConfig {
    /// Connects with `connect`, which gets this configuration held to its
    /// server, and returns the connection with that configuration. What there
    /// is to remember is its `recognition`. A TLS mode chosen by hand is used
    /// as it is.
    ///
    /// This configuration is the dialed one, with its SSH tunnel open.
    /// `isAttended` is false where nobody can answer a `ServerQuestion`,
    /// which this throws.
    package func meetingServer<Connection: Sendable>(
        isAttended: Bool = true, _ connect: @Sendable (ConnectionConfig) async throws -> Connection
    ) async throws -> (Connection, ConnectionConfig) {
        guard let recognition else { return (try await connect(self), self) }
        let checks = ServerProbe.all(for: self)
        let shortChecks = checks.map { $0.within(.seconds(3)) }
        let held: ConnectionConfig
        switch recognition {
        case .new:
            if let vouched = try await heldToSavedFile(checks) {
                held = vouched
            } else {
                held = try await recognised(as: whoIsThere(checks, before: nil))
            }
        case .earlier:
            held = isAttended ? try await rememberingWhatWorked(shortChecks) : self
        case .known(.unchecked) where !isNearServer:
            held = try await recognised(as: whoIsThere(checks, before: nil))
        case .known(.withoutTLS) where isAttended && !isNearServer:
            // It may offer TLS by now.
            held = try await recognised(as: whoIsThere(shortChecks, before: .withoutTLS, orWhenSilent: .withoutTLS))
        case .known(let server) where server.isEncryptedOnly:
            // The sign-in would take any certificate. By now the server may
            // have one that can be verified, or one of another kind.
            held = try await recognised(as: whoIsThere(shortChecks, before: server, orWhenSilent: server))
        case .known(let server):
            held = recognised(as: server)
        }
        do {
            return (try await connect(held), held)
        } catch {
            guard held.recognition == recognition, let before = recognition.known, !(error is CancellationError) else { throw error }
            // The server may be another one than before, which a driver can
            // only report as a failed connection.
            let now = try await whoIsThere(shortChecks, before: before, orWhenSilent: before)
            guard now != before else { throw error }
            let changed = recognised(as: now)
            return (try await connect(changed), changed)
        }
    }

    /// This configuration, which connects to the same server as `dialed` but
    /// not through its tunnel, with what is known of the server since.
    package func recognising(as dialed: ConnectionConfig) -> ConnectionConfig {
        if let known = dialed.recognition?.known { return recognised(as: known) }
        var copy = self
        copy.recognition = dialed.recognition
        return copy
    }

    /// This configuration in the TLS mode and with the CA file it was saved
    /// with, where that file vouches for the server: then there is nothing to
    /// ask or to remember, and the saved connection stays as it is. Nil where
    /// it does not, or none is saved.
    private func heldToSavedFile(_ checks: [ServerProbe]) async throws -> ConnectionConfig? {
        guard let caCertPath, let check = checks.first, case .certificate(let chain) = try await check.offer(),
              let shown = ServerCertificate(chain: chain, host: check.checkedName),
              case .mode(let mode)? = try? ServerQuestion(self, at: check, finding: .certificate(shown)).check(withCAFile: caCertPath),
              mode == .verifyFull || tlsMode == .verifyCA
        else { return nil }
        var copy = self
        copy.recognition = nil
        return copy
    }

    /// What the server is to be held to. Throws a `ServerQuestion` where only
    /// a person can say.
    /// - Parameters:
    ///   - before: what was remembered of it.
    ///   - orWhenSilent: the answer where the check gets none.
    private func whoIsThere(
        _ checks: [ServerProbe], before: KnownServer?, orWhenSilent: KnownServer? = nil
    ) async throws -> KnownServer {
        // DynamoDB without a host is the public service of AWS.
        guard !checks.isEmpty else { return .verified }
        var (now, failure): (KnownServer?, (any Error)?) = (nil, nil)
        for check in checks {
            let offer: ServerOffer
            do {
                offer = try await check.offer()
            } catch {
                try Task.checkCancellation()
                failure = failure ?? error
                continue
            }
            let server = try decide(offer, check, before: now ?? before)
            now = server
            // The members of a replica set can have a certificate each, and
            // the sign-in may have failed at any of them.
            guard case .trusted? = before, case .trusted = server else { return server }
        }
        if let found = now ?? orWhenSilent { return found }
        throw failure ?? DriverError.connectionFailed("Missing host")
    }

    private func decide(_ offer: ServerOffer, _ check: ServerProbe, before: KnownServer?) throws -> KnownServer {
        let isThisMac = isNearServer && !throughSSHTunnel
        // Before a server on this Mac lies no network, and the way through a
        // tunnel is protected. A server behind one that has changed is asked
        // about all the same, and so is one without TLS where the address
        // asks for it.
        let asks = !isThisMac && (before != nil || !throughSSHTunnel)
        switch offer {
        case .withoutTLS:
            guard asks || asksForTLS, before != .withoutTLS else { return .withoutTLS }
            throw ServerQuestion(self, at: check, finding: .withoutTLS, before: before)
        case .certificate(let chain):
            if before == .unchecked { return .unchecked }
            guard let shown = ServerCertificate(chain: chain, host: check.checkedName) else {
                throw DriverError.connectionFailed("The certificate of the server cannot be read.")
            }
            let new = shown.known(for: self)
            if shown.problem == nil, let known = new ?? (isNearServer ? .unchecked : nil) { return known }
            switch before {
            case .trusted(let known)? where known.accepts(chain: chain, host: check.checkedName):
                // One that is out of date by now is a question again.
                guard shown.trusted.canBeHeld(by: driver, throughSSHTunnel: throughSSHTunnel) else { break }
                return .trusted(known.adding(shown.trusted))
            case .encryptedOnly(let subject)? where subject == nil || subject == shown.trusted.ownSubject:
                return .encryptedOnly(subject: subject)
            default:
                break
            }
            // A server on this Mac is often made anew, with a new certificate.
            if isThisMac { return .unchecked }
            guard asks else { return new ?? .unchecked }
            throw ServerQuestion(self, at: check, finding: .certificate(shown), before: before)
        }
    }

    /// For a connection saved before servers were remembered. Its mode takes
    /// a server with any certificate, or one without TLS, on some drivers.
    /// There what the server shows is remembered without a question, and a
    /// server that cannot be held to it is always encrypted from now on. On
    /// the others it is decided about as for a new connection. It stays as it
    /// was where the check gets no answer.
    private func rememberingWhatWorked(_ checks: [ServerProbe]) async throws -> ConnectionConfig {
        guard !checks.isEmpty else { return recognised(as: .verified) }
        let takesAny = [.postgres, .mysql, .sqlserver].contains(driver)
        do {
            let (offer, check) = try await ServerProbe.firstOffer(checks)
            switch offer {
            case .withoutTLS where takesAny || driver == .mongodb:
                return recognised(as: .withoutTLS)
            case .certificate(let chain) where takesAny && !isNearServer:
                let known = ServerCertificate(chain: chain, host: check.checkedName)?.known(for: self)
                return recognised(as: known ?? .encryptedOnly(subject: nil))
            default:
                return recognised(as: try decide(offer, check, before: nil))
            }
        } catch let question as ServerQuestion {
            throw question
        } catch {
            try Task.checkCancellation()
            return self
        }
    }
}

/// Opens further connections of an open one to the server that was met, which
/// can be known as something else by the next one. Nobody is there for a
/// question.
package final class RecognisedServer: Sendable {
    private let config: OSAllocatedUnfairLock<ConnectionConfig>

    package init(_ met: ConnectionConfig) { config = OSAllocatedUnfairLock(initialState: met) }

    package func recognise(_ server: KnownServer) { config.withLock { $0 = $0.recognised(as: server) } }

    package func connect<Connection: Sendable>(
        _ connect: @Sendable (ConnectionConfig) async throws -> Connection
    ) async throws -> Connection {
        let (connection, met) = try await config.withLock { $0 }.meetingServer(isAttended: false, connect)
        config.withLock { $0 = met }
        return connection
    }
}
