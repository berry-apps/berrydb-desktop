import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Asks the person about names and descriptions.
struct AnnotationQuestions {
    /// The name to confirm with, given one to begin with and whether another
    /// one is changed. Empty for none, nil to leave it as it is.
    var author: @MainActor (String, Bool) -> String? = AnnotationAlerts.askAuthor
    /// What goes into the file with the texts. Nil to stop.
    var export: @MainActor (AnnotationExport) -> AnnotationExport.Answer? = AnnotationAlerts.askExport
    var choosePlace: @MainActor (String) async -> URL? = SchemaFilePanel.choosePlace
    var chooseFile: @MainActor () async -> URL? = { await SchemaFilePanel.chooseFile(L("Choose a file of names that BerryDB saved.")) }
    /// What came of an export, and what is to be known about it.
    var tell: @MainActor (String, String) -> Void = AnnotationAlerts.tell
    /// Where the name of the person is kept.
    var defaults = UserDefaults.standard
}

/// What a person decides about before texts go into a file.
struct AnnotationExport: Equatable {
    /// Who confirmed the texts.
    var people: [String] = []
    /// How many entries have a screen and hold values from rows.
    var withRowValues = 0
    /// How many entries this version cannot show, see
    /// `SchemaAnnotation.isShown(by:)`.
    var notShown = 0
    /// Whether the connection is deleted next, with all that is not in the
    /// file.
    var isBeforeDeletion = false
    /// Where one question follows another, each about another database.
    var database: String?

    struct Answer {
        var withAuthors = false
        var withRowValues = false
        var withNotShown = false
    }
}

/// What another database of the connection has for the tables of this one.
struct FormerAnnotations: Sendable {
    let sessionID: UUID
    let database: String
    let annotations: [SchemaAnnotation]
}

/// Which names a window means, noted before anything is waited for: the
/// connection can be closed until then.
struct AnnotationTarget {
    let store: BerryStore
    let profile: ConnectionProfile
    let session: Session
    /// The connection as it was opened, unlike `profile`, which is the saved
    /// one with the name it has now.
    let opened: ConnectionProfile?
    /// The database, nil where the names of the objects carry it.
    let catalog: String?

    /// The connection, and the database where it can have several.
    var name: String { [profile.name, catalog ?? ""].filter { !$0.isEmpty }.joined(separator: " · ") }
}

/// The names and descriptions of the open database.
extension WorkspaceViewModel {
    /// To read the names off the main actor. Nil without a saved connection.
    /// Write with `changeAnnotations`: no window would show a change that is
    /// made here.
    ///
    /// - Parameter database: as in `TableRef.catalog`; nil for the one that is
    ///   open now, which after a `USE` is not the one that the connection
    ///   opened and that a stored schema is of.
    public func annotations(in database: String? = nil) async throws -> SchemaAnnotations? {
        guard let target = annotationTarget(in: database) else { return nil }
        return await openAnnotations(target)?.names
    }

    /// Runs `change` off the main actor on the names of the database, and then
    /// lets every window read them again: `annotationsRevision` has grown when
    /// this returns or throws. Nil without a saved connection, and then
    /// `change` was not run. It throws what `change` throws, such as
    /// `SchemaAnnotations.Refusal` and an error of the store.
    ///
    /// Everything that `change` calls is saved at once or not at all, but two
    /// calls in it are two steps. What it returns of a place that was changed
    /// meanwhile, as `confirm` does, is up to the caller.
    ///
    /// - Parameter database: as for `annotations(in:)`.
    public func changeAnnotations<T: Sendable>(
        in database: String? = nil, _ change: @escaping @Sendable (SchemaAnnotations) throws -> T
    ) async throws -> T? {
        guard let target = annotationTarget(in: database) else { return nil }
        // Whoever calls this can take a file over in it.
        return try await changeAnnotations(of: target, exactly: true, change)
    }

