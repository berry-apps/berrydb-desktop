import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// What the review of `statements` says beyond them. The server is asked
    /// on the connection for plans, the rest is in the store.
    func schemaReviewDetails(of statements: [PlannedStatement], on session: Session) -> SchemaReviewDetails {
        let router = planRouter, driver = session.config.driver
        let sources = SchemaReviewDetails.Sources(
            version: { await router.serverVersion(of: session) },
            facts: { tables, server in await router.schemaFacts(of: tables, on: session, server: server) },
            reach: { [weak self] changed in await self?.schemaReach(of: changed, on: session) ?? SchemaReach() },
            check: { requirement, rows in await router.check(requirement, rows: rows, on: session) },
            open: { [weak self] query in self?.newEditorTab(text: query) },
            routines: { [weak self] changed, reach in
                await self?.routineReach(of: statements, changing: changed, views: reach.views, on: driver)
            }
        )
        return SchemaReviewDetails(statements: statements, driver: driver, dialect: session.dialect, sources: sources)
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

    /// What is stored of the functions, procedures and triggers, or was read
    /// once of a production database. Nothing is asked of the server. Nil when
    /// they are known for none of the changed tables.
    private func routineReach(
        of statements: [PlannedStatement], changing changed: [ChangedName], views: [TableRef], on driver: DriverID
    ) async -> RoutineReach? {
        var found: [(table: TableRef, use: RoutineCatalog.TableUse)] = [], unchecked: [TableRef] = []
        let tables = changed.map(\.table).reduce(into: [TableRef]()) { if !$0.contains($1) { $0.append($1) } }
        let listed = listedTables(tables)
        for table in tables {
            if let object = listed[table], case .read(let use)? = await routinesUsing(object) {
                found.append((table, use))
            } else {
                unchecked.append(table)
            }
        }
        guard !found.isEmpty else { return nil }
        let uses = found, others = unchecked, once = isSchemaReadOff ? session.flatMap { productionRoutines.catalog(of: $0.id) } : nil
        let store = self.store, profileID = schemaProfileID
        return try? await offMainActor { () -> RoutineReach in
            var users = uses.flatMap { RoutineReach.User.all(in: $0.use, of: $0.table) }
            let wanted = Set(users.filter { $0.needsText(for: changed, on: driver) }.flatMap { $0.sources(on: driver) })
            var texts: [RoutineID: String] = [:]
            if let once {
                for routine in once.routines where wanted.contains(routine.id) { texts[routine.id] = routine.text?.text }
            } else if let store, let profileID {
                texts = try RoutineReader(store: store).texts(profileID: profileID, of: wanted)
            }
            for place in users.indices { users[place].texts = users[place].sources(on: driver).compactMap { texts[$0] } }
            var reach = RoutineReach(
                of: statements, users: users, canBeMissing: uses.flatMap(\.use.canBeMissing), searched: uses.map(\.use.searched).max() ?? 0,
                listGaps: uses.first?.use.listGaps ?? [], views: views, driver: driver
            )
            reach.readAt = uses.map(\.use.readAt).min()
            reach.uncheckedTables = others
            return reach
        }
    }

    /// Goes through the list once: the changes of a diagram can be of hundreds
    /// of tables.
    private func listedTables(_ tables: [TableRef]) -> [TableRef: SchemaObject] {
        let keys = tables.map { (SchemaObjectKey(database: $0.database, name: $0.name, kind: "table"), $0) }
        let wanted = Dictionary(keys, uniquingKeysWith: { first, _ in first })
        var listed: [TableRef: SchemaObject] = [:]
        for object in objects {
            guard let table = wanted[SchemaObjectKey(object)], listed[table] == nil, isOfProfileDatabase(object) else { continue }
            listed[table] = object
        }
        return listed
    }
}

extension RoutineReach.User {
    /// Those in all lists of `use`, each once.
    static func all(in use: RoutineCatalog.TableUse, of table: TableRef) -> [Self] {
        var users: [Self] = [], places: [RoutineID: Int] = [:]
        func add(_ routine: RoutineInfo, through view: TableRef? = nil) {
            let place = places[routine.id] ?? users.count
            if place == users.count {
                places[routine.id] = place
                users.append(Self(
                    id: routine.id, uses: routine.uses, isDisabled: routine.entry.facts.isDisabled == true, isReadInFull: routine.isReadInFull
                ))
            }
            if let view { users[place].views.append(View(view: view, table: table)) }
        }
        for routine in use.writes + use.reads + use.uses + use.named + use.triggers { add(routine) }
        for (view, routines) in use.through {
            for routine in routines { add(routine, through: view) }
        }
        return users
    }
}
