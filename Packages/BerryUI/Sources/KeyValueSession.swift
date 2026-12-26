import BerryCore
import BerryKeyValueKit
import BerryDriverKit
import BerryTunnel
import Foundation
import os

/// The key-value sibling of `Session` (BerryCore) / `DataSourceSession` — one
/// active `KeyValueDriver` connection per workspace, mutually exclusive with
/// both: connecting to one tears down the others.
/// No `kind` field like `DataSourceSession` — Redis has no document/vector
/// split, just one shape.
public struct KeyValueSession: ProtectedSession, Sendable, Identifiable {
    public let id: UUID
    /// Saved profile this session was opened from — mirrors `Session.profileID`.
    public let profileID: UUID?
    package let liveProtection: LiveProtection
    let live: ReopenableConnection<any KeyValueConnection>
    public var connection: any KeyValueConnection { live.current }
    public typealias Connect = @Sendable () async throws -> any KeyValueConnection
    public let capabilities: KeyValueCapabilities
    public let driverDisplayName: String
    /// The connection's display name (profile name) — same reasoning as
    /// `DataSourceSession.displayName`.
    public let displayName: String
    /// The numbered database (Redis/Valkey: 0–15) selected at connect time
    /// via `ConnectionSheet` — `KeyValueBrowserView`'s live switcher
    /// initializes from this so it reflects the DB the connection actually opened on, not always 0.
    public let database: Int
    /// The one selected last, shared by every copy of this value.
    private let chosenDatabase: OSAllocatedUnfairLock<Int>
 /// Non-nil when the connection runs through an SSH tunnel.
    public let tunnel: SSHTunnel?

    public init(
        id: UUID = UUID(),
        profileID: UUID?,
        isProduction: Bool = false,
        protection: ConnectionProtection? = nil,
        connection: any KeyValueConnection,
        capabilities: KeyValueCapabilities,
        driverDisplayName: String,
        displayName: String,
        database: Int = 0,
        tunnel: SSHTunnel? = nil,
        connect: Connect? = nil
    ) {
        self.id = id
        self.profileID = profileID
        liveProtection = LiveProtection(protection ?? ConnectionProtection(isProduction: isProduction))
        live = ReopenableConnection(connection, tunnel: tunnel, connect: connect)
        chosenDatabase = OSAllocatedUnfairLock(initialState: database)
        self.capabilities = capabilities
        self.driverDisplayName = driverDisplayName
        self.displayName = displayName
        self.database = database
        self.tunnel = tunnel
    }

    func selectDatabase(_ index: Int) async throws {
        try await live.sending(isWrite: false) { try await $0.selectDatabase(index) }
        chosenDatabase.withLock { $0 = index }
    }

    /// Fails when the chosen database cannot be selected, since the same key
    /// can stand for something else in another one.
    func reopen() async throws {
        let chosen = chosenDatabase.withLock { $0 }
        try await live.reopen(
            prepare: { if chosen != database { try await $0.selectDatabase(chosen) } }, close: { await $0.close() })
    }

    /// Closes the connection and its tunnel once the writes that were sent
    /// have ended.
    func closeWhenIdle() async {
        await live.waitForWrites()
        await connection.close()
        await tunnel?.close()
    }
}