    /// - Parameter exactly: as in `openAnnotations`.
    func changeAnnotations<T: Sendable>(
        of target: AnnotationTarget, exactly: Bool = false, _ change: @escaping @Sendable (SchemaAnnotations) throws -> T
    ) async throws -> T? {
        guard let names = await openAnnotations(target, exactly: exactly)?.names else { return nil }
        try Task.checkCancellation()
        // Also after an error: an earlier step can have been saved.
        defer { noteAnnotationsChanged() }
        return try await offMainActor {
            try Task.checkCancellation()
            return try change(names)
        }
    }

    /// - Parameter database: as in `TableRef.catalog`; nil for the one that is
    ///   open.
    func annotationTarget(in database: String?) -> AnnotationTarget? {
        // Not `schemaProfileID`: the names of another database are kept beside
        // those of the connection's own one.
        guard let store, let session, let profile = profiles.first(where: { $0.id == activeProfileID }) else { return nil }
        let catalog = databaseKey(database ?? shownDatabaseName)
        // Without its name, the texts would be mixed with those of the other
        // databases of the server.
        let isKept = catalog != nil || !session.capabilities.multipleDatabases || databaseKey("") == nil
        return isKept ? AnnotationTarget(store: store, profile: profile, session: session, opened: openedProfile, catalog: catalog) : nil
    }

    /// The names with the engine whose rules they follow. Nil for an engine
    /// without a schema.
    ///
    /// - Parameter exactly: whether MariaDB has to be told from MySQL, for
    ///   which the server can have to be asked. They compare names alike, so
    ///   only a file needs it, and a table that gets another name: the two
    ///   rename different constraints with it.
    /// - Parameter readsCollation: whether SQL Server may be asked for the
    ///   collation. Without it, a known one counts.
    func openAnnotations(
        _ target: AnnotationTarget, exactly: Bool = true, readsCollation: Bool = true
    ) async -> (names: SchemaAnnotations, engine: SchemaSnapshot.Engine, collation: String?)? {
        let driver = target.session.config.driver
        let version = exactly && driver == .mysql ? await planRouter.serverVersion(of: target.session) : nil
        guard let engine = SchemaSnapshot.Engine(driver: driver, version: version ?? "") else { return nil }
        let collation = driver == .sqlserver ? await collation(for: target, reads: readsCollation) : nil
        let names = SchemaAnnotations(
            store: target.store, profileID: target.profile.id, catalog: target.catalog, engine: engine, collation: collation,
            opened: target.opened
        )
        return (names: names, engine: engine, collation: collation)
    }

    /// It says whether two names that differ in case are one. Without an
    /// answer they are two, and it is asked again the next time.
    private func collation(for target: AnnotationTarget, reads: Bool) async -> String? {
        let session = target.session, database = target.catalog
        let key = [session.id.uuidString, database ?? ""].joined(separator: " ")
        if let known = annotationCollations[key] { return known }
        guard reads else { return nil }
        let connections = objectConnections
        guard (try? await connections.canRead(session)) == true else { return nil }
        let facts = try? await connections.read(for: session, in: database) {
            try await ($0 as? any CatalogFactsReading)?.catalogFacts(scope: .schemas([]))
        }
        releaseObjectConnections()
        guard let collation = facts?.collation else { return nil }
        annotationCollations[key] = collation
        return collation
    }

    /// Every window on this store shows them, also one with the same
    /// connection.
    func noteAnnotationsChanged() {
        noteForOtherWindows()
        annotationsRevision += 1
    }

    /// The same for what this window shows already, such as the rows that it
    /// counted.
    func noteForOtherWindows() {
        for workspace in windowsOnTheStore where workspace !== self { workspace.annotationsRevision += 1 }
    }

    // MARK: Who confirms

    /// The name to write beside a confirmation, asked for once. Nil for a
    /// person who gave none.
    public func annotationAuthor() async -> String? {
        if let known = knownAnnotationAuthor { return known }
        return askAnnotationAuthor(NSFullUserName(), isChange: false)
    }

    /// The outer nil says that nobody was asked yet.
    var knownAnnotationAuthor: String?? {
        guard let stored = annotationQuestions.defaults.string(forKey: AppPreference.annotationAuthor) else { return nil }
        return .some(stored.isEmpty ? nil : stored)
    }

