import AppKit
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// The page of the table `orders` with names in a store of its own. The server
/// answers from memory.
@MainActor
final class NamedOrders {
    typealias Spot = AnnotationEditor.Spot

    let object = ObjectSamples.object()
    let server = ObjectServer()
    let store: BerryStore
    let names: SchemaAnnotations
    private let profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example.com", database: "shop")
    var offer: AnnotationEditor.Offer?
    /// What an import gets instead of an answer of the store.
    var storeFailure: (any Error)?
    /// Later with each text, as it is for a person. The store takes one with
    /// the same words and time for one that was only moved.
    private var lastSaved = ObjectSamples.day
    /// An editor knows its page only as long as somebody holds that.
    private var pages: [ObjectTabState] = []

    init() throws {
        store = try BerryStore(path: ":memory:")
        try store.save(profile)
        names = SchemaAnnotations(store: store, profileID: profile.id, catalog: "shop", engine: .postgres)
        server.change { $0.rules?.comment = $0.stats.comment }
    }

    /// The page once everything on it is read.
    func page() async -> ObjectTabState {
        let names = names, key = SchemaObjectKey(object)
        var work = AnnotationEditor.Work()
        work.read = { try names.annotations(of: key) }
        work.save = { [weak self] edits, seen in
            self?.lastSaved += 1
            return try names.confirm(edits, by: "An", seen: seen, at: self?.lastSaved ?? ObjectSamples.day)
        }
        work.author = { .some("An") }
        work.offer = { [weak self] in self?.offer }
        let state = ObjectTabState(
            object, at: .overview, driver: .postgres, database: "shop", reader: server.reader,
            names: AnnotationEditor(object, on: .postgres, work: work), pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        await state.waitUntilRead()
        await state.names?.load()
        state.wantsFocus = false
        pages.append(state)
        return state
    }

    static func type(_ text: String, at spot: Spot, in editor: AnnotationEditor) async {
        editor.edit(spot)
        editor.draft?.text = text
        editor.save()
        await editor.saving?.value
    }

    /// As another window writes it.
    func write(_ value: String, over former: String?, at spot: Spot) throws {
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(object), column: spot.column)
        let edit = SchemaAnnotations.Edit(place: place, field: spot.field, value: value, former: former)
        #expect(try names.confirm([edit], by: "Binh", seen: [:], at: ObjectSamples.day).isEmpty)
    }

    func setComment(_ text: String, of column: String) {
        var own = TableRules.Column(name: column)
        own.comment = text
        server.change { $0.rules?.columns = [own] }
    }

    /// Another column got the name of `column`, which was dropped before.
    func giveAway(_ column: String) throws {
        _ = try names.follow([.renameColumn(TableRef(database: object.database, name: object.name), from: "former", to: column)])
    }

    /// The connection leads to another server from now on.
    func moveConnection() throws {
        var profile = profile
        profile.host = "db2.example.com"
        try store.save(profile)
    }
}

/// What a person answers, and what was asked.
@MainActor
final class AnnotationAnswers {
    /// Nil leaves the name as it is.
    var author: String? = "An"
    /// Nil stops the export.
    var withAuthors: Bool? = true
    var withRowValues = false
    var withNotShown = false
    var place: URL?
    var file: URL?
    private(set) var proposedAuthors: [String] = []
    private(set) var exports: [AnnotationExport] = []
    var people: [[String]] { exports.map(\.people) }
    private(set) var told: [String] = []
    var onChoosingPlace: () -> Void = {}
    private let suite = "berry-tests-\(UUID().uuidString)"

    func use(in workspace: WorkspaceViewModel) throws {
        var questions = AnnotationQuestions()
        questions.author = { proposed, _ in self.proposedAuthors.append(proposed); return self.author }
        questions.export = { export in
            self.exports.append(export)
            return self.withAuthors.map {
                AnnotationExport.Answer(withAuthors: $0, withRowValues: self.withRowValues, withNotShown: self.withNotShown)
            }
        }
        questions.choosePlace = { _ in self.onChoosingPlace(); return self.place }
        questions.chooseFile = { self.file }
        questions.tell = { self.told.append([$0, $1].joined(separator: ": ")) }
        questions.defaults = try #require(UserDefaults(suiteName: suite))
        workspace.annotationQuestions = questions
    }

    func forget() { UserDefaults().removePersistentDomain(forName: suite) }
}

extension AnnotationEditor {
    fileprivate var hasNone: Bool { found?.isEmpty != false }
}

/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Names and descriptions on the screen", .serialized)
struct AnnotationScreenTests {
    private typealias Spot = AnnotationEditor.Spot

    private static let title = Spot(column: nil, field: .displayName)
    private static let status = Spot(column: "status", field: .description)

    // MARK: On the page

