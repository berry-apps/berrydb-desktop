import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryStore
import Foundation

/// The databases of the server a connection goes to. Each opens in a window of
/// its own, over the same saved connection: its protection, its saved queries,
/// its history and its deletion are those of the connection. What BerryDB
/// stores of a schema belongs to the connection's own database alone.
extension WorkspaceViewModel {
    /// The name of the session's database when it is not the connection's own.
    var otherDatabase: String? { databaseWorkspaceTarget.map { shownDatabaseName ?? $0.database } }

    /// What the assistant's panel says about the database it works in. Nil in
    /// the connection's own one, unless a `USE` led there from another.
    var assistantNote: String? {
        // The server can spell the name in another way than the connection does.
        if let session, session.openedIn != .unknown, let shown = shownDatabaseName,
           shown.caseInsensitiveCompare(session.openedIn.name ?? "") != .orderedSame {
            return L("The connection is in “\(shown)” now. This conversation goes on there, also where it was about another database.")
        }
        guard let database = otherDatabase else { return nil }
        // Of a server without SQL no schema is stored, for no database.
        return session != nil
            ? L("Here the assistant works with “\(database)” and reads its tables from the server. The schema that BerryDB keeps belongs to the connection's own database and is not used.")
            : L("Here the assistant works with “\(database)”. Its conversations are kept apart from those of the connection's own database.")
    }

    /// The connection whose stored schema describes the open session. Nil in
    /// the window of another database: read there, the stored schema would be
    /// that of other tables, and written there, it would record a change of
    /// every table.
    var schemaProfileID: UUID? { databaseWorkspaceTarget == nil ? activeProfileID : nil }

    /// Only a saved connection opens another window without asking for the
    /// server and the password again.
    var hasDatabaseList: Bool { activeProfileID != nil && canListDatabases }

    private var canListDatabases: Bool {
        if let session { return session.capabilities.multipleDatabases }
        return dataSourceSession?.connection is any DatabaseListing
    }

    /// The database the session is in, also after a `USE`.
    var shownDatabaseName: String? {
        if let session {
            guard session.capabilities.multipleDatabases else { return nil }
            return listedDatabase ?? session.openedIn.name
        }
        return dataSourceSession?.workingDatabase
    }

    /// Of a window that is not connected, the title names what it is for.
    var windowTitle: String {
        guard let target = disconnectedTarget else { return connectionTitle }
        guard let connection = profiles.first(where: { $0.id == target.profileID }) else { return target.database }
        return "\(connection.name) — \(target.database)"
    }

    /// The database that the window would connect to, while it has no session.
    var disconnectedTarget: DatabaseWorkspaceTarget? {
        guard session == nil, dataSourceSession == nil, keyValueSession == nil else { return nil }
        return windowTarget
    }

    // MARK: The list

    /// MongoDB makes a database with the first data that is stored in it
    /// (https://www.mongodb.com/docs/manual/core/databases-and-collections/),
    /// so a window opens for any name.
    var makesDatabases: Bool {
        let profileID = activeProfileID ?? windowTarget?.profileID
        return profiles.first { $0.id == profileID }?.driver == .mongodb
    }

    /// Reads the list from this window's connection, or from another open
    /// window of the same one: a database that was dropped can take the
    /// connections to it with it.
    func databasesOfServer() async throws -> [DatabaseInfo] { try await listedDatabases().databases }

    /// The list with the window whose connection read it.
    private func listedDatabases() async throws -> (databases: [DatabaseInfo], from: WorkspaceViewModel) {
        let profileID = activeProfileID ?? windowTarget?.profileID
        let others = Self.openWorkspaces.allObjects.filter { $0 !== self && $0.activeProfileID == profileID }
        var refusal: (any Error)?
        for workspace in [self] + others where workspace.canListDatabases {
            do {
                return (try await workspace.listDatabases(), workspace)
            } catch {
                try Task.checkCancellation()
                refusal = refusal ?? error
            }
        }
        throw refusal ?? DatabaseListUnavailable()
    }

    private struct DatabaseListUnavailable: LocalizedError {
        var errorDescription: String? { L("The databases are listed once a window of this connection is open.") }
    }