    /// The same for a view, which hears of a change.
    var shownAnnotationAuthor: String?? {
        _ = annotationsRevision
        return knownAnnotationAuthor
    }

    func changeAnnotationAuthor() {
        _ = askAnnotationAuthor(knownAnnotationAuthor.flatMap { $0 } ?? NSFullUserName(), isChange: true)
        annotationsRevision += 1
    }

    private func askAnnotationAuthor(_ proposed: String, isChange: Bool) -> String? {
        guard let answer = annotationQuestions.author(proposed, isChange) else { return knownAnnotationAuthor.flatMap { $0 } }
        let line = answer.components(separatedBy: .newlines).joined(separator: " ")
        let name = String(line.trimmingCharacters(in: .whitespaces).prefix(100))
        annotationQuestions.defaults.set(name, forKey: AppPreference.annotationAuthor)
        return name.isEmpty ? nil : name
    }

    // MARK: On the page of a table

    /// Nil for an object that is no table or view, and where none can be kept.
    func annotationEditor(for object: SchemaObject) -> AnnotationEditor? {
        guard object.kind.isRelational, let target = annotationTarget(in: object.catalog),
              let engine = SchemaSnapshot.Engine(driver: target.session.config.driver)
        else { return nil }
        let key = SchemaObjectKey(object)
        var work = AnnotationEditor.Work()
        work.read = { [weak self] in
            guard let self, let target = self.annotationTarget(in: object.catalog),
                  let open = await self.openAnnotations(target, exactly: false)
            else { return nil }
            await self.lookForFormerAnnotations(target, open.names)
            return try await offMainActor { try open.names.annotations(of: key) }
        }
        work.save = { [weak self] edits, seen in
            guard let self, let target = self.annotationTarget(in: object.catalog) else { throw AnnotationScreenText.NotKept.connection }
            return try await self.confirmAnnotations(edits, seen: seen, target).conflicts
        }
        work.revision = { [weak self] in self?.annotationsRevision ?? 0 }
        work.author = { [weak self] in self?.shownAnnotationAuthor }
        work.waits = { [weak self] in self?.namesWait(for: object) ?? false }
        work.changeAuthor = { [weak self] in self?.changeAnnotationAuthor() }
        work.offer = { [weak self] in
            guard let former = self?.formerAnnotations, former.sessionID == self?.session?.id else { return nil }
            return AnnotationEditor.Offer(database: former.database, count: former.annotations.count)
        }
        work.reviewOffer = { [weak self] in self?.reviewFormerAnnotations() }
        work.declineOffer = { [weak self] in self?.formerAnnotations = nil }
        work.hidesPlaceNotice = { [weak self] in self.map { $0.session != nil && $0.placeNoticeHiddenIn == $0.session?.id } ?? false }
        work.hidePlaceNotice = { [weak self] in self?.placeNoticeHiddenIn = self?.session?.id }
        work.move = { [weak self] item in self?.askWhere(item, belongsOn: object) }
        return AnnotationEditor(object, on: engine, work: work)
    }

    /// Asks for the name to confirm with, unless every text is removed. The
    /// steps undo what was saved, see `SchemaAnnotations.putBack`.
    func confirmAnnotations(
        _ edits: [SchemaAnnotations.Edit], seen: [SchemaAnnotation.Place: AnnotationFacts], _ target: AnnotationTarget
    ) async throws -> (conflicts: [AnnotationMerge.Conflict], steps: [SchemaAnnotations.Reversal]) {
        // Nobody stands behind a text that is removed.
        let author = edits.contains { !$0.value.isEmpty } ? await annotationAuthor() : nil
        let saved = try await changeAnnotations(of: target) { try $0.confirmReversibly(edits, by: author, seen: seen, at: Date()) }
        guard let saved else { throw AnnotationScreenText.NotKept.connection }
        return saved
    }

    // MARK: Around a change of the schema