    @Test func aPageWithoutNamesAsksForNothingMore() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        #expect(editor.isAvailable && editor.hasNone && !editor.isNaming)
        #expect(editor.entries(of: nil).isEmpty && editor.changes(of: "status").isEmpty)
        #expect(orders.server.asked == [.detail, .keys, .stats, .rules])
    }

    @Test func editingANameConfirmsIt() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("  Purchases ", at: Self.title, in: editor)
        let entry = try #require(editor.entry(Self.title))
        #expect(entry.value == "Purchases" && entry.state == .confirmed && entry.source == .person && entry.author == "An")
        #expect(entry.seen?.primaryKey == ["id"])
        #expect(editor.draft == nil && editor.standing(of: entry, at: nil) == .confirmed)

        // Escape leaves it, and an empty text removes it.
        editor.edit(Self.title)
        editor.draft?.text = "Other"
        #expect(editor.hasUnsavedText)
        editor.drop()
        #expect(editor.entry(Self.title)?.value == "Purchases")
        await NamedOrders.type("", at: Self.title, in: editor)
        #expect(editor.hasNone)
    }

    /// A new list of the schema reads the page again at any time.
    @Test func aReadingLeavesTheTextThatIsTyped() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        editor.edit(Self.status)
        editor.draft?.text = "How far"
        orders.server.change { $0.history = ObjectSamples.history(until: ObjectSamples.day) }
        page.schemaWasListed(.listed)
        page.readIfNeeded()
        await page.waitUntilRead()
        #expect(page.history != nil && editor.draft?.spot == Self.status && editor.draft?.text == "How far")
    }

    @Test func aRefusedTextStaysToBeCorrected() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type(String(repeating: "a", count: 201), at: Self.title, in: editor)
        #expect(editor.savingFailure == AnnotationScreenText.failure(SchemaAnnotations.Refusal.tooLong(limit: 200)))
        #expect(editor.draft?.text.count == 201 && editor.hasNone)
        editor.draft?.text = "Orders"
        #expect(editor.savingFailure == nil)
    }

    @Test func aTextOfAnotherWindowIsNotOverwritten() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("Purchases", at: Self.title, in: editor)
        editor.edit(Self.title)
        editor.draft?.text = "Sales"
        try orders.write("Bills", over: "Purchases", at: Self.title)
        editor.save()
        await editor.saving?.value
        #expect(editor.conflict?.mine?.value == "Bills" && editor.draft?.text == "Sales")
        #expect(editor.entry(Self.title)?.value == "Bills")
        editor.replaceOther()
        await editor.saving?.value
        #expect(editor.entry(Self.title)?.value == "Sales" && editor.conflict == nil && editor.draft == nil)

        editor.edit(Self.title)
        editor.draft?.text = "Orders"
        try orders.write("", over: "Sales", at: Self.title)
        editor.save()
        await editor.saving?.value
        #expect(editor.conflict != nil && editor.conflict?.mine == nil)
        editor.takeOther()
        #expect(editor.hasNone && editor.draft == nil && editor.setAside.map(\.text) == ["Orders"])
        await NamedOrders.type("Receipts", at: Self.title, in: editor)
        #expect(editor.entry(Self.title)?.value == "Receipts" && editor.setAside.isEmpty)
    }

    /// Taking the text of another window is no loss of what was typed.
    @Test func whatWasTypedCanBeBroughtBack() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("Open or sent", at: Self.status, in: editor)
        editor.edit(Self.status)
        editor.draft?.text = "How far"
        try orders.write("Open, paid or sent", over: "Open or sent", at: Self.status)
        editor.save()
        await editor.saving?.value
        editor.takeOther()
        #expect(editor.draft == nil && !editor.hasUnsavedText)
        editor.followColumns { $0 == "status" ? "state" : $0 }
        let typed = try #require(editor.setAside.first)
        #expect(typed.spot == Spot(column: "state", field: .description) && editor.strayColumn(of: typed.spot) == "state")
        editor.followColumns { $0 == "state" ? "status" : $0 }
        let back = try #require(editor.setAside.first)

        // Not over a text that is typed elsewhere.
        editor.edit(Self.title)
        editor.draft?.text = "Purchases"
        editor.bringBack(back)
        #expect(editor.draft?.spot == Self.title && editor.setAside == [back])
        editor.drop()
        editor.bringBack(back)
        #expect(editor.draft?.spot == Self.status && editor.draft?.text == "How far" && editor.setAside.isEmpty)
        // The person has seen the other text, so this is no conflict again.
        editor.save()
        await editor.saving?.value
        #expect(editor.conflict == nil && editor.entry(Self.status)?.value == "How far")
    }

    @Test func tabGoesFromOneTextToTheNext() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        let columns = try #require(page.detail.value).columns.map(\.name)
        let lastColumn = try #require(columns.last)
        let last = Spot(column: lastColumn, field: .description)
        func goOn(with text: String? = nil) async {
            if let text { editor.draft?.text = text }
            editor.goOn()
            await editor.saving?.value
        }
        editor.toggleNaming()
        editor.edit(Self.title)
        await goOn(with: "Purchases")
        #expect(editor.entry(Self.title)?.value == "Purchases" && editor.draft?.spot == Spot(column: nil, field: .description))
        await goOn()
        #expect(editor.draft?.spot == Spot(column: columns.first, field: .displayName))
        editor.edit(last)
        await goOn(with: "The last one")
        #expect(editor.entry(last)?.value == "The last one" && editor.draft == nil)

        // Elsewhere only from text to text, and not past one that was refused.
        editor.toggleNaming()
        editor.edit(Self.title)
        await goOn(with: String(repeating: "a", count: 201))
        #expect(editor.draft?.spot == Self.title && editor.savingFailure != nil)
        await goOn(with: "Sales")
        #expect(editor.draft?.spot == last)
    }

    @Test func tabGoesOnWithoutTheColumns() async throws {
        let orders = try NamedOrders()
        orders.server.fail(.detail, with: DriverError.queryFailed(message: "permission denied", code: nil))
        let page = await orders.page(), editor = try #require(page.names)
        #expect(page.detail.value == nil)
        editor.toggleNaming()
        editor.edit(Self.title)
        editor.goOn()
        #expect(editor.draft?.spot == Spot(column: nil, field: .description))
    }

    @Test func aChangedTypeAsksWhetherTheTextIsStillRight() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        #expect(editor.changes(of: "status").isEmpty)
        orders.server.change {
            $0.detail = ObjectSamples.detail("orders", [ObjectSamples.column("id", "bigint", isKey: true), ObjectSamples.column("status", "integer")])
        }
        page.read()
        await page.waitUntilRead()
        #expect(editor.changes(of: "status") == [.type])
        let entry = try #require(editor.entry(Self.status)), type = try #require(entry.seen?.type)
        let words = editor.whatChanged(since: [entry], at: "status")
        #expect(words.contains(type) && words.contains("integer"))
        editor.confirmAgain("status")
        await editor.saving?.value
        #expect(editor.changes(of: "status").isEmpty && editor.entry(Self.status)?.value == "How far the order is")
    }

    @Test func aTextForADroppedColumnAsksWhatItBelongsTo() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        try orders.giveAway("status")
        await editor.load()
        let entry = try #require(editor.entry(Self.status))
        #expect(editor.standing(of: entry, at: "status") == .suggested && entry.source == .person)
        editor.confirm(editor.doubts(of: "status"))
        await editor.saving?.value
        #expect(editor.entry(Self.status)?.state == .confirmed && editor.entry(Self.status)?.seen != nil)
        #expect(editor.doubts(of: "status").isEmpty)
    }

    /// The name and the description of a column went the same way.
    @Test func aColumnInDoubtHasOneAnswer() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        let name = Spot(column: "status", field: .displayName)
        await NamedOrders.type("State", at: name, in: editor)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        try orders.giveAway("status")
        await editor.load()
        #expect(editor.doubts(of: "status").map(\.spot) == [name, Self.status] && editor.doubts(of: nil).isEmpty)
        editor.askToDelete(editor.doubts(of: "status"))
        #expect(editor.deleting.count == 2)
        editor.delete(editor.deleting)
        await editor.saving?.value
        #expect(editor.deleting.isEmpty && editor.hasNone)
    }

    @Test func commentOfTheDatabaseStaysBeside() async throws {
        let orders = try NamedOrders()
        orders.setComment("open, paid or sent", of: "status")
        let page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        #expect(page.comment(ofColumn: "status") == .text("open, paid or sent"))
        #expect(page.comment(ofColumn: "total") == .absent && page.whyNoComments == nil)
        #expect(editor.entry(Self.status)?.value == "How far the order is")
        orders.setComment("a number now", of: "status")
        page.read()
        await page.waitUntilRead()
        #expect(editor.changes(of: "status") == [.comment])
    }

    @Test func failedRulesLeaveTheColumnsShown() async throws {
        let orders = try NamedOrders()
        orders.setComment("open, paid or sent", of: "status")
        let page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        orders.server.fail(.rules, with: DriverError.queryFailed(message: "permission denied", code: nil))
        page.read()
        await page.waitUntilRead()
        #expect(page.detail.value?.columns.count == 5 && page.failure == nil)
        #expect(page.whyNoComments?.contains("permission denied") == true)
        #expect(page.comment(ofColumn: "status") == .notRead)
        // The type is still compared, and the comment is not called changed.
        #expect(editor.changes(of: "status").isEmpty)
    }

    @Test func aTextIsDeletedOnlyAfterTheQuestion() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        let item = try #require(editor.entries(of: "status").first)
        editor.askToDelete([item])
        #expect(editor.deleting.map(\.spot) == [Self.status] && !editor.isSaving)
        editor.stopDeleting()
        await editor.load()
        #expect(editor.deleting.isEmpty && editor.entry(Self.status) != nil)
        editor.askToDelete([item])
        editor.delete([item])
        await editor.saving?.value
        #expect(editor.deleting.isEmpty && editor.hasNone)
    }

    /// Two runs can be about the same table.
    @Test func aPageIsHeldUntilTheLastRunEnds() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        editor.hold()
        editor.hold()
        editor.release()
        editor.edit(Self.title)
        #expect(editor.isHeld && editor.draft == nil)
        editor.release()
        editor.edit(Self.title)
        #expect(!editor.isHeld && editor.draft?.spot == Self.title)
    }

    /// The table has no such column any more, so its line cannot show the
    /// field.
    @Test func theTextOfADroppedColumnStaysInReach() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        editor.edit(Self.status)
        editor.draft?.text = "How far"
        #expect(editor.strayColumn == nil)
        orders.server.change { $0.detail = ObjectSamples.detail("orders", [ObjectSamples.column("id", "bigint", isKey: true)]) }
        page.read()
        await page.waitUntilRead()
        #expect(editor.strayColumn == "status" && editor.draft?.text == "How far")
        editor.drop()
        #expect(editor.strayColumn == nil)
    }

    /// There would be nothing to confirm on the page.
    @Test func aNameOfADroppedColumnFromElsewhereIsNoNotice() async throws {
        let orders = try NamedOrders()
        let first = try #require(await orders.page().names)
        await NamedOrders.type("How far the order is", at: Self.status, in: first)
        try orders.moveConnection()
        let page = await orders.page(), editor = try #require(page.names)
        #expect(editor.showsPlaceNotice)
        orders.server.change { $0.detail = ObjectSamples.detail("orders", [ObjectSamples.column("id", "bigint", isKey: true)]) }
        page.read()
        await page.waitUntilRead()
        #expect(editor.found?.hasSomeFromElsewhere == true && !editor.showsPlaceNotice)
    }

    @Test func namesWrittenElsewhereAreShownAndSaidOnce() async throws {
        let orders = try NamedOrders()
        let first = try #require(await orders.page().names)
        await NamedOrders.type("Purchases", at: Self.title, in: first)
        #expect(first.found?.hasSomeFromElsewhere == false)
        try orders.moveConnection()
        let editor = try #require(await orders.page().names)
        #expect(editor.entry(Self.title)?.value == "Purchases")
        #expect(editor.fromElsewhere.map(\.spot) == [Self.title])
        editor.confirm(editor.fromElsewhere)
        await editor.saving?.value
        #expect(editor.fromElsewhere.isEmpty && editor.entry(Self.title)?.value == "Purchases")
    }

    /// A text that something has changed about has no mark until it is
    /// confirmed again.
    @Test func theMarkOfAConfirmedTextGoesWhenSomethingChanged() async throws {
        let orders = try NamedOrders(), page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type("How far the order is", at: Self.status, in: editor)
        let entry = try #require(editor.entry(Self.status))
        #expect(editor.showsConfirmed(entry, at: "status") && editor.note(on: entry, at: "status") == nil)
        orders.server.change { $0.detail = ObjectSamples.detail("orders", [ObjectSamples.column("status", "integer")]) }
        page.read()
        await page.waitUntilRead()
        #expect(!editor.showsConfirmed(entry, at: "status") && !editor.changes(of: "status").isEmpty)
        editor.confirmAgain("status")
        await editor.saving?.value
        #expect(editor.showsConfirmed(try #require(editor.entry(Self.status)), at: "status"))
        try orders.write("Another text", over: entry.value, at: Self.status)
        await editor.load()
        let unseen = try #require(editor.entry(Self.status))
        #expect(editor.showsConfirmed(unseen, at: "status") && editor.note(on: unseen, at: "status") == AnnotationScreenText.standingNotKnown)
    }

    // MARK: Who confirms

    private func withShop(_ body: (UnsavedWorkFixture, ConnectionProfile, AnnotationAnswers) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: fixture.workspace)
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            try await body(fixture, shop, answers)
        }
    }

    private func editor(in workspace: WorkspaceViewModel, _ table: String = "t") async throws -> AnnotationEditor {
        let object = try #require(workspace.objects.first { $0.name == table })
        let editor = try #require(workspace.annotationEditor(for: object))
        await editor.load()
        #expect(editor.isAvailable)
        return editor
    }

    private func all(_ workspace: WorkspaceViewModel) async throws -> [SchemaAnnotation] {
        try #require(try await workspace.annotations()).all()
    }

    @Test func authorIsAskedOnceAndMayBeEmpty() async throws {
        try await withShop { fixture, _, answers in
            answers.author = "  "
            let editor = try await editor(in: fixture.workspace), revision = fixture.workspace.annotationsRevision
            await NamedOrders.type("People", at: Self.title, in: editor)
            await NamedOrders.type("Customers", at: Self.title, in: editor)
            #expect(answers.proposedAuthors.count == 1)
            let entry = try #require(try await all(fixture.workspace).first)
            #expect(entry.value == "Customers" && entry.author == nil && entry.state == .confirmed)
            #expect(fixture.workspace.annotationsRevision == revision + 2)

            answers.author = "Binh"
            fixture.workspace.changeAnnotationAuthor()
            await NamedOrders.type("Users", at: Self.title, in: editor)
            #expect(answers.proposedAuthors.count == 2 && editor.entry(Self.title)?.author == "Binh")

            // Cancel is not an empty name.
            answers.author = nil
            fixture.workspace.changeAnnotationAuthor()
            #expect(answers.proposedAuthors.count == 3 && fixture.workspace.knownAnnotationAuthor == .some("Binh"))
        }
    }

    @Test func accountNameIsNotTakenWithoutAsking() async throws {
        try await withShop { fixture, _, answers in
            #expect(fixture.workspace.knownAnnotationAuthor == nil)
            #expect(await fixture.workspace.annotationAuthor() == "An")
            #expect(answers.proposedAuthors == [NSFullUserName()])
            #expect(await fixture.workspace.annotationAuthor() == "An")
            #expect(answers.proposedAuthors.count == 1)
        }
    }

    @Test func aConnectionThatIsNotSavedHasNoNames() async throws {
        try await SQLiteGridFixture.with(["CREATE TABLE t (id INTEGER PRIMARY KEY)"]) { fixture in
            let workspace = try WorkspaceViewModel(storePath: ":memory:")
            workspace.session = fixture.session
            workspace.catalog = SchemaCatalog(session: fixture.session)
            #expect(workspace.annotationEditor(for: SchemaObject(kind: .table, name: "t")) == nil)
            #expect(workspace.annotationCommands == nil)
        }
    }

    @Test func productionShowsAndEditsNames() async throws {
        try await withShop { fixture, shop, _ in
            fixture.workspace.disconnect()
            var production = shop
            production.envColor = "production"
            fixture.workspace.save(profile: production, secrets: ConnectionSecrets())
            try await fixture.connect(try #require(fixture.workspace.profiles.first { $0.id == shop.id }))
            #expect(fixture.workspace.session?.isProduction == true)
            let editor = try await editor(in: fixture.workspace)
            await NamedOrders.type("People", at: Self.title, in: editor)
            #expect(try await all(fixture.workspace).map(\.value) == ["People"])
            #expect(fixture.workspace.annotationCommands != nil)
        }
    }

    // MARK: On the pages of a workspace

    /// The page of a table once it and its names are read.
    private func page(of table: String = "t", in workspace: WorkspaceViewModel) async throws -> (state: ObjectTabState, editor: AnnotationEditor) {
        let object = try #require(workspace.objects.first { $0.name == table })
        workspace.showObject(object, at: .overview)
        let state = try #require(shownPage(of: table, in: workspace))
        await state.waitUntilRead()
        let editor = try #require(state.names)
        await editor.load()
        return (state: state, editor: editor)
    }

    private func shownPage(of table: String, in workspace: WorkspaceViewModel) -> ObjectTabState? {
        for case .object(let state) in workspace.tabs where state.object.name == table { return state }
        return nil
    }

    private func run(_ sql: String, in workspace: WorkspaceViewModel) async throws {
        let session = try #require(workspace.session)
        for try await _ in session.connection.execute(sql) {}
        try await workspace.refreshObjects()
    }

    /// The connection leads to another file that has the same table.
    @Test func theNoticeAboutAnotherPlaceIsOverForAllPages() async throws {
        try await withShop { fixture, shop, _ in
            let workspace = fixture.workspace
            await NamedOrders.type("People", at: Self.title, in: try await editor(in: workspace))
            workspace.disconnect()
            var moved = shop
            moved.filePath = try await fixture.profile("other").filePath
            workspace.save(profile: moved, secrets: ConnectionSecrets())
            try await fixture.connect(moved)

            let (state, first) = try await page(in: workspace)
            #expect(first.showsPlaceNotice)
            first.work.hidePlaceNotice()
            #expect(!first.showsPlaceNotice)
            workspace.closeTab(id: WorkspaceTab.object(state).id)
            let second = try await page(in: workspace).editor
            #expect(second !== first && second.fromElsewhere.map(\.spot) == [Self.title] && !second.showsPlaceNotice)

            workspace.disconnect()
            try await fixture.connect(moved)
            #expect(try await page(in: workspace).editor.showsPlaceNotice, "it is said once in each connection")
        }
    }

    private static let name = Spot(column: "name", field: .description)

    /// Changes `t` as its designer does. Returns why it failed.
    private func alter(in workspace: WorkspaceViewModel, _ change: (inout TableDesign) -> Void) async throws -> String? {
        let listed = try #require(workspace.objects.first { $0.name == "t" })
        let design = try #require(await workspace.tableDesign(of: listed))
        var edited = design
        change(&edited)
        return await workspace.applyAlteration(original: design, edited: edited)
    }

    /// The page of `t` with a saved text of its column that is being changed.
    private func typing(in workspace: WorkspaceViewModel) async throws -> (state: ObjectTabState, editor: AnnotationEditor) {
        let page = try await page(in: workspace)
        await NamedOrders.type("As they sign", at: Self.name, in: page.editor)
        page.editor.edit(Self.name)
        page.editor.draft?.text = "As they sign up"
        #expect(page.editor.hasUnsavedText)
        return page
    }

    @Test func aTypedTextGoesAlongWithARenamedTable() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, asked = UnsavedWorkQuestionTests.Asked()
            workspace.askAboutUnsavedWork = asked.ask
            let former = try await typing(in: workspace).editor
            let failure = try await alter(in: workspace) { $0.name = "people" }
            #expect(failure == nil && asked.works.isEmpty)
            let shown = try #require(shownPage(of: "people", in: workspace)), editor = try #require(shown.names)
            #expect(editor !== former && editor.draft?.spot == Self.name && editor.draft?.text == "As they sign up")
            editor.save()
            await editor.saving?.value
            #expect(editor.conflict == nil && editor.draft == nil)
            let kept = try await all(workspace)
            #expect(kept.map(\.value) == ["As they sign up"] && kept.map(\.place.object.name) == ["people"])
        }
    }

    @Test func aTypedTextGoesAlongWithItsRenamedColumn() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, editor = try await typing(in: workspace).editor
            let failure = try await alter(in: workspace) { table in
                for index in table.columns.indices where table.columns[index].name == "name" { table.columns[index].name = "signature" }
            }
            #expect(failure == nil)
            #expect(editor.draft?.spot == Spot(column: "signature", field: .description) && editor.draft?.text == "As they sign up")
            editor.save()
            await editor.saving?.value
            #expect(editor.conflict == nil && editor.draft == nil)
            let kept = try await all(workspace)
            #expect(kept.map(\.value) == ["As they sign up"] && kept.map(\.place.column) == ["signature"])
        }
    }

    /// A window of its own closes with the old name of the table.
    @Test(arguments: [UnsavedWork.Answer.cancel, .discard, .save])
    func aRenameAsksAboutTheTextInAWindowOfItsOwn(answer: UnsavedWork.Answer) async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, asked = UnsavedWorkQuestionTests.Asked()
            asked.answer = answer
            workspace.askAboutUnsavedWork = asked.ask
            let (state, editor) = try await typing(in: workspace), id = WorkspaceTab.object(state).id
            workspace.detachTab(id)
            let failure = try await alter(in: workspace) { $0.name = "people" }
            #expect(asked.works.map(\.items) == [[.annotation(AnnotationScreenText.label(.description, of: "t.name"))]])
            #expect(asked.works.first?.step == .closingTabs)
            let kept = try await all(workspace)
            #expect(kept.map(\.value) == [answer == .save ? "As they sign up" : "As they sign"])
            #expect((failure != nil) == (answer == .cancel))
            #expect(kept.map(\.place.object.name) == [answer == .cancel ? "t" : "people"])
            #expect((editor.draft != nil) == (answer == .cancel))
            #expect(workspace.tabs.contains { $0.id == id } == (answer == .cancel))
        }
    }

    /// Runs a plan for `tables`, which `change` gets in this order.
    private func run(
        _ tables: [String], in workspace: WorkspaceViewModel, _ change: (inout SchemaDesign, SchemaDesign) -> Void
    ) async throws -> ReviewChangesSheetModel {
        let edits = workspace.plannedSchema(in: nil)
        for name in tables {
            let listed = try #require(workspace.objects.first { $0.name == name })
            let design = try #require(await workspace.tableDesign(of: listed))
            _ = edits.take(design)
        }
        edits.change(change)
        for table in edits.tables { edits.acknowledge(table.id, true) }
        let review = try #require(workspace.review(edits.alteration, isPlanned: true) {})
        await review.commit()?.value
        return review
    }

    /// `t` is removed, or gets another name while its page is in a window of
    /// its own, and `u` becomes `t`.
    @Test(arguments: [true, false], [UnsavedWork.Answer.cancel, .discard])
    func aTextIsAskedAboutBeforeAnotherTableGetsTheName(isRemoved: Bool, answer: UnsavedWork.Answer) async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, asked = UnsavedWorkQuestionTests.Asked()
            try await run("CREATE TABLE u (id INTEGER PRIMARY KEY, note TEXT)", in: workspace)
            asked.answer = answer
            let (state, editor) = try await typing(in: workspace), id = WorkspaceTab.object(state).id
            workspace.askAboutUnsavedWork = { work, window, reply in
                #expect(editor.isHeld)
                asked.ask(work, window, reply)
            }
            if !isRemoved { workspace.detachTab(id) }
            let review = try await run(["t", "u"], in: workspace) { edited, original in
                if isRemoved {
                    edited = edited.removing(table: edited.tables[0].id, of: original)
                } else {
                    edited.tables[0].name = "t_old"
                }
                edited.tables[1].name = "t"
            }
            let isStopped = answer == .cancel
            #expect(asked.works.count == 1 && !editor.isHeld)
            #expect((review.error != nil) == isStopped && editor.hasUnsavedText == isStopped)
            #expect(workspace.tabs.contains { $0.id == id } == isStopped)
            try await workspace.refreshObjects()
            let left: Set<String> = isStopped ? ["t", "u"] : isRemoved ? ["t"] : ["t", "t_old"]
            #expect(Set(workspace.objects.map(\.name)) == left)
        }
    }

    /// The grid can be in another window than the question.
    @Test func aRowStagedDuringTheQuestionStopsTheRun() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, asked = UnsavedWorkQuestionTests.Asked()
            asked.answer = .discard
            workspace.select(try #require(workspace.objects.first { $0.name == "t" }))
            guard case .table(let grid)? = workspace.activeTab else { throw DriverError.unsupported("no table tab opened") }
            await grid.buffer.waitUntilFinished()
            let editor = try await typing(in: workspace).editor
            workspace.askAboutUnsavedWork = { work, window, reply in
                grid.pasteRows("2\tb")
                asked.ask(work, window, reply)
            }
            let review = try await run(["t"], in: workspace) { $0 = $0.removing(table: $0.tables[0].id, of: $1) }
            #expect(asked.works.count == 1 && grid.pendingCount == 1)
            #expect(review.error != nil)
            #expect(editor.draft?.text == "As they sign up" && !editor.isHeld)
            try await workspace.refreshObjects()
            #expect(workspace.objects.contains { $0.name == "t" })
        }
    }

    /// One run removes a column and gives its name to another one.
    @Test func aTextOfARemovedColumnIsNotGivenToTheNextOne() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace
            try await run("ALTER TABLE t ADD COLUMN state TEXT", in: workspace)
            let editor = try await typing(in: workspace).editor
            let failure = try await alter(in: workspace) { table in
                table.columns.removeAll { $0.name == "name" }
                for index in table.columns.indices where table.columns[index].name == "state" { table.columns[index].name = "name" }
            }
            #expect(failure == nil)
            #expect(editor.draft?.text == "As they sign up" && editor.draft?.spot != Self.name && editor.strayColumn == "name")
            editor.save()
            await editor.saving?.value
            #expect(editor.savingFailure == AnnotationScreenText.removed("name") && editor.draft?.text == "As they sign up")
            #expect(try await all(workspace).map(\.value) == ["As they sign"])
            editor.drop()
            editor.edit(Self.name)
            #expect(editor.draft?.spot == Self.name && editor.strayColumn == nil)
        }
    }

    @Test(arguments: [UnsavedWork.Answer.cancel, .discard])
    func aTextIsAskedAboutBeforeItsTableIsRemoved(answer: UnsavedWork.Answer) async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, asked = UnsavedWorkQuestionTests.Asked()
            asked.answer = answer
            workspace.askAboutUnsavedWork = asked.ask
            let editor = try await typing(in: workspace).editor
            let review = try await run(["t"], in: workspace) { $0 = $0.removing(table: $0.tables[0].id, of: $1) }
            #expect(asked.works.count == 1)
            #expect((review.error != nil) == (answer == .cancel))
            #expect((shownPage(of: "t", in: workspace) != nil) == (answer == .cancel))
            #expect(editor.hasUnsavedText == (answer == .cancel))
            try await workspace.refreshObjects()
            #expect(workspace.objects.contains { $0.name == "t" } == (answer == .cancel))
        }
    }

    // MARK: What a text on the page belongs to

    /// The sheet that asks it, once its list is read.
    private func asking(about item: AnnotationEditor.Item, in editor: AnnotationEditor, _ workspace: WorkspaceViewModel) async throws -> AnnotationPlacing {
        editor.work.move(item)
        guard case .placing(let model)? = workspace.annotationSheet else { throw DriverError.unsupported("no sheet opened") }
        await model.load()
        return model
    }

    private func move(_ model: AnnotationPlacing, to name: String) async throws {
        let row = try #require(model.rows.first)
        let choices = try await model.work.choices(row)
        let choice = try #require(choices.first { ($0.column ?? $0.object.name) == name })
        model.choose(choice, for: row)
        let chosen = try #require(model.rows.first)
        model.move(chosen)
        await model.working?.value
        #expect(model.rows.isEmpty && model.note == nil)
    }

    /// The columns kept their confirmed texts when the table got its name.
    @Test func onlyTheTextThatIsAskedAboutMoves() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace
            try await run("CREATE TABLE u (id INTEGER PRIMARY KEY)", in: workspace)
            let editor = try await editor(in: workspace)
            await NamedOrders.type("Bills", at: Self.title, in: editor)
            _ = try await workspace.changeAnnotations { try $0.follow([.renameTable(TableRef(name: "former"), to: "t")]) }
            await NamedOrders.type("As they sign", at: Self.name, in: editor)
            let item = try #require(editor.entries(of: nil).first)
            #expect(item.entry.state == .suggested)

            let model = try await asking(about: item, in: editor, workspace)
            #expect(model.rows.flatMap(\.texts).map(\.value) == ["Bills"])
            try await move(model, to: "u")
            let places = Dictionary(try await all(workspace).map { ($0.value, $0.place) }, uniquingKeysWith: { first, _ in first })
            #expect(places["Bills"]?.object.name == "u")
            #expect(places["As they sign"]?.object.name == "t" && places["As they sign"]?.column == "name")
        }
    }

    /// SQLite takes both spellings for one, so the page shows the text.
    @Test func aTextIsFoundUnderAnotherSpelling() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace
            let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "T", kind: "table"), column: "NAME")
            let edit = SchemaAnnotations.Edit(place: place, field: .description, value: "As they sign", former: nil)
            _ = try await workspace.changeAnnotations { names in
                _ = try names.confirm([edit], by: nil, seen: [:], at: ObjectSamples.day)
                return try names.follow([.renameColumn(TableRef(name: "T"), from: "former", to: "NAME")])
            }
            let editor = try await editor(in: workspace)
            let item = try #require(editor.entries(of: "name").first)
            #expect(item.entry.place == place && item.entry.state == .suggested)
            try await move(try await asking(about: item, in: editor, workspace), to: "id")
            #expect(try await all(workspace).map(\.place.column) == ["id"])
        }
    }

    /// The tab of a table stays open when the window goes on to another
    /// database.
    @Test func aTextIsMovedInTheDatabaseOfItsPage() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer(), profile = server.profile
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        try store.save(profile)
        func names(_ database: String) -> SchemaAnnotations {
            SchemaAnnotations(store: store, profileID: profile.id, catalog: database, engine: .postgres)
        }
        let key = SchemaObjectKey(database: "dbo", name: "orders", kind: "table"), place = SchemaAnnotation.Place(object: key)
        for database in ["shop", "archive"] {
            let edit = SchemaAnnotations.Edit(place: place, field: .displayName, value: "Of \(database)", former: nil)
            #expect(try names(database).confirm([edit], by: nil, seen: [:], at: ObjectSamples.day).isEmpty)
            #expect(try names(database).follow([.renameTable(TableRef(database: "dbo", name: "former"), to: "orders")]).count == 1)
        }
        let window = try server.window(on: file.path)
        await window.connect(profile: profile)
        defer { window.disconnect() }
        let object = SchemaObject(kind: .table, name: "orders", database: "dbo", catalog: "archive")
        let editor = try #require(window.annotationEditor(for: object))
        await editor.load()
        let item = try #require(editor.entries(of: nil).first)
        let model = try await asking(about: item, in: editor, window), row = try #require(model.rows.first)
        #expect(row.texts.map(\.value) == ["Of archive"])
        // The window lists the tables of the other database.
        await #expect(throws: AnnotationScreenText.NotKept.tables) { _ = try await model.work.choices(row) }
        let invoices = SchemaAnnotation.Place(object: SchemaObjectKey(database: "dbo", name: "invoices", kind: "table"))
        #expect(try await model.work.move(row, invoices) == 0)
        #expect(try names("archive").all().map(\.place) == [invoices] && names("shop").all().map(\.place) == [place])
    }

    // MARK: After a change of the schema

    @Test func renamedTableKeepsItsName() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, editor = try await editor(in: workspace)
            await NamedOrders.type("People", at: Self.title, in: editor)
            await NamedOrders.type("As they sign", at: Spot(column: "name", field: .description), in: editor)

            let listed = try #require(workspace.objects.first { $0.name == "t" })
            let table = try #require(await workspace.tableDesign(of: listed))
            var renamed = table
            renamed.name = "people"
            #expect(await workspace.applyAlteration(original: table, edited: renamed) == nil)
            #expect(try await all(workspace).allSatisfy { $0.place.object.name == "people" })

            try await workspace.refreshObjects()
            let renamedObject = try #require(workspace.objects.first { $0.name == "people" })
            let people = try #require(await workspace.tableDesign(of: renamedObject))
            var changed = people
            let column = try #require(changed.columns.firstIndex { $0.name == "name" })
            changed.columns[column].name = "signature"
            #expect(await workspace.applyAlteration(original: people, edited: changed) == nil)
            let names = try await all(workspace)
            #expect(Set(names.map(\.value)) == ["People", "As they sign"])
            #expect(names.compactMap(\.place.column) == ["signature"] && names.allSatisfy { $0.state == .confirmed })
        }
    }

    /// Changes the table `name` in the transaction that is open.
    private func change(_ name: String, in workspace: WorkspaceViewModel, _ change: (inout TableDesign) -> Void) async throws {
        let session = try #require(workspace.session)
        // The names stay where they were.
        let place = try #require(try await all(workspace).first).place.object
        let design = try await TableDesign.load(TableRef(database: place.database, name: name), from: session.introspector)
        var edited = design
        change(&edited)
        let failure = await workspace.applyAlteration(original: design, edited: edited)
        #expect(failure == nil)
    }

    /// As a person does in an editor.
    private func send(_ sql: String, in workspace: WorkspaceViewModel) async throws {
        for try await _ in QueryService.execute(sql, on: try #require(workspace.session), recordHistory: false) {}
    }

    /// Where the names of `t` and of its column are once the transaction is
    /// over, and that nobody has to confirm them again.
    private func places(in workspace: WorkspaceViewModel) async throws -> [String] {
        try await GridWindow.untilShown { workspace.uncommittedChanges.isEmpty }
        await workspace.notingChanges?.value
        let names = try await all(workspace)
        #expect(names.allSatisfy { $0.state == .confirmed })
        return names.map { [$0.place.object.name, $0.place.column].compactMap(\.self).joined(separator: ".") }.sorted()
    }

    /// `t`, and its column `name`, have names, and a transaction is open.
    private func inTransaction(_ body: (UnsavedWorkFixture, ConnectionProfile, Session) async throws -> Void) async throws {
        try await withShop { fixture, shop, _ in
            let workspace = fixture.workspace, editor = try await editor(in: workspace), session = try #require(workspace.session)
            await NamedOrders.type("People", at: Self.title, in: editor)
            await NamedOrders.type("As they sign", at: Self.name, in: editor)
            #expect(await workspace.transaction.begin(session: session))
            try await body(fixture, shop, session)
        }
    }

    @Test(arguments: [true, false])
    func namesWaitForTheEndOfTheTransactionOfARename(isCommitted: Bool) async throws {
        try await inTransaction { fixture, _, session in
            let workspace = fixture.workspace
            try await change("t", in: workspace) { $0.name = "people" }
            try await change("people", in: workspace) { table in
                for index in table.columns.indices where table.columns[index].name == "name" { table.columns[index].name = "signature" }
            }
            try await change("people", in: workspace) { $0.name = "persons" }
            let waiting = try await all(workspace)
            #expect(waiting.allSatisfy { $0.place.object.name == "t" } && workspace.uncommittedChanges.count == 3)
            let isEnded = isCommitted ? await workspace.transaction.commit(session: session) : await workspace.transaction.rollback(session: session)
            #expect(isEnded)
            #expect(try await places(in: workspace) == (isCommitted ? ["persons", "persons.signature"] : ["t", "t.name"]))
        }
    }

    /// A text that is saved at the new name meanwhile would take the place of
    /// the one that follows.
    @Test func thePageOfARenamedTableIsClosedUntilTheTransactionEnds() async throws {
        try await inTransaction { fixture, _, session in
            let workspace = fixture.workspace, listed = try #require(workspace.objects.first { $0.name == "t" })
            let former = try await editor(in: workspace)
            #expect(!former.isWaiting)
            former.edit(Self.title)
            former.draft?.text = "Customers"
            try await change("t", in: workspace) { $0.name = "people" }
            let people = SchemaObject(kind: .table, name: "people", database: listed.database, catalog: listed.catalog)
            let other = SchemaObject(kind: .table, name: "u", database: listed.database, catalog: listed.catalog)
            #expect(!workspace.namesWait(for: other))
            let page = try #require(workspace.annotationEditor(for: people))
            await page.load()
            #expect(page.isWaiting && page.hasNone)
            page.toggleNaming()
            page.edit(Self.title)
            #expect(!page.isNaming && page.draft == nil)
            // Typed before the rename, and saved when the page closes.
            page.take(draftOf: former)
            page.save()
            #expect(page.saving == nil && page.savingFailure == AnnotationScreenText.waiting)

            #expect(await workspace.transaction.commit(session: session))
            #expect(try await places(in: workspace) == ["people", "people.name"])
            await page.load()
            #expect(!page.isWaiting && page.savingFailure == nil && page.entry(Self.title)?.value == "People")
            page.save()
            await page.saving?.value
            #expect(page.conflict == nil && page.entry(Self.title)?.value == "Customers")
        }
    }

    @Test func aRenameBehindASavepointIsTakenBackAlone() async throws {
        try await inTransaction { fixture, _, session in
            let workspace = fixture.workspace
            try await change("t", in: workspace) { $0.name = "people" }
            try await send("SAVEPOINT s", in: workspace)
            try await change("people", in: workspace) { $0.name = "persons" }
            try await send("ROLLBACK TO s", in: workspace)
            #expect(workspace.transaction.isActive && workspace.uncommittedChanges.count == 2)
            #expect(await workspace.transaction.commit(session: session))
            #expect(try await places(in: workspace) == ["people", "people.name"])
        }
    }

    /// The new name was that of another table, which the ROLLBACK brings
    /// back.
    @Test func aRollbackBringsBackTheTableThatHadTheNewName() async throws {
        try await inTransaction { fixture, _, session in
            let workspace = fixture.workspace
            try await send("CREATE TABLE u (id INTEGER PRIMARY KEY)", in: workspace)
            #expect(await workspace.transaction.commit(session: session))
            #expect(await workspace.transaction.begin(session: session))
            try await change("u", in: workspace) { $0.name = "u_old" }
            try await change("t", in: workspace) { $0.name = "u" }
            #expect(await workspace.transaction.rollback(session: session))
            #expect(try await places(in: workspace) == ["t", "t.name"])
        }
    }

    /// Closing the connection rolls back.
    @Test func aRenameOfAClosedConnectionIsForgotten() async throws {
        try await inTransaction { fixture, shop, _ in
            let workspace = fixture.workspace
            try await change("t", in: workspace) { $0.name = "people" }
            #expect(workspace.uncommittedChanges.count == 1)
            workspace.disconnect()
            workspace.noteCommittedChanges()
            #expect(workspace.uncommittedChanges.isEmpty)
            try await fixture.connect(shop)
            #expect(try await places(in: workspace) == ["t", "t.name"])
        }
    }

    @Test func namesOfTheFormerDatabaseAreOffered() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer(), profile = server.profile
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        try store.save(profile)
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: "dbo", name: "orders", kind: "table"))
        let edit = SchemaAnnotations.Edit(place: place, field: .displayName, value: "Purchases", former: nil)
        let index = SchemaAnnotation.Place(object: SchemaObjectKey(database: "dbo", name: "orders", kind: "index"), column: "orders_day")
        let answer = SchemaAnnotations.Edit(place: index, field: .finding(.indexIdle), value: "For the audit", former: nil)
        _ = try SchemaAnnotations(store: store, profileID: profile.id, catalog: "archive", engine: .postgres)
            .confirm([edit, answer], by: "An", seen: [:], at: ObjectSamples.day)

        for takesThem in [false, true] {
            let window = try server.window(on: file.path)
            await window.connect(profile: profile)
            defer { window.disconnect() }
            let editor = try await editor(in: window, "orders")
            // The answer is no name, and is about the other database.
            #expect(editor.hasNone && editor.work.offer() == AnnotationEditor.Offer(database: "archive", count: 1))
            guard takesThem else {
                editor.work.declineOffer()
                #expect(editor.work.offer() == nil)
                // Not asked again during this connection.
                await editor.load()
                #expect(editor.work.offer() == nil)
                continue
            }
            editor.work.reviewOffer()
            guard case .importing(let model)? = window.annotationSheet else {
                Issue.record("no sheet opened")
                continue
            }
            await model.load()
            #expect(model.merge?.added.map(\.value) == ["Purchases"] && model.canSave)
            model.save()
            await model.saving?.value
            #expect(model.phase == .done(.init(added: 1)) && editor.work.offer() == nil)
            #expect(try await all(window).map(\.value) == ["Purchases"])
        }
    }

    @Test func namesOfOtherDatabasesAreMovedOrDeleted() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer(), profile = server.profile
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        try store.save(profile)
        let archive = SchemaAnnotations(store: store, profileID: profile.id, catalog: "archive", engine: .postgres)
        let edits = ["orders", "invoices"].map { table in
            SchemaAnnotations.Edit(
                place: SchemaAnnotation.Place(object: SchemaObjectKey(database: "dbo", name: table, kind: "table")), field: .displayName,
                value: "Old \(table)", former: nil
            )
        }
        #expect(try archive.confirm(edits, by: nil, seen: [:], at: ObjectSamples.day).isEmpty)

        let window = try server.window(on: file.path)
        await window.connect(profile: profile)
        defer { window.disconnect() }
        window.showUnattachedAnnotations()
        guard case .placing(let model)? = window.annotationSheet else {
            Issue.record("no sheet opened")
            return
        }
        await model.load()
        #expect(model.rows.map(\.database) == ["archive", "archive"])
        #expect(model.rows.map(\.place.object.name) == ["invoices", "orders"])
        // Only the other one has a table of its name here.
        #expect(model.rows.map(\.target?.object.name) == [nil, "orders"])
        #expect(model.rows.map(\.whyProposed) == [nil, AnnotationScreenText.sameName])
        let orders = try #require(model.rows.last)
        model.move(orders)
        await model.working?.value
        #expect(try await all(window).map(\.value) == ["Old orders"] && archive.all().map(\.value) == ["Old invoices"])
        let invoices = try #require(model.rows.first)
        #expect(model.rows.count == 1)
        model.delete(invoices)
        await model.working?.value
        #expect(try model.rows.isEmpty && archive.all().isEmpty)
    }

    /// MySQL gives a check that is named after its table a new name with the
    /// table, and MariaDB does not. The two share a driver.
    @Test(arguments: [("8.4.13", true), ("11.8.10-MariaDB", false)])
    func anAnswerFollowsAsTheServerRenames(_ version: String, _ renamesChecks: Bool) async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer()
        defer { file.remove() }
        let profile = ConnectionProfile(driverID: "mysql", name: server.name, host: "127.0.0.1", port: 1, username: "app", database: "shop")
        try BerryStore(path: file.path).save(profile)
        let window = try server.window(on: file.path)
        let side = RecordedConnection(matching: .contains, replies: [
            .rows("SELECT VERSION()", columns: ["VERSION()"], rows: [[.text(version)]]),
        ])
        window.planRouter = SplitPlans.router(to: side, of: server.name)
        await window.connect(profile: profile)
        defer { window.disconnect() }
        func check(_ name: String, of table: String) -> SchemaAnnotation.Place {
            .constraint(name, columns: [], of: SchemaObjectKey(database: "dbo", name: table, kind: "table"))
        }
        func answer(_ place: SchemaAnnotation.Place) async throws {
            let edit = SchemaAnnotations.Edit(place: place, field: .finding(.constraintOff), value: "Old rows", former: nil)
            let conflicts = try await window.changeAnnotations { try $0.confirm([edit], by: nil, seen: [:], at: ObjectSamples.day) }
            #expect(conflicts?.isEmpty == true)
        }

        // Renamed elsewhere, and moved by a person.
        try await answer(check("bills_chk_total", of: "bills"))
        let model = try await unattached(in: window)
        let row = try #require(model.rows.first)
        #expect(model.rows.count == 1 && row.place.object.name == "bills")
        model.choose(SchemaAnnotation.Place(object: SchemaObjectKey(database: "dbo", name: "customers", kind: "table")), for: row)
        model.move(try #require(model.rows.first))
        await model.working?.value
        let moved = check(renamesChecks ? "customers_chk_total" : "bills_chk_total", of: "customers")
        #expect(try await all(window).map(\.place) == [moved])

        // Renamed from here.
        try await answer(check("orders_chk_total", of: "orders"))
        let target = try #require(window.annotationTarget(in: nil))
        await window.followInAnnotations([.renameTable(TableRef(database: "dbo", name: "orders"), to: "sales")], target, undoable: nil)
        #expect(window.quickActionError == nil)
        let followed = check(renamesChecks ? "sales_chk_total" : "orders_chk_total", of: "sales")
        #expect(try await Set(all(window).map(\.place)) == [moved, followed])
    }

    /// They are in no row, since a row has a button to delete it.
    @Test func textsOfALaterVersionAreCountedAndNotListed() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer(), profile = server.profile
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        try store.save(profile)
        let window = try server.window(on: file.path)
        await window.connect(profile: profile)
        defer { window.disconnect() }
        func edits(_ names: String...) -> [SchemaAnnotations.Edit] {
            names.map { name in
                let object = SchemaObjectKey(database: "dbo", name: name, kind: "sequence")
                return SchemaAnnotations.Edit(place: SchemaAnnotation.Place(object: object), field: .description, value: "Next number", former: nil)
            }
        }
        let here = edits("orders_id_seq"), there = edits("orders_id_seq", "bills_id_seq")
        _ = try await window.changeAnnotations { try $0.confirm(here, by: nil, seen: [:], at: ObjectSamples.day) }
        let archive = SchemaAnnotations(store: store, profileID: profile.id, catalog: "archive", engine: .postgres)
        #expect(try archive.confirm(there, by: nil, seen: [:], at: ObjectSamples.day).isEmpty)

        let model = try await unattached(in: window)
        #expect(model.phase == .shown && model.rows.isEmpty && model.ofLaterKinds == 3)
        #expect(AnnotationScreenText.ofLaterKinds(3).contains("3"))
        #expect(try await all(window).count == 1 && archive.all().count == 2)

        // An added screen shows them.
        window.annotationScreens = SchemaAnnotation.Screens(kinds: ["sequence": [.description]])
        #expect(try await unattached(in: window).ofLaterKinds == 0)
    }

    // MARK: Files

    private func file(_ entries: [(table: String, field: SchemaAnnotation.Field, value: String)], in folder: URL) throws -> URL {
        let annotations = entries.map { entry in
            SchemaAnnotation(
                place: SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: entry.table, kind: "table")), field: entry.field,
                value: entry.value, state: .confirmed, source: .person, author: "Binh", changedAt: ObjectSamples.day
            )
        }
        let url = folder.appendingPathComponent("\(UUID().uuidString).\(AnnotationFile.fileExtension)")
        try AnnotationFile.data(of: annotations, engine: .sqlite, database: nil, withAuthors: true).data.write(to: url)
        return url
    }

    @Test func exportAsksWhetherNamesOfPeopleGoAlong() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace
            await workspace.exportAnnotations()
            #expect(workspace.quickActionError != nil && answers.people.isEmpty)
            workspace.quickActionError = nil

            await NamedOrders.type("People", at: Self.title, in: try await editor(in: workspace))
            let place = fixture.folder.appendingPathComponent("names.json")
            answers.place = place
            answers.withAuthors = nil
            await workspace.exportAnnotations()
            #expect(answers.people == [["An"]] && !FileManager.default.fileExists(atPath: place.path))

            for goAlong in [false, true] {
                answers.withAuthors = goAlong
                await workspace.exportAnnotations()
                let contents = try AnnotationFile.contents(from: Data(contentsOf: place))
                #expect(contents.annotations.map(\.author) == [goAlong ? "An" : nil])
                #expect(contents.engine == .sqlite && contents.annotations.map(\.value) == ["People"])
            }
            #expect(workspace.quickActionError == nil && answers.told.isEmpty)
        }
    }

    /// As another version of the app leaves it: a text in a field that is not
    /// known here, which no page shows.
    private func addNotShown(_ value: String, as field: String = "colour", to workspace: WorkspaceViewModel) async throws {
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "t", kind: "table"))
        let edit = SchemaAnnotations.Edit(place: place, field: SchemaAnnotation.Field(rawValue: field), value: value, former: nil)
        let conflicts = try await workspace.changeAnnotations { try $0.confirm([edit], by: nil, seen: [:], at: ObjectSamples.day) }
        #expect(conflicts?.isEmpty == true)
    }

    @Test func whatIsNotShownGoesIntoAFileOnlyWhenAskedFor() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace, place = fixture.folder.appendingPathComponent("names.json")
            answers.place = place
            await NamedOrders.type("People", at: Self.title, in: try await editor(in: workspace))
            try await addNotShown("Blue", to: workspace)

            await workspace.exportAnnotations()
            #expect(answers.exports == [AnnotationExport(people: ["An"], notShown: 1)])
            #expect(try AnnotationFile.contents(from: Data(contentsOf: place)).annotations.map(\.value) == ["People"])
            #expect(answers.told == [L("The names were exported") + ": " + AnnotationScreenText.notShown(1)])

            answers.withNotShown = true
            await workspace.exportAnnotations()
            #expect(answers.exports.count == 2, "it is asked each time")
            let contents = try AnnotationFile.contents(from: Data(contentsOf: place))
            #expect(Set(contents.annotations.map(\.value)) == ["People", "Blue"] && answers.told.count == 1)
            #expect(try await all(workspace).count == 2 && workspace.quickActionError == nil)
        }
    }

    /// The added screens show both, and one of them holds values from rows.
    @Test func whatAnAddedScreenShowsGoesAlongAndValuesFromRowsAreAskedFor() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace, place = fixture.folder.appendingPathComponent("names.json")
            answers.place = place
            workspace.annotationScreens = SchemaAnnotation.Screens(
                fields: [SchemaAnnotation.Field(rawValue: "colour")], fieldsWithRowValues: [SchemaAnnotation.Field(rawValue: "sample")]
            )
            try await addNotShown("Blue", to: workspace)
            await workspace.exportAnnotations()
            #expect(answers.exports.isEmpty && answers.told.isEmpty, "an entry with a screen is one like the others")
            #expect(try AnnotationFile.contents(from: Data(contentsOf: place)).annotations.map(\.value) == ["Blue"])

            try await addNotShown("17", as: "sample", to: workspace)
            try await addNotShown("Round", as: "shape", to: workspace)
            await workspace.exportAnnotations()
            #expect(answers.exports == [AnnotationExport(withRowValues: 1, notShown: 1)])
            #expect(try AnnotationFile.contents(from: Data(contentsOf: place)).annotations.map(\.value) == ["Blue"])
            let leftOut = [AnnotationScreenText.withRowValues(1), AnnotationScreenText.notShown(1)].joined(separator: "\n\n")
            #expect(answers.told == [L("The names were exported") + ": " + leftOut])

            answers.withRowValues = true
            await workspace.exportAnnotations()
            let contents = try AnnotationFile.contents(from: Data(contentsOf: place))
            #expect(Set(contents.annotations.map(\.value)) == ["Blue", "17"])
            #expect(answers.told.last == L("The names were exported") + ": " + AnnotationScreenText.notShown(1))
        }
    }

    /// Nobody gave a name, so without such an entry nothing would be asked.
    @Test func aFileWithNothingToShowIsNotSaved() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace, place = fixture.folder.appendingPathComponent("names.json")
            answers.place = place
            var panels = 0
            answers.onChoosingPlace = { panels += 1 }
            try await addNotShown("Blue", to: workspace)

            await workspace.exportAnnotations()
            #expect(answers.exports == [AnnotationExport(notShown: 1)])
            #expect(panels == 0 && !FileManager.default.fileExists(atPath: place.path))
            #expect(answers.told == [L("Nothing was exported") + ": " + AnnotationScreenText.notShown(1)])

            answers.withAuthors = nil
            await workspace.exportAnnotations()
            #expect(panels == 0 && answers.told.count == 1, "a stopped export says nothing")
        }
    }

    @Test func theBoxForWhatIsNotShownIsOffAndOnlyThereWhenNeeded() throws {
        let english = try ExternalToolFixture.english()
        let authors = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let rowValues = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let notShown = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        func alert(_ export: AnnotationExport) -> NSAlert {
            AnnotationAlerts.exportAlert(export, authors: authors, rowValues: rowValues, notShown: notShown, bundle: english)
        }
        let rows = "can hold values from rows", goes = "deleted with the connection"

        let plain = alert(AnnotationExport(people: ["An"], isBeforeDeletion: true))
        #expect(plain.accessoryView === authors && authors.state == .on && notShown.state == .off)
        #expect(!plain.informativeText.contains(rows) && !plain.informativeText.contains(goes))

        // As the person left it the last time.
        notShown.state = .on
        let both = alert(AnnotationExport(people: ["An"], notShown: 3)), two: [NSView] = [authors, notShown]
        let shownBoxes = (both.accessoryView as? NSStackView)?.arrangedSubviews ?? []
        #expect(shownBoxes == two)
        #expect(notShown.state == .off && notShown.title == "Include entries that this version cannot show: 3")
        #expect(both.informativeText.contains(rows) && !both.informativeText.contains(goes))

        let alone = alert(AnnotationExport(notShown: 3, isBeforeDeletion: true))
        #expect(alone.accessoryView === notShown && notShown.state == .off && authors.state == .off)
        #expect(alone.informativeText.contains(goes) && !alone.informativeText.contains("Confirmed by"))
        #expect(!alone.informativeText.contains("Database:"))
    }

    /// They have a screen, so the question does not say that they have none.
    @Test func theBoxForValuesFromRowsSaysWhatTheyAre() throws {
        let english = try ExternalToolFixture.english()
        let authors = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let rowValues = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        let notShown = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        // As the person left it the last time.
        rowValues.state = .on
        let export = AnnotationExport(withRowValues: 2, isBeforeDeletion: true, database: "shop")
        let alert = AnnotationAlerts.exportAlert(export, authors: authors, rowValues: rowValues, notShown: notShown, bundle: english)
        #expect(alert.accessoryView === rowValues && rowValues.state == .off)
        #expect(rowValues.title == "Include entries that hold values from rows: 2")
        let text = alert.informativeText
        #expect(text.hasPrefix("Database: shop\n") && text.contains("Some entries hold values from rows."))
        #expect(text.contains("deleted with the connection") && !text.contains("this version cannot show"))
    }

    /// A window takes them over when it opens.
    @Test func aWindowKnowsWhatTheAddedScreensShow() throws {
        let former = WorkspaceScreens.annotations, field = SchemaAnnotation.Field(rawValue: "of_an_added_screen")
        defer { WorkspaceScreens.annotations = former }
        WorkspaceScreens.annotations.fields.insert(field)
        #expect(try WorkspaceViewModel(storePath: ":memory:").annotationScreens.fields.contains(field))
    }

    /// As the buttons Done and Cancel do. No other sheet opens before.
    private func closeSheet(of workspace: WorkspaceViewModel) { workspace.annotationSheet = nil }

    private func opened(_ workspace: WorkspaceViewModel) async throws -> AnnotationImport {
        await workspace.importAnnotations()
        guard case .importing(let model)? = workspace.annotationSheet else {
            throw DriverError.unsupported("no sheet opened: \(workspace.quickActionError ?? "")")
        }
        await model.load()
        return model
    }

    @Test func conflictsKeepMineUntilChosen() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace, editor = try await editor(in: workspace)
            await NamedOrders.type("People", at: Self.title, in: editor)
            answers.file = try file([("t", .displayName, "Users"), ("t", .description, "Who may sign in")], in: fixture.folder)

            let first = try await opened(workspace)
            #expect(first.merge?.conflicts.map(\.takesTheirs) == [false] && first.merge?.added.count == 1)
            #expect(try await all(workspace).count == 1, "nothing is written before Import")
            first.save()
            await first.saving?.value
            #expect(first.phase == .done(.init(added: 1, kept: 1)))
            #expect(try await Set(all(workspace).map(\.value)) == ["People", "Who may sign in"])
            closeSheet(of: workspace)

            let second = try await opened(workspace)
            #expect(!second.canSave)
            second.chooseAll(theirs: true)
            #expect(second.canSave)
            second.save()
            await second.saving?.value
            #expect(second.phase == .done(.init(unchanged: 1, taken: 1)))
            #expect(try await Set(all(workspace).map(\.value)) == ["Users", "Who may sign in"])
        }
    }

    @Test func whatChangedDuringTheReviewIsLookedAtAgain() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace
            answers.file = try file([("t", .displayName, "Users"), ("t", .description, "Who may sign in")], in: fixture.folder)
            let model = try await opened(workspace)
            #expect(model.merge?.added.count == 2)
            await NamedOrders.type("People", at: Self.title, in: try await editor(in: workspace))
            model.save()
            await model.saving?.value
            #expect(model.phase == .review && model.savedBefore == 1 && model.merge?.conflicts.count == 1)
            #expect(try await Set(all(workspace).map(\.value)) == ["People", "Who may sign in"])
            model.chooseAll(theirs: true)
            model.save()
            await model.saving?.value
            #expect(model.phase == .done(.init(added: 1, taken: 1)), "each text is counted once")
        }
    }

    @Test func aFailureWhileSavingKeepsWhatWasDecided() async throws {
        let orders = try NamedOrders(), names = orders.names
        try orders.write("Purchases", over: nil, at: Self.title)
        let theirs = SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(orders.object)), field: .displayName, value: "Sales", state: .confirmed,
            source: .person, author: "Chi", changedAt: ObjectSamples.day
        )
        var work = AnnotationImport.Work()
        work.read = { AnnotationFile.Contents(engine: .postgres, database: "shop", annotations: [theirs]) }
        work.merge = { (merge: try names.merge($0), basis: nil) }
        work.apply = { merge in
            if let failure = orders.storeFailure { throw failure }
            return try names.apply(merge)
        }
        let model = AnnotationImport(source: "a file", otherSide: "File", destination: "Shop", work: work, placing: AnnotationPlacing(work: .init()))
        await model.load()
        model.chooseAll(theirs: true)
        orders.storeFailure = DriverError.queryFailed(message: "the disk is full", code: nil)
        model.save()
        await model.saving?.value
        #expect(model.phase == .review && model.problem?.contains("the disk is full") == true)
        #expect(model.merge?.conflicts.map(\.takesTheirs) == [true] && model.canSave)
        orders.storeFailure = nil
        model.save()
        await model.saving?.value
        #expect(model.phase == .done(.init(taken: 1)) && model.problem == nil)
        #expect(try names.all().map(\.value) == ["Sales"])
    }

    @Test func anotherFileIsRefusedWithAReason() async throws {
        try await withShop { fixture, _, answers in
            let other = fixture.folder.appendingPathComponent("other.json")
            try Data("{}".utf8).write(to: other)
            answers.file = other
            let model = try await opened(fixture.workspace)
            #expect(model.phase == .failed(AnnotationScreenText.failure(SchemaFile.Failure.notSchemaFile)) && !model.canSave)
            #expect(model.source.contains("other.json") && model.destination.contains("shop"))
        }
    }

    // MARK: Names without a place

    /// The reason is about the proposed place, not about one that the person
    /// chose instead.
    @Test func onlyAProposedPlaceHasAReason() async throws {
        func place(_ name: String) -> SchemaAnnotation.Place { .init(object: SchemaObjectKey(database: nil, name: name, kind: "table")) }
        var work = AnnotationPlacing.Work()
        work.find = {
            AnnotationPlacing.Found(rows: [.init(place: place("gone"), texts: [], target: place("t"), because: "why")], basis: nil)
        }
        let model = AnnotationPlacing(work: work)
        await model.load()
        #expect(model.rows.map(\.whyProposed) == ["why"])
        model.choose(place("other"), for: try #require(model.rows.first))
        #expect(model.rows.map(\.whyProposed) == [nil])
        await model.load()
        #expect(model.rows.map(\.whyProposed) == [nil] && model.rows.first?.target == place("other"))
    }

    @Test func aNameWithoutATableIsMovedOnlyWhenChosen() async throws {
        try await withShop { fixture, _, answers in
            let workspace = fixture.workspace
            answers.file = try file([("gone", .description, "Who may sign in"), ("gone", .displayName, "Users")], in: fixture.folder)
            let model = try await opened(workspace)
            #expect(model.merge?.withoutObject == 2)
            model.save()
            await model.saving?.value
            let placing = model.placing
            #expect(placing.phase == .shown && placing.rows.map(\.place.object.name) == ["gone"] && placing.rows.first?.texts.count == 2)
            #expect(try await all(workspace).allSatisfy { $0.place.object.name == "gone" })

            let row = try #require(placing.rows.first)
            #expect(try await placing.work.choices(row).map(\.object.name) == ["t"])
            try await move(placing, to: "t")
            #expect(try await all(workspace).allSatisfy { $0.place.object.name == "t" })
        }
    }

    /// A production connection is not read again by itself, so the recorded
    /// schema has the former name of the table.
    @Test func anOldRecordedSchemaSaysNothingAboutTheTables() async throws {
        try await withShop { fixture, shop, answers in
            let workspace = fixture.workspace
            await workspace.refreshSchemaAndWait()
            answers.file = try file([("t", .displayName, "Users")], in: fixture.folder)
            let before = try await opened(workspace)
            guard case .recorded? = before.basis else {
                Issue.record("\(String(describing: before.basis))")
                return
            }
            closeSheet(of: workspace)
            workspace.disconnect()
            let other = try await SQLiteDriver().connect(.sqlite(path: try #require(shop.filePath)))
            for try await _ in other.execute("ALTER TABLE t RENAME TO people") {}
            await other.close()
            var production = shop
            production.envColor = "production"
            workspace.save(profile: production, secrets: ConnectionSecrets())
            try await fixture.connect(try #require(workspace.profiles.first { $0.id == shop.id }))

            await NamedOrders.type("People", at: Self.title, in: try await editor(in: workspace, "people"))
            let model = try await unattached(in: workspace)
            #expect(model.phase == .shown && model.rows.isEmpty)
            guard case .tables(recorded: .some)? = model.basis else {
                Issue.record("\(String(describing: model.basis))")
                return
            }
        }
    }

    private func unattached(in workspace: WorkspaceViewModel) async throws -> AnnotationPlacing {
        workspace.showUnattachedAnnotations()
        guard case .placing(let model)? = workspace.annotationSheet else { throw DriverError.unsupported("no sheet opened") }
        await model.load()
        return model
    }

    /// A check on another connection sees the column under its former name
    /// until the transaction ends.
    @Test func recordedColumnsWaitForTheCheckAfterAChange() async throws {
        try await withShop { fixture, _, _ in
            let workspace = fixture.workspace, session = try #require(workspace.session)
            await workspace.refreshSchemaAndWait()
            await NamedOrders.type("As they sign", at: Self.name, in: try await editor(in: workspace))
            let gone = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "t", kind: "table"), column: "gone")
            let edit = SchemaAnnotations.Edit(place: gone, field: .description, value: "Of before", former: nil)
            _ = try await workspace.changeAnnotations { try $0.confirm([edit], by: nil, seen: [:], at: ObjectSamples.day) }
            let before = try await unattached(in: workspace)
            #expect(before.rows.map(\.place) == [gone] && before.basis?.isComplete == true)
            closeSheet(of: workspace)

            #expect(await workspace.transaction.begin(session: session))
            let failure = try await alter(in: workspace) { table in
                for index in table.columns.indices where table.columns[index].name == "name" { table.columns[index].name = "signature" }
            }
            #expect(failure == nil)
            await workspace.refreshSchemaAndWait()
            let during = try await unattached(in: workspace)
            closeSheet(of: workspace)
            #expect(during.rows.isEmpty)
            guard case .tables(recorded: .some)? = during.basis else {
                Issue.record("\(String(describing: during.basis))")
                return
            }

            // COMMIT starts the next check by itself.
            #expect(await workspace.transaction.commit(session: session))
            var after = try await unattached(in: workspace)
            let deadline = ContinuousClock.now + hangLimit
            while after.basis?.isComplete != true, ContinuousClock.now < deadline {
                #expect(after.rows.isEmpty)
                closeSheet(of: workspace)
                try await Task.sleep(for: .milliseconds(2))
                after = try await unattached(in: workspace)
            }
            #expect(after.rows.map(\.place) == [gone] && after.basis?.isComplete == true)
        }
    }

    /// The list has the partitions of a table and one schema, the check has
    /// no partitions and every schema.
    @Test func columnsAreLookedUpWhereTheCheckHasThem() throws {
        func key(_ name: String, in schema: String = "public") -> SchemaObjectKey { SchemaObjectKey(database: schema, name: name, kind: "table") }
        let id = SchemaDefinition.Column(name: "id", type: "bigint", nullable: false, defaultValue: nil, primaryKey: true)
        let checked = SchemaSnapshot(
            engine: .postgres, version: "17.2", readAt: ObjectSamples.day, schemas: ["public", "sales"],
            objects: [key("events"), key("users"), key("orders", in: "sales")].map {
                SchemaSnapshot.Object(key: $0, definition: SchemaDefinition(columns: [id], indexes: []), rules: nil)
            }
        )
        let names = try NamedOrders().names
        let missing = SchemaAnnotation.Place(object: key("users"), column: "no_such_column")
        let places = [
            missing, SchemaAnnotation.Place(object: key("events_2026"), column: "note"),
            SchemaAnnotation.Place(object: key("bills", in: "sales")),
        ]
        let edits = places.map { SchemaAnnotations.Edit(place: $0, field: .description, value: "Text", former: nil) }
        #expect(try names.confirm(edits, by: nil, seen: [:], at: ObjectSamples.day).isEmpty)
        let listed = [key("events"), key("events_2026"), key("users")]
        func found(_ checked: SchemaSnapshot?) throws -> [SchemaAnnotation.Place] {
            let schema = WorkspaceViewModel.schema(of: listed, checked: checked, engine: .postgres, collation: nil)
            return try names.unattached(in: schema).map { $0.place }
        }
        #expect(try found(checked) == [missing])
        #expect(try found(nil).isEmpty)

        // The sheet names those that it cannot tell of.
        let schema = WorkspaceViewModel.schema(of: listed, checked: checked, engine: .postgres, collation: nil)
        let basis = AnnotationBasis.recorded(ObjectSamples.day).looking(for: try names.all(), in: schema)
        #expect(basis == .recorded(ObjectSamples.day, besides: ["public.events_2026", "sales.bills"]) && !basis.isComplete)
        // The table of a text of a later version was compared.
        let later = SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(database: "public", name: "users", kind: "sequence")), field: .description,
            value: "Text", state: .confirmed, source: .person, changedAt: ObjectSamples.day
        )
        #expect(AnnotationBasis.recorded(ObjectSamples.day).looking(for: [later], in: schema).isComplete)
        #expect(AnnotationScreenText.notCovered(["public.events_2026"]).contains("public.events_2026"))
        #expect(AnnotationScreenText.allFound(basis) != AnnotationScreenText.allFound(.recorded(ObjectSamples.day)))
    }

    @Test func aNameWithoutATableCanBeDeleted() async throws {
        try await withShop { fixture, _, answers in
            answers.file = try file([("gone", .displayName, "Users")], in: fixture.folder)
            let model = try await opened(fixture.workspace)
            model.save()
            await model.saving?.value
            model.placing.delete(try #require(model.placing.rows.first))
            await model.placing.working?.value
            #expect(model.placing.rows.isEmpty)
            #expect(try await all(fixture.workspace).isEmpty)
        }
    }

    @Test func aNameFromAFileCannotTurnTheWordsAroundIt() {
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: "public", name: "or\nders", kind: "table"), column: "a\u{7}b")
        #expect(AnnotationScreenText.place(place) == "public.orders · ab")
    }
}
