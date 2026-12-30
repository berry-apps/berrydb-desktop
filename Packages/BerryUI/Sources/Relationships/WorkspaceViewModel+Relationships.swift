import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What a person decides about relationships that no foreign key declares, the
/// same from every screen.
extension WorkspaceViewModel {
    /// What a screen needs to decide, to undo it, and to say in whose name.
    ///
    /// - Parameter target: whose names the decisions are kept with, asked for
    ///   each time.
    func decidingWork(_ target: @escaping @MainActor (WorkspaceViewModel) throws -> AnnotationTarget) -> FindingAnswerEditor.Work {
        var work = FindingAnswerEditor.Work()
        work.decide = { [weak self] choice in
            guard let self else { throw AnnotationScreenText.NotKept.connection }
            return try await self.decide(choice, target(self))
        }
        work.putBack = { [weak self] steps in
            guard let self, let staying = try await self.changeAnnotations(of: target(self), { try $0.putBack(steps).count }) else {
                throw AnnotationScreenText.NotKept.connection
            }
            return staying
        }
        work.author = { [weak self] in self?.shownAnnotationAuthor }
        work.changeAuthor = { [weak self] in self?.changeAnnotationAuthor() }
        return work
    }

    /// - Returns: how many decisions stay as another window made them, and what
    ///   undoes the rest.
    func decide(_ choice: RelationshipChoice, _ target: AnnotationTarget) async throws -> (staying: Int, steps: [SchemaAnnotations.Reversal]) {
        guard let open = await openAnnotations(target, exactly: false) else { throw AnnotationScreenText.NotKept.connection }
        let known = await knownSchema(of: target, engine: open.engine, collation: open.collation)?.snapshot
        let change = try await offMainActor { () throws -> Change? in
            let decisions = RelationshipDecisions(try open.names.all(), engine: open.engine, collation: open.collation)
            guard choice.isStill(in: decisions) else { return nil }
            let change = decisions.change(choice.decision, choice.subject, in: known)
            return Change(decisions: decisions, edits: change.edits, seen: change.seen)
        }
        guard let change else { return (1, []) }
        let saved = try await confirmAnnotations(change.edits, seen: change.seen, target)
        return (change.decisions.conflicts(saved.conflicts, about: choice.subject.target).count, saved.steps)
    }

    private struct Change: Sendable {
        let decisions: RelationshipDecisions
        let edits: [SchemaAnnotations.Edit]
        let seen: [SchemaAnnotation.Place: AnnotationFacts]
    }

    /// - Parameter catalog: the database of the diagram, nil for the one that
    ///   the connection was opened in.
    func relationships(onDiagramOf catalog: String?) -> DiagramRelationships? {
        guard let session, SchemaSnapshot.Engine(driver: session.config.driver, version: "") != nil else { return nil }
        let id = session.id, own = databaseKey(session.openedIn.name), isOwn = databaseKey(catalog).map { $0 == own } ?? true
        // The connection can be another one by the time somebody decides.
        let current: @MainActor (WorkspaceViewModel) throws -> AnnotationTarget = { workspace in
            guard let now = workspace.session, now.id == id,
                  let target = workspace.annotationTarget(in: catalog ?? now.openedIn.name) else { throw AnnotationScreenText.NotKept.connection }
            return target
        }
        return DiagramRelationships(
            editor: FindingAnswerEditor(work: decidingWork(current)),
            // A statement and a reading run in the database that is open.
            rows: isOwn ? newRelationshipRows() : RelationshipRowsModel(),
            revision: { [weak self] in self?.annotationsRevision ?? 0 },
            read: { [weak self] withTables in
                guard let self, let target = try? current(self) else { return nil }
                let known = try await self.decisions(target, withTables: withTables)
                if isOwn, let schema = known?.schema {
                    // A check of the schema can have ended meanwhile.
                    let isOld = self.schemaStatus.checkedAt.map { $0 > schema.readAt } == true
                    await self.showKeptChecks(in: isOld ? nil : schema, of: target.session)
                }
                return known
            },
            readRows: { place, schema in
                guard isOwn else { return nil }
                return try? await offMainActor { place.rows(in: schema) }
            }
        )
    }

    /// - Throws: when they cannot be read, so that nothing says that there are
    ///   none.
    private func decisions(_ target: AnnotationTarget, withTables: Bool) async throws -> DiagramDecisions? {
        // As in Insights, which does not wait for the server either.
        guard let open = await openAnnotations(target, exactly: false, readsCollation: false) else { return nil }
        let decisions = try await offMainActor {
            RelationshipDecisions(try open.names.all(), engine: open.engine, collation: open.collation)
        }
        let isNeeded = withTables || !decisions.isEmpty
        let schema = isNeeded ? await knownSchema(of: target, engine: open.engine, collation: open.collation)?.snapshot : nil
        return DiagramDecisions(decisions: decisions, schema: schema, engine: open.engine)
    }

    // MARK: The rows

    /// For Insights, or for a diagram of the database that the connection was
    /// opened in.
    func newRelationshipRows() -> RelationshipRowsModel {
        let rows = RelationshipRowsModel(
            known: relationshipChecks,
            canRead: { [weak self] in
                guard let driver = self?.session?.config.driver else { return false }
                return WorkspaceViewModel.canRead(driver)
            },
            newReading: { [weak self] in self?.newCheck($0, $1) }, dialect: { [weak self] in self?.session?.dialect }
        )
        rows.openStatement = { [weak self, weak rows] statement in
            guard let self, let rows else { return }
            // The diagram can have a window of its own by now.
            let tab = self.tabs.first { tab in
                if case .diagram(let state) = tab { state.relationships?.rows === rows } else { false }
            }
            self.open(from: tab?.id ?? "") { self.openServerStatement(statement) }
        }
        return rows
    }