    /// Asks about the texts on `pages` that are not saved, with the question
    /// that closing their tabs has. False when the person stopped it, or a
    /// text could not be saved. A text to discard is still there after it, as
    /// the change can be refused for another reason.
    func mayClose(_ pages: [WorkspaceTab]) async -> Bool {
        let typed = pages.filter { hasUnsavedChanges($0) }
        guard !typed.isEmpty else { return true }
        return await withCheckedContinuation { (answer: CheckedContinuation<Bool, Never>) in
            confirmingUnsavedWork(
                in: typed, before: .closingTabs, discardsTexts: false,
                then: { answer.resume(returning: true) }, otherwise: { answer.resume(returning: false) }
            )
        }
    }

    /// The pages of tables that close with `changes`: of a table that is
    /// removed, of one whose name another table gets, and of a renamed one in
    /// a window of its own. Other pages of a renamed table go on.
    func pages(endedBy changes: [SchemaChange], in database: String?) -> [WorkspaceTab] {
        var pages: [TableRef: WorkspaceTab] = [:]
        for tab in tabs {
            guard case .object(let state) = tab, state.object.kind == .table else { continue }
            pages[state.object.ref] = tab
        }
        var ending: [WorkspaceTab] = []
        for change in changes where !pages.isEmpty {
            let table = TableRef(database: change.table.database, name: change.table.name, catalog: database)
            switch change {
            case .dropTable, .createTable:
                if let page = pages.removeValue(forKey: table) { ending.append(page) }
            case .renameTable(_, let name):
                let new = TableRef(database: table.database, name: name, catalog: database)
                if let page = pages.removeValue(forKey: new) { ending.append(page) }
                guard let page = pages.removeValue(forKey: table) else { continue }
                if detachedTabIDs.contains(page.id) { ending.append(page) } else { pages[new] = page }
            default: break
            }
        }
        return ending
    }

    /// Lets the names, and the answers to findings, go along with what was
    /// renamed from here. With `undoable` the renames were made in a
    /// transaction of the person, whose ROLLBACK takes them back, so the names
    /// wait for its end.
    func followInAnnotations(_ changes: [SchemaChange], _ target: AnnotationTarget?, undoable: UncommittedRenames?) async {
        guard SchemaAnnotations.hasRenames(in: changes), let target else { return }
        guard let undoable else { return await follow(changes, target) }
        uncommittedChanges.append(UncommittedChange(session: target.session, names: target, kind: .renames(undoable)))
        // It can be over already, and then nothing else would ask.
        noteCommittedChanges()
    }

    /// A failure is said, and is none of the change, which the server has
    /// made.
    func follow(_ changes: [SchemaChange], _ target: AnnotationTarget) async {
        guard !changes.isEmpty else { return }
        do {
            // The places it returns have a suggestion now, for which the page
            // asks what it belongs to.
            _ = try await changeAnnotations(of: target, exactly: true) { try $0.follow(changes) }
        } catch {
            quickActionError = L("The table was changed, but its names and descriptions did not go along: \(error.localizedDescription)")
        }
    }

    // MARK: Names of the former database

    /// Looked up once for each session, in the window of the connection's own
    /// database: only that one can be another than before.
    private func lookForFormerAnnotations(_ target: AnnotationTarget, _ names: SchemaAnnotations) async {
        guard let database = target.catalog, schemaProfileID == target.profile.id, formerAnnotationsSession != target.session.id,
              // A statement can have led the connection to another one.
              databaseKey(target.session.openedIn.name) == database
        else { return }
        let keys = objects.filter(\.kind.isRelational).map { SchemaObjectKey($0) }
        // The list can still be on its way.
        guard !keys.isEmpty else { return }
        // Before the wait: every page that opens asks.
        formerAnnotationsSession = target.session.id
        guard let kept = try? await offMainActor({ try names.keptElsewhere(for: keys) }) else {
            // The next page asks again.
            if formerAnnotationsSession == target.session.id { formerAnnotationsSession = nil }
            return
        }
        guard session?.id == target.session.id, let most = kept.max(by: { $0.annotations.count < $1.annotations.count }) else { return }
        formerAnnotations = FormerAnnotations(sessionID: target.session.id, database: most.catalog, annotations: most.annotations)
    }