    private func listDatabases() async throws -> [DatabaseInfo] {
        if let session {
            let connection = try await metadataConnections.connection(for: session)
            do {
                return try await connection.introspector.databases()
            } catch {
                // One that ended with its database would fail every time, while
                // one that only refuses the list can be reading the schema.
                if !Task.isCancelled, await !connection.ping() {
                    await metadataConnections.discard(sessionID: session.id)
                }
                throw error
            }
        }
        guard let dataSourceSession else { return [] }
        return try await dataSourceSession.live.sending(isWrite: false) { connection in
            try await (connection as? any DatabaseListing)?.databases() ?? []
        }
    }

    // MARK: Another window

    /// What a window for the database `name` opens. A name of the list that
    /// differs from the connection's own only in case is the same database
    /// where no other one matches, as on SQL Server.
    func target(for name: String, among databases: [DatabaseInfo]) -> DatabaseWorkspaceTarget? {
        guard let profileID = activeProfileID ?? windowTarget?.profileID else { return nil }
        var database = name
        if let own = savedProfile(id: profileID)?.ownDatabase, Self.isSame(name, own, among: databases) { database = own }
        return DatabaseWorkspaceTarget(profileID: profileID, database: database)
    }

    static func isSame(_ name: String, _ other: String, among databases: [DatabaseInfo]) -> Bool {
        if name == other { return true }
        guard name.caseInsensitiveCompare(other) == .orderedSame else { return false }
        return databases.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.name) == [name]
    }

    /// The open window that is on the database of `target`, or else one that
    /// waits to connect to it.
    static func workspace(
        on target: DatabaseWorkspaceTarget, among workspaces: [WorkspaceViewModel] = openWorkspaces.allObjects
    ) -> WorkspaceViewModel? {
        let found = workspaces.filter { workspace in
            guard !workspace.isClosed else { return false }
            if let waiting = workspace.disconnectedTarget {
                return waiting.profileID == target.profileID && waiting.database == target.database
            }
            guard workspace.activeProfileID == target.profileID, let shown = workspace.shownDatabaseName else { return false }
            return shown == target.database || workspace.isOnOwnDatabase(named: target.database)
        }
        return found.first { !$0.isWaitingToConnect } ?? found.first
    }

    private var isWaitingToConnect: Bool { disconnectedTarget != nil && !isConnecting }

    /// The server can spell the name in another way than the connection does.
    private func isOnOwnDatabase(named name: String) -> Bool {
        guard databaseWorkspaceTarget == nil, openProfile?.ownDatabase == name else { return false }
        guard let session else { return true }
        return shownDatabaseName == session.openedIn.name
    }

    /// Brings a window that has the database open to the front, and connects
    /// it if it waits for that. False without one.
    ///
    /// - Parameter waiting: a window that waits itself and is to connect to
    ///   the database unless another one is there already.
    static func focus(on target: DatabaseWorkspaceTarget, insteadOf waiting: WorkspaceViewModel? = nil) -> Bool {
        let others = openWorkspaces.allObjects.filter { $0 !== waiting }
        guard let found = workspace(on: target, among: others), let window = found.window else { return false }
        if found.isWaitingToConnect {
            guard waiting == nil else { return false }
            Task { await found.connectDatabaseWorkspace(target) }
        }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// The connection's own database gets an ordinary window, with the stored
    /// schema and the texts of the connection.
    func connectDatabaseWorkspace(_ target: DatabaseWorkspaceTarget) async {
        guard let profile = savedProfile(id: target.profileID) else {
            windowTarget = nil
            errorMessage = Self.connectionIsGone
            return
        }
        let isOther = profile.hasDatabases && profile.ownDatabase != target.database
        await connect(profile: profile, target: isOther ? target : nil)
    }

    /// Connects `profile` again, to the database this window was for.
    func connectAgain(_ profile: ConnectionProfile, alreadyBegun: Bool = false) async {
        let target = windowTarget?.profileID == profile.id ? windowTarget : nil
        await connect(profile: profile, target: target, alreadyBegun: alreadyBegun)
    }

    /// Another window can delete the connection while this one connects.
    func requireSaved(_ target: DatabaseWorkspaceTarget?) throws {
        guard let target, savedProfile(id: target.profileID) == nil else { return }
        windowTarget = nil
        throw DriverError.connectionFailed(Self.connectionIsGone)
    }

    private static var connectionIsGone: String { L("The saved connection for this database is unavailable.") }

    // MARK: A database that is gone

    /// Compares what was listed now with what was listed before. An empty list
    /// where there were tables, or no database where there was one, is what a
    /// dropped database leaves on a connection that outlives it.
    func noteDatabase(listed name: String?, isEmpty: Bool) {
        let hadObjects = !objects.isEmpty || !collections.isEmpty
        if (isEmpty && hadObjects) || (name == nil && listedDatabase != nil) {
            checkForLostDatabase()
        } else if !isEmpty || (name != nil && name != lostDatabase) {
            lostDatabase = nil
        }
    }

    private var openSessionID: UUID? {
        if let session { return session.id }
        return dataSourceSession?.id
    }

    /// Asks the server whether it still has the database.
    func checkForLostDatabase() {
        guard !isConnecting, canListDatabases, let name = shownDatabaseName, let sessionID = openSessionID else { return }
        Task {
            guard let (databases, source) = try? await listedDatabases(), openSessionID == sessionID else { return }
            let place = source === self ? nil : source.shownDatabaseName
            guard let isListed = Self.isListed(name, among: databases, readIn: place, driver: session?.config.driver) else { return }
            lostDatabase = isListed ? nil : name
        }
    }

    /// Nil when the list does not tell: one without any name, or one that was
    /// read in another database, `place`, of Azure SQL Database, which has
    /// that one and `master` alone (`SQLServerIntrospector.databases`).
    static func isListed(_ name: String, among databases: [DatabaseInfo], readIn place: String?, driver: DriverID?) -> Bool? {
        guard !databases.isEmpty else { return nil }
        if databases.contains(where: { $0.name == name }) { return true }
        // PostgreSQL connects to a name only as it is spelled.
        if driver != .postgres, databases.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return true }
        if driver == .sqlserver, let place, !databases.contains(where: { !$0.isSystem && $0.name != place }) { return nil }
        return false
    }

    /// The database that a saved connection opened in its own window, which on
    /// SQL Server can be known to the server alone. Nil while none is open.
    static func openedDatabase(of profileID: UUID) -> String? {
        let own = openWorkspaces.allObjects.first {
            $0.activeProfileID == profileID && $0.databaseWorkspaceTarget == nil && $0.session != nil
        }
        return own?.session?.openedIn.name
    }

    // MARK: What is kept for a database

    /// What the history lists for the database on screen. Where a statement
    /// can move the connection, one that does not say where it ran is listed
    /// in every window and marked as such, since it can have run there.
    var listedHistory: HistoryDatabase? {
        let driver = session?.config.driver ?? openProfile?.driver
        guard StatementDatabase.canChange(on: driver) else { return shownDatabase }
        return shownDatabaseName.map { HistoryDatabase($0, includesUnknown: true) }
    }

    /// The statements that ran where the tables on screen are, for what is
    /// worked out from them.
    var shownDatabase: HistoryDatabase? { shownDatabaseName.map { historyDatabase($0) } }

    /// The statements for the stored schema and for plans, which are those of
    /// the database that the session opened in.
    var workloadDatabase: HistoryDatabase? {
        guard session?.capabilities.multipleDatabases == true else { return nil }
        return session?.openedIn.name.map { historyDatabase($0) }
    }

    /// Statements of an earlier version do not say where they ran. They count
    /// as the own database's, the only one there was a window for.
    /// Nothing moves a session without SQL to another database.
    private func historyDatabase(_ name: String) -> HistoryDatabase {
        let isOwn = databaseWorkspaceTarget == nil && (session == nil || name == session?.openedIn.name)
        return HistoryDatabase(name, includesUnknown: isOwn)
    }

    /// Texts without a database are the connection's own ones. One that names
    /// it was typed before the connection was changed to open that database.
    func isOfThisDatabase(_ text: EditorSessionRecord) -> Bool {
        if let databaseWorkspaceTarget { return text.databaseName == databaseWorkspaceTarget.database }
        return text.databaseName == nil || text.databaseName == openProfile?.ownDatabase
    }

    /// A finding is known by the names in it, which another database can have
    /// too.
    func feedbackID(of insightID: String) -> String {
        guard let databaseWorkspaceTarget else { return insightID }
        return "\(databaseWorkspaceTarget.database)/\(insightID)"
    }
}
