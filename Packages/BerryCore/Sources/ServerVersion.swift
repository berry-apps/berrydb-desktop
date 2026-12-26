import BerryDriverKit
import Foundation
import Synchronization

/// What the server of a connection calls its version. Asked for once.
public final class ServerVersion: Sendable {
    private let stored = Mutex<String?>(nil)

    public var known: String? { stored.withLock { $0 } }

    /// Nil for an engine without a statement for it.
    static func query(_ driver: DriverID) -> String? {
        switch driver {
        case .postgres: "SHOW server_version"
        case .mysql: "SELECT VERSION()"
        case .sqlite, .libsql: "SELECT sqlite_version()"
        case .sqlserver: "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion'))"
        case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch: nil
        }
    }

    fileprivate func keep(_ version: String) { stored.withLock { $0 = version } }
}

extension PlanRouter {
    /// The version of the session's server, read on a connection for plans, so
    /// that the session's own is sent nothing. Nil when it could not be read.
    public func serverVersion(of session: Session) async -> String? {
        if let known = session.serverVersion.known { return known }
        guard let query = ServerVersion.query(session.config.driver) else { return nil }
        let version: String?
        if ReadOnlyConnections.supports(session) {
            guard let lease = try? await readOnly.lease(for: session) else { return nil }
            version = try? await Self.text(of: lease.connection.executeReadOnly(query, timeout: Self.backgroundTimeout))
            await lease.finish(failed: version == nil)
        } else {
            version = try? await plain.withLease(for: session) { try await Self.text(of: $0.execute(query)) }
        }
        if let version { session.serverVersion.keep(version) }
        return version
    }

    private static func text(of answer: AsyncThrowingStream<ResultEvent, any Error>) async throws -> String? {
        var text: String?
        for try await event in answer {
            if case .rows(let rows) = event, text == nil { text = rows.first?.first?.displayString }
        }
        return text
    }
}