    private func reviewFormerAnnotations() {
        guard let former = formerAnnotations, let target = annotationTarget(in: nil) else { return }
        let model = annotationImport(of: L("the database “\(former.database)”"), otherSide: L("From the other database"), into: target) { [weak self] in
            guard let open = await self?.openAnnotations(target) else { throw AnnotationScreenText.NotKept.connection }
            return AnnotationFile.Contents(engine: open.engine, database: former.database, annotations: former.annotations)
        }
        model.onImported = { [weak self] in self?.formerAnnotations = nil }
        show(.importing(model))
    }

    // MARK: Files

    /// What the menu can do with names now. Nil without a connection that has
    /// any, and while a sheet about them is open.
    var annotationCommands: AnnotationCommands? {
        guard annotationSheet == nil, annotationTarget(in: nil) != nil, let driver = session?.config.driver, SchemaSnapshot.Engine(driver: driver) != nil else {
            return nil
        }
        return AnnotationCommands(
            export: { [weak self] in Task { await self?.exportAnnotations() } },
            importFile: { [weak self] in Task { await self?.importAnnotations() } },
            showUnattached: { [weak self] in self?.showUnattachedAnnotations() }
        )
    }

    func exportAnnotations() async {
        guard let target = annotationTarget(in: nil), let open = await openAnnotations(target) else { return }
        do {
            let all = try await offMainActor { try open.names.all() }
            guard !all.isEmpty else {
                quickActionError = L("This database has no names or descriptions yet. They are added on the page of a table.")
                return
            }
            _ = try await saveAnnotations(all, open.engine, of: target.profile, catalog: target.catalog)
        } catch {
            quickActionError = AnnotationScreenText.failure(error)
        }
    }

    /// Before a connection is deleted: one file for each database. False when
    /// one of them was not saved.
    func exportAllAnnotations(of profile: ConnectionProfile) async -> Bool {
        guard let store else { return false }
        do {
            let engine = try await offMainActor { () -> SchemaSnapshot.Engine? in
                guard let driver = profile.driver else { return nil }
                // Without a connection the last check tells MariaDB from MySQL.
                if driver == .mysql, let recorded = try? RecordedSchemaReader(store: store).latest(profileID: profile.id, driver: driver) {
                    return recorded.engine
                }
                return SchemaSnapshot.Engine(driver: driver)
            }
            // Without a driver there is no schema to have names for, and the
            // file says whose they are.
            guard let engine else {
                quickActionError = L("The names cannot be exported: this version does not know the kind of server.")
                return false
            }
            let catalogs = try await offMainActor { try store.annotatedCatalogs(profileID: profile.id) }
            for (catalog, _) in catalogs {
                let names = SchemaAnnotations(store: store, profileID: profile.id, catalog: catalog, engine: engine)
                let all = try await offMainActor { try names.all() }
                let isSaved = try await saveAnnotations(
                    all, engine, of: profile, catalog: catalog, isBeforeDeletion: true, isOneOfSeveral: catalogs.count > 1
                )
                guard isSaved else { return false }
            }
            return true
        } catch {
            quickActionError = AnnotationScreenText.failure(error)
            return false
        }
    }