    /// The same for Insights, whose list waits for a check that is open in it.
    func newInsightsRows() -> RelationshipRowsModel {
        let rows = newRelationshipRows()
        rows.onClose = { [weak self] in
            // Whoever closes it is at its row.
            self?.findingsModel.hasScrolled = false
            if self?.hasLateCount == true { self?.takeRowsCounted() }
        }
        return rows
    }

    /// What reads the rows of a relationship. Nil where they cannot be read.
    private func newCheck(_ asked: TableReading, _ marks: RelationshipCheck.Marks?) -> ReadingModel? {
        guard let session, Self.canRead(session.config.driver) else { return nil }
        let table = TableRef(database: asked.table.database, name: asked.table.name, catalog: checkedDatabase(of: session))
        let reading = TableReading(table: table, measures: asked.measures)
        var work = readingWork(for: reading, marks)
        if let keep = work.keep {
            work.keep = { [weak self] result, columns in
                let isKept = await keep(result, columns)
                if isKept { self?.noteForOtherWindows() }
                return isKept
            }
        }
        return ReadingModel(reading, work: work)
    }

    /// The database whose tables are checked, as in `TableRef.catalog`. After a
    /// `USE` the tables of these names are others, and their numbers would be
    /// kept for the wrong database. Nil on a connection that has no `USE`, and
    /// where the names carry the database.
    private func checkedDatabase(of session: Session) -> String? {
        session.connection is any DatabaseSwitching ? databaseKey(session.openedIn.name) : nil
    }

    /// Shows what was counted before, in this window or in another one. The
    /// numbers are in the store, and the server is asked nothing.
    ///
    /// - Parameter schema: what the screen shows. Until the schema was read
    ///   after connecting, that has only the names of the tables, and what was
    ///   stored before tells more. It can be of another server that the
    ///   connection led to, so until then a change can be said that is none.
    func showKeptChecks(in schema: SchemaSnapshot? = nil, of session: Session) async {
        guard self.session?.id == session.id, let store, let counted = measurements(in: checkedDatabase(of: session)) else { return }
        let checks = relationshipChecks, connection = checks.connection, turn = checks.ask()
        let profileID = schemaProfileID, driver = session.config.driver
        // Nothing else reads a production database, so what is stored of it is
        // older.
        let once = isSchemaReadOff ? productionCheck.checked(of: session.id)?.snapshot : nil
        let described: @Sendable () throws -> SchemaSnapshot = {
            if let schema, schema.objects.contains(where: { $0.definition != nil }) { return schema }
            do {
                guard let profileID else { throw RecordedSchemaReader.Refusal.nothingRecorded }
                return try RecordedSchemaReader(store: store).latest(profileID: profileID, driver: driver)
            } catch let refusal as RecordedSchemaReader.Refusal {
                guard let schema else { throw refusal }
                return schema
            }
        }
        let found = try? await offMainActor { () throws -> [KeptRelationship] in
            let read = try once.map { try counted.relationships(in: $0) } ?? [], known = Set(read.map(\.subject))
            // Not every schema has to be chosen for that reading.
            return try read + counted.relationships(in: described()).filter { !known.contains($0.subject) }
        }
        if let found, checks.connection == connection { checks.take(found, askedAs: turn) }
    }

    /// Finds out again what has changed since the numbers were read, after the
    /// stored schema became another one. A diagram asks only with a decision.
    func compareKeptChecks() async {
        guard let session, !relationshipChecks.all.isEmpty else { return }
        await showKeptChecks(of: session)
    }

    /// The findings of this window. A check ends when a person closes its row,
    /// and before it reads also when the row leaves the list. One that a search
    /// or a filter hides goes on, and is there again with its row.
    func newFindingsModel() -> FindingsModel {
        let model = FindingsModel(answers: FindingAnswerEditor(work: findingAnswerWork))
        model.onArrange = { [weak self, weak model] in
            guard let self, let model else { return }
            let reading = self.relationshipRows.open?.reading, hasBegun = reading?.isRunning == true || reading?.result != nil
            self.relationshipRows.close { model.openRow(of: $0.place, in: $0.row) != nil || hasBegun && model.holdsRow(of: $0.place, in: $0.row) }
        }
        model.canReadRows = { [weak self] in self?.relationshipRows.canRead() == true }
        return model
    }

    /// What can be asked about a relationship that Insights shows, which is of
    /// the schema that was checked.
    func rows(of place: RelationshipPlace) async -> RelationshipRows? {
        guard let session else { return nil }
        var schema = (isSchemaReadOff ? productionCheck.checked(of: session.id) : findingChecks?.whole)?.snapshot
        if schema == nil, let target = try? answerTarget(), let open = await openAnnotations(target, exactly: false, readsCollation: false) {
            schema = await knownSchema(of: target, engine: open.engine, collation: open.collation)?.snapshot
        }
        guard let schema else { return nil }
        return try? await offMainActor { place.rows(in: schema) }
    }
}
