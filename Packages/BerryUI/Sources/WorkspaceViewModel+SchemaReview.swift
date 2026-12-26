import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// What the review of `statements` says beyond them. The server is asked
    /// on the connection for plans, the rest is in the store.
    func schemaReviewDetails(of statements: [PlannedStatement], on session: Session) -> SchemaReviewDetails {
        let router = planRouter
        let sources = SchemaReviewDetails.Sources(
            version: { await router.serverVersion(of: session) },
            facts: { tables, server in await router.schemaFacts(of: tables, on: session, server: server) },
            reach: { [weak self] changed in await self?.schemaReach(of: changed, on: session) ?? SchemaReach() },
            check: { requirement, rows in await router.check(requirement, rows: rows, on: session) },
            open: { [weak self] query in self?.newEditorTab(text: query) }
        )
        return SchemaReviewDetails(statements: statements, driver: session.config.driver, dialect: session.dialect, sources: sources)
    }

    /// Reads the store away from the main thread.
    private func schemaReach(of changed: [ChangedName], on session: Session) async -> SchemaReach {
        guard let store, let profileID = session.profileID else { return SchemaReach() }
        let schemaID = schemaProfileID, database = shownDatabase
        // Who turned the log off does not expect older entries to be used.
        let isLogged = profiles.first { $0.id == profileID }?.historyEnabled == true
        let listed = objects
        let names = tableNames(of: session)
        let driver = session.config.driver
        return await Task.detached(priority: .userInitiated) {
            var rules: [(ref: TableRef, rules: TableRules)] = []
            for record in schemaID.flatMap({ try? store.schemaRules(profileID: $0) }) ?? [] {
                guard let read = TableRules(json: record.rules) else { continue }
                rules.append((TableRef(database: record.database, name: record.name), read))
            }
            var statements: [String]?
            if isLogged, let entries = try? store.history(for: .profile(profileID), in: database, limit: DiagramText.checkedQueries) {
                statements = entries.filter { $0.status == "success" }.map(\.sql)
            }
            return SchemaReach(of: changed, objects: listed, rules: rules, statements: statements, names: names, driver: driver)
        }.value
    }
}