    /// False when the person stopped it. Without a text to write there is no
    /// file, and the person is told why.
    private func saveAnnotations(
        _ annotations: [SchemaAnnotation], _ engine: SchemaSnapshot.Engine, of profile: ConnectionProfile, catalog: String?,
        isBeforeDeletion: Bool = false, isOneOfSeveral: Bool = false
    ) async throws -> Bool {
        let screens = annotationScreens
        let shown = annotations.filter { $0.isShown(by: screens) }
        let export = AnnotationExport(
            people: Set(annotations.compactMap(\.author)).sorted(),
            withRowValues: shown.count(where: { screens.fieldsWithRowValues.contains($0.field) }),
            notShown: annotations.count - shown.count, isBeforeDeletion: isBeforeDeletion, database: isOneOfSeveral ? catalog : nil
        )
        var answer = AnnotationExport.Answer()
        if !export.people.isEmpty || export.withRowValues > 0 || export.notShown > 0 {
            guard let given = annotationQuestions.export(export) else { return false }
            answer = given
        }
        let (withRowValues, withNotShown) = (answer.withRowValues, answer.withNotShown)
        let shared = annotations.filter { entry in
            guard entry.isShown(by: screens) else { return withNotShown }
            return withRowValues || !screens.fieldsWithRowValues.contains(entry.field)
        }
        let leftOut = [
            export.withRowValues > 0 && !withRowValues ? AnnotationScreenText.withRowValues(export.withRowValues) : nil,
            export.notShown > 0 && !withNotShown ? AnnotationScreenText.notShown(export.notShown) : nil,
        ].compactMap { $0 }
        let database = [export.database.map { AnnotationScreenText.database($0) }].compactMap { $0 }
        if shared.isEmpty, !leftOut.isEmpty {
            annotationQuestions.tell(L("Nothing was exported"), (database + leftOut).joined(separator: "\n\n"))
            return true
        }
        let name = SchemaFileSaver.fileName(of: profile, database: catalog, schema: nil, fileExtension: AnnotationFile.fileExtension)
        guard let place = await annotationQuestions.choosePlace(name) else { return false }
        let withAuthors = answer.withAuthors
        let file = try await offMainActor {
            let file = try AnnotationFile.data(of: shared, engine: engine, database: catalog, withAuthors: withAuthors)
            try file.data.write(to: place, options: .atomic)
            return (masked: file.masked, leftOut: file.leftOut)
        }
        let masked = file.masked > 0
            ? [L("Texts in which a password was replaced in the file: \(file.masked). They stay as they are in BerryDB.")] : []
        let notInFile = file.leftOut.count > 0 ? [AnnotationScreenText.notInFile(file.leftOut)] : []
        let remarks = masked + leftOut + notInFile
        if !remarks.isEmpty { annotationQuestions.tell(L("The names were exported"), (database + remarks).joined(separator: "\n\n")) }
        return true
    }

    func importAnnotations() async {
        guard annotationTarget(in: nil) != nil, let url = await annotationQuestions.chooseFile() else { return }
        // Of the database that is open after the wait. The sheet names it, and
        // the tables it looks in are of that one too.
        guard let target = annotationTarget(in: nil) else { return }
        show(.importing(annotationImport(of: L("the file “\(url.lastPathComponent)”"), otherSide: L("From the file"), into: target) {
            try await offMainActor { try AnnotationFile.contents(from: SchemaSideFile.read(url)) }
        }))
    }

    private func annotationImport(
        of source: String, otherSide: String, into target: AnnotationTarget,
        _ read: @escaping @MainActor () async throws -> AnnotationFile.Contents
    ) -> AnnotationImport {
        var work = AnnotationImport.Work()
        work.read = read
        work.merge = { [weak self] file in
            guard let self, let open = await self.openAnnotations(target) else { throw AnnotationScreenText.NotKept.connection }
            let known = await self.knownSchema(of: target, engine: open.engine, collation: open.collation)
            return try await offMainActor {
                let merge = try open.names.merge(file, in: known?.snapshot)
                let texts = merge.added + merge.updated + merge.conflicts.map(\.theirs)
                return (merge: merge, basis: known.map { $0.basis.looking(for: texts, in: $0.snapshot) })
            }
        }
        work.apply = { [weak self] merge in
            guard let saved = try await self?.changeAnnotations(of: target, { try $0.apply(merge) }) else {
                throw AnnotationScreenText.NotKept.connection
            }
            return saved
        }
        return AnnotationImport(
            source: source, otherSide: otherSide, destination: target.name, work: work, placing: annotationPlacing(in: target)
        )
    }

    // MARK: Names without a place

    /// Those of the open database, and those that its connection has for other
    /// databases, which no page shows.
    func showUnattachedAnnotations() {
        guard let target = annotationTarget(in: nil) else { return }
        show(.placing(annotationPlacing(in: target, listsOthers: true)))
    }

    /// One at a time for all windows of the connection: the sheet that is open
    /// can hold a text that is not saved.
    private func show(_ sheet: AnnotationSheet) {
        guard !bringsAnnotationSheetToFront() else { return quickActionError = CommentText.otherSheetIsOpen }
        annotationSheet = sheet
    }

    /// Asks what a text in doubt belongs to, with those of its place that are
    /// in doubt for the same reason. The others stay where they are.
    ///
    /// - Parameter object: what the page shows now, also when the entry has
    ///   its name in another case, or the window lists another database.
    private func askWhere(_ item: AnnotationEditor.Item, belongsOn object: SchemaObject) {
        guard let target = annotationTarget(in: object.catalog) else { return }
        let place = item.entry.place, column = item.spot.column, source = item.entry.source
        var work = placingWork(in: target, isGone: false)
        work.find = { [weak self] in
            guard let self, let open = await self.openAnnotations(target) else { throw AnnotationScreenText.NotKept.connection }
            return try await offMainActor {
                let texts = try open.names.all().filter { text in
                    text.place == place && text.state == .suggested && text.source == source && !text.field.isAnswer
                }
                return AnnotationPlacing.Found(rows: texts.isEmpty ? [] : [.init(place: place, texts: texts)], basis: nil)
            }
        }
        work.choices = { [weak self] _ in
            guard let self else { return [] }
            guard let column else { return try self.tables(for: place.object, in: target).filter { $0.object != SchemaObjectKey(object) } }
            return try await self.columns(of: object, besides: column)
        }
        show(.placing(AnnotationPlacing(work: work)))
    }

    private func annotationPlacing(in target: AnnotationTarget, listsOthers: Bool = false) -> AnnotationPlacing {
        var work = placingWork(in: target, isGone: true)
        work.find = { [weak self] in
            guard let self, let open = await self.openAnnotations(target) else { throw AnnotationScreenText.NotKept.connection }
            guard let known = await self.knownSchema(of: target, engine: open.engine, collation: open.collation) else { return nil }
            let screens = self.annotationScreens
            return try await offMainActor {
                let lost = try open.names.unattached(in: known.snapshot)
                let own = zip(lost, try open.names.texts(at: lost.map { $0.place })).map { found, texts in
                    AnnotationPlacing.Row(
                        place: found.place, texts: texts, target: found.candidate, because: found.reason.map(AnnotationScreenText.proposal)
                    )
                }
                let all = try open.names.all(), ofLaterKinds = all.count(where: { !$0.place.isOfKnownKind && !$0.isShown(by: screens) })
                let basis = known.basis.looking(for: all, in: known.snapshot)
                guard listsOthers else { return AnnotationPlacing.Found(rows: own, basis: basis, ofLaterKinds: ofLaterKinds) }
                let here = Set(known.snapshot.objects.map(\.key))
                let databases = try open.names.ofOtherDatabases(shownBy: screens)
                let others = databases.flatMap { other in
                    Dictionary(grouping: other.annotations, by: \.place.owner).map { object, texts -> AnnotationPlacing.Row in
                        let place = SchemaAnnotation.Place(object: object)
                        return AnnotationPlacing.Row(
                            place: place, in: other.catalog, texts: texts, target: here.contains(object) ? place : nil,
                            because: AnnotationScreenText.sameName
                        )
                    }
                    .sorted { $0.place.object.qualifiedName < $1.place.object.qualifiedName }
                }
                return AnnotationPlacing.Found(
                    rows: own + others, basis: basis, ofLaterKinds: databases.reduce(ofLaterKinds) { $0 + $1.ofLaterKinds }
                )
            }
        }
        work.choices = { [weak self] row in
            guard let self else { return [] }
            guard let column = row.place.column else {
                return try self.tables(for: row.place.object, in: target).filter { row.database != nil || $0 != row.place }
            }
            guard let object = self.objects.first(where: { SchemaObjectKey($0) == row.place.object }) else { return [] }
            return try await self.columns(of: object, besides: column)
        }
        return AnnotationPlacing(work: work)
    }

    /// What every list of texts does with them.
    ///
    /// - Parameter isGone: whether the table or column of a text is not there
    ///   any more, so that a move says which new name it has.
    private func placingWork(in target: AnnotationTarget, isGone: Bool) -> AnnotationPlacing.Work {
        var work = AnnotationPlacing.Work()
        work.move = { [weak self] row, new in
            let staying = try await self?.changeAnnotations(of: target, exactly: true) { names -> Int in
                guard let database = row.database else { return try names.move(row.place, to: new, only: row.texts, isRenamed: isGone) }
                return try names.take(row.texts, from: database, to: new)
            }
            guard let count = staying else { throw AnnotationScreenText.NotKept.connection }
            return count
        }
        work.delete = { [weak self] row in
            guard let staying = try await self?.changeAnnotations(of: target, { try $0.remove(row.texts, from: row.database) }) else {
                throw AnnotationScreenText.NotKept.connection
            }
            return staying
        }
        return work
    }

    /// Those of the same kind that the window lists.
    private func tables(for object: SchemaObjectKey, in target: AnnotationTarget) throws -> [SchemaAnnotation.Place] {
        guard lists(target) else { throw AnnotationScreenText.NotKept.tables }
        return objects.map { SchemaObjectKey($0) }.filter { $0.kind == object.kind }.map { SchemaAnnotation.Place(object: $0) }
    }

    private func columns(of object: SchemaObject, besides column: String) async throws -> [SchemaAnnotation.Place] {
        guard let reader = objectReader() else { throw AnnotationScreenText.NotKept.connection }
        defer { releaseObjectConnections() }
        return try await reader.detail(object.ref, .apart).columns.filter { !$0.name.isEmpty && $0.name != column }
            .map { SchemaAnnotation.Place(object: SchemaObjectKey(object), column: $0.name) }
    }

    /// Whether the list of the window is that of the database of `target`.
    private func lists(_ target: AnnotationTarget) -> Bool {
        session?.id == target.session.id && databaseKey(shownDatabaseName) == target.catalog
    }

    /// The schema to look names up in. The recorded one counts only when it
    /// is of now: a name that it does not have could otherwise be one that was
    /// given since.
    func knownSchema(
        of target: AnnotationTarget, engine: SchemaSnapshot.Engine, collation: String?
    ) async -> (snapshot: SchemaSnapshot, basis: AnnotationBasis)? {
        let (store, profile, driver) = (target.store, target.profile, target.session.config.driver)
        let keys = objects.filter(\.kind.isRelational).map { SchemaObjectKey($0) }
        guard !keys.isEmpty, lists(target) else { return nil }
        var recorded: SchemaSnapshot?
        if schemaProfileID == profile.id, databaseKey(target.session.openedIn.name) == target.catalog {
            recorded = try? await offMainActor { try RecordedSchemaReader(store: store).latest(profileID: profile.id, driver: driver) }
        }
        let checked = recorded.flatMap { isCheckOfNow($0.readAt) ? $0 : nil }
        let snapshot = Self.schema(of: keys, checked: checked, engine: engine, collation: collation)
        let basis: AnnotationBasis = if let checked { .recorded(checked.readAt) } else { .tables(recorded: recorded?.readAt) }
        return (snapshot: snapshot, basis: basis)
    }

    /// The tables that the window lists, each with the columns that the check
    /// has for it. The check leaves some of them out, such as the partitions
    /// of PostgreSQL, and has others that are not listed, such as those of the
    /// other schemas of SQL Server.
    nonisolated static func schema(
        of listed: [SchemaObjectKey], checked: SchemaSnapshot?, engine: SchemaSnapshot.Engine, collation: String?
    ) -> SchemaSnapshot {
        let read = Dictionary((checked?.objects ?? []).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let schemas = Set(listed.compactMap(\.database)).sorted()
        let facts = checked == nil ? CatalogFacts(database: nil, collation: collation, seesEverything: false) : checked?.facts
        var snapshot = SchemaSnapshot(
            engine: checked?.engine ?? engine, version: checked?.version ?? "", readAt: checked?.readAt ?? Date(), schemas: schemas,
            objects: listed.map { read[$0] ?? SchemaSnapshot.Object(key: $0, definition: nil, rules: nil) }, facts: facts
        )
        // The list says nothing about a schema it has no table of.
        if !schemas.isEmpty { snapshot.limitedTo = schemas }
        return snapshot
    }
}
