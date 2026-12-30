import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import Foundation
import Testing

@testable import BerryStore
@testable import BerryUI

/// What the screen for functions, procedures and triggers shows and says.
/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("List of routines", .serialized)
struct RoutinesModelTests {
    /// What the screen asked for, and what it is told.
    @MainActor private final class Source {
        var catalog: RoutineCatalog?
        var failure: (any Error)?
        var loads = 0
        /// By the word that is searched.
        var hits: [String: [RoutineSearch.Hit]] = [:]
        var searched: [String] = []
        var deleted: BerryStore.DeletedContent? = .erased
        var asksForDeleted = 0
        var rewrites: [Result<Bool, any Error>] = []
        /// Those that were asked for their details.
        var asked: [RoutineID] = []

        init(_ routines: [RoutineInfo] = ListedRoutines.shop, listGaps: [RoutineGap] = [], views: [ViewSources] = ListedRoutines.views) {
            catalog = ListedRoutines.catalog(routines, listGaps: listGaps, views: views)
        }

        var work: RoutinesModel.Work {
            var work = RoutinesModel.Work()
            work.load = {
                self.loads += 1
                if let failure = self.failure { throw failure }
                return self.catalog
            }
            work.hits = { needle in
                self.searched.append(needle)
                let found = self.hits[needle] ?? []
                return AsyncThrowingStream { continuation in
                    for hit in found { continuation.yield(hit) }
                    continuation.finish()
                }
            }
            work.deletedContent = {
                self.asksForDeleted += 1
                return self.deleted
            }
            work.rewriteFile = { try self.rewrites.removeFirst().get() }
            return work
        }
    }

    private struct Refused: Error {}

    private func key(_ readings: Int = 0, texts: RoutinesModel.Texts = .kept) -> RoutinesModel.Key {
        RoutinesModel.Key(revision: 1, readings: readings, texts: texts)
    }

    /// Waits for the rows, and for the texts where they are searched.
    private func settle(_ model: RoutinesModel) async {
        await model.arranging?.value
        await model.searching?.value
    }

    private func loaded(_ source: Source, texts: RoutinesModel.Texts = .kept) async -> RoutinesModel {
        let model = RoutinesModel(work: source.work)
        await model.load(key(texts: texts))
        await settle(model)
        return model
    }

    private func names(_ model: RoutinesModel) -> [String] { model.shown.map(\.id.name) }

    // MARK: The head

    @Test func theHeadCountsWhatWasNotRead() async throws {
        let model = await loaded(Source()), list = try #require(model.list)
        #expect((list.count, list.building, list.unread) == (5, 1, 1))
        #expect(RoutinesText.total(5) == "Functions, procedures and triggers: 5")
        #expect(RoutinesText.building(1) == "Build statements while they run: 1")
        #expect(RoutinesText.unread(1) == "Text not read: 1")

        // A text that was read and is not kept is not one that is missing.
        let unkept = await loaded(Source([ListedRoutines.routine(ListedRoutines.id("a"), unread: .notKept)]))
        #expect(unkept.list?.unread == 0)
    }

    /// The number of rows is the number that was clicked.
    @Test func aFilterKeepsTheHead() async throws {
        let model = await loaded(Source())
        model.filter = .textNotRead
        await settle(model)
        #expect(names(model) == ["sealed"])
        model.filter = .buildsStatements
        await settle(model)
        #expect(names(model) == ["close_month"])
        let list = try #require(model.list)
        #expect((list.count, list.building, list.unread) == (5, 1, 1))
    }

    @Test func theRoutineThatWritesMostTablesIsFirst() async {
        let model = await loaded(Source())
        #expect(names(model) == ["close_month", "sync_orders", "add_customer", "daily_mail", "sealed"])
        #expect(model.shown.map(\.writes) == [3, 2, 1, 0, 0])
        model.order = .name
        await settle(model)
        #expect(names(model) == ["add_customer", "close_month", "daily_mail", "sealed", "sync_orders"])
    }

    @Test func aRowSaysHowItsNumbersAreKnown() async throws {
        let model = await loaded(Source())
        let rows = Dictionary(uniqueKeysWithValues: model.shown.map { ($0.id.name, $0) })
        let trigger = try #require(rows["sync_orders"]), sealed = try #require(rows["sealed"]), month = try #require(rows["close_month"])
        #expect(trigger.mark == .measured && trigger.isDisabled)
        #expect(RoutinesText.details(trigger) == "Trigger on shop.orders · Tables written: 2 · Tables read: 0")
        #expect(month.mark == .estimated && !month.isReadInFull)
        // Nothing was looked at, which is not a zero.
        #expect(sealed.mark == .notChecked)
        #expect(RoutinesText.details(sealed) == "Procedure")
    }

    /// Its name looks like the others and leads nowhere.
    @Test func anAggregateSaysWhyItCannotBeOpened() {
        #expect(RoutinesText.whyNoPage(ListedRoutines.id("total", .aggregate)) == "The server gives no definition of an aggregate.")
        for kind in RoutineID.Kind.allCases where kind != .aggregate { #expect(RoutinesText.whyNoPage(ListedRoutines.id("p", kind)) == nil) }
    }

    @Test func anAccountWithoutANameIsAnotherAccount() async throws {
        let model = await loaded(Source([ListedRoutines.routine(ListedRoutines.id("a"), runsAs: .account(""))]))
        let row = try #require(model.shown.first)
        #expect(RoutinesText.details(row).hasSuffix("Runs as another account"))
        #expect(RoutinesText.account("ann") == "ann")
    }

    /// The sentences say "on", which the time alone does not fit.
    @Test func aReadingOfTodayHasItsDay() {
        let now = Date()
        #expect(ReadTime.withDay(now) != ReadTime.text(now, now: now))
        #expect(RoutinesText.readOnce(at: now).contains(ReadTime.withDay(now)))
        #expect(SchemaCheckNote.unchanged(since: now).text.contains(ReadTime.withDay(now)))
    }

    // MARK: One table

    @Test func openedFromATableItShowsThatTable() async {
        let model = RoutinesModel(work: Source().work)
        model.show(table: ListedRoutines.table("orders"))
        await model.load(key())
        await settle(model)
        #expect(names(model) == ["close_month", "sync_orders", "daily_mail"])
        #expect(model.use?.through == [ListedRoutines.id("daily_mail"): "shop.open_orders"])
        // The text that could not be read can name it.
        #expect(model.use?.canBeMissing == 1)

        model.filter = .all
        await settle(model)
        #expect(model.shown.count == 5 && model.use == nil)
    }

    /// Its text can leave out the name of its table.
    @Test func aTriggerOfTheTableIsShown() async {
        let trigger = ListedRoutines.routine(ListedRoutines.id("t", .trigger, on: "items"), writes: ["audit_log"])
        let model = await loaded(Source([trigger], views: []))
        model.show(table: TableRef(database: "shop", name: "items", catalog: "main"))
        await settle(model)
        #expect(names(model) == ["t"])
    }

    @Test func aTableWithoutHitsSaysHowManyWereRead() async throws {
        let model = await loaded(Source(listGaps: [.missingRight("TRIGGER")]))
        model.show(table: ListedRoutines.table("nothing"))
        await settle(model)
        #expect(model.shown.isEmpty && model.isArranged)
        let use = try #require(model.use)
        // One of the five has no text.
        #expect(use.searched == 4)
        #expect(
            RoutinesText.noneNames(among: use.searched)
                == "Found no function, procedure or trigger that names this table or view, among the 4 that were read."
        )
        #expect(model.list?.listGaps == [.missingRight("TRIGGER")])
    }

    // MARK: Search

    @Test func namesComeBeforeTexts() async {
        let source = Source()
        let month = RoutineSearch.Hit(id: ListedRoutines.id("close_month"), line: 4, excerpt: "UPDATE orders SET", count: 2)
        let mail = RoutineSearch.Hit(id: ListedRoutines.id("daily_mail"), line: 1, excerpt: "FROM orders", count: 1)
        source.hits = ["orders": [month, mail]]
        let model = await loaded(source)
        model.typed = " orders "
        #expect(model.hits.isEmpty && !model.isArranged)
        await settle(model)
        #expect(names(model) == ["sync_orders"])
        #expect(model.hits.map(\.id) == [month.id, mail.id] && model.textSearch == .done)
        #expect(source.searched == ["orders"])
        #expect(RoutinesText.place(of: month) == "Line 4, places in the text: 2")

        // The filter holds for the texts too, and another order searches
        // nothing anew.
        model.filter = .buildsStatements
        await settle(model)
        #expect(model.shown.isEmpty && model.hits.map(\.id) == [month.id])
        let before = source.searched.count
        model.order = .name
        await settle(model)
        #expect(source.searched.count == before && model.hits.count == 1)

        model.typed = ""
        await settle(model)
        #expect(model.hits.isEmpty && model.textSearch == .idle)
    }

    @Test func aSearchWithoutHitsSaysHowManyWereSearched() async {
        let model = await loaded(Source())
        model.typed = "zq"
        await settle(model)
        #expect((model.shown.count, model.passing, model.passingTexts) == (0, 5, 4))
        #expect(RoutinesText.noName(with: "zq", among: model.passing) == "No name contains “zq”. Names searched: 5")
        #expect(RoutinesText.noText(with: "zq", among: model.passingTexts) == "No text contains “zq”. Texts searched: 4")
    }

    @Test func onlyTheLastWordCounts() async {
        let source = Source()
        source.hits = ["b": [RoutineSearch.Hit(id: ListedRoutines.id("sealed"), line: 1, excerpt: "b", count: 1)]]
        let model = await loaded(source)
        for word in ["o", "or", "b"] { model.typed = word }
        await settle(model)
        #expect(source.searched == ["b"] && model.hits.count == 1)
    }

    /// The rows of the first change are never shown.
    @Test func anotherOrderAtOnceKeepsTheSearchOfTexts() async {
        let source = Source(), model = await loaded(source)
        model.typed = "orders"
        model.order = .name
        await settle(model)
        #expect(source.searched == ["orders"] && model.textSearch == .done)
    }

    @Test func textsThatAreNotThereAreNotSearched() async {
        let source = Source(), model = await loaded(source, texts: .notKept)
        model.typed = "orders"
        await settle(model)
        #expect(source.searched.isEmpty && model.textSearch == .idle)
        #expect(names(model) == ["sync_orders"])
        #expect(RoutinesText.whyNoTexts(.notKept) != nil)
        for texts in [RoutinesModel.Texts.kept, .production] { #expect(RoutinesText.whyNoTexts(texts) == nil) }
    }

    /// A tab behind another one loads no other list.
    @Test func whatWasFoundInTheTextsCanBeForgottenAtOnce() async {
        let source = Source()
        source.hits = ["orders": [RoutineSearch.Hit(id: ListedRoutines.id("daily_mail"), line: 1, excerpt: "FROM orders", count: 1)]]
        let model = await loaded(source)
        model.typed = "orders"
        await settle(model)
        #expect(model.hits.count == 1)
        model.forgetHits()
        #expect(model.hits.isEmpty && model.textSearch == .idle)
        #expect(names(model) == ["sync_orders"] && model.typed == "orders")
    }

    @Test func aLongListIsFilteredByNameAndTable() async throws {
        let model = await loaded(Source(ListedRoutines.many(5_000), views: []))
        let list = try #require(model.list)
        #expect(list.count == 5_000 && model.shown.count == 5_000)
        model.typed = "import_orders"
        await settle(model)
        #expect(!model.shown.isEmpty && model.shown.count < 1_000)
        model.show(table: ListedRoutines.table("table_7"))
        await settle(model)
        #expect(!model.shown.isEmpty && model.shown.count < 100)
        model.filter = .textNotRead
        await settle(model)
        #expect(model.shown.count == list.unread)
    }

    // MARK: Loading

    @Test func theListIsLoadedOncePerReading() async {
        let source = Source(), model = await loaded(source)
        await model.load(key())
        #expect(source.loads == 1)
        source.catalog = ListedRoutines.catalog(Array(ListedRoutines.shop.prefix(2)))
        await model.load(key(1))
        await settle(model)
        #expect(source.loads == 2 && names(model) == ["close_month", "add_customer"])
    }

    @Test func aCancelledLoadIsMadeUpFor() async {
        let source = Source(), model = RoutinesModel(work: source.work)
        let catalog = source.catalog
        source.catalog = nil
        await model.load(key())
        let cancelled = Task { await model.load(key(1)) }
        cancelled.cancel()
        await cancelled.value
        source.catalog = catalog
        await model.load(key())
        #expect(model.list?.count == 5)
    }

    @Test func aFailureOfTheStoreIsTriedAgain() async {
        let source = Source()
        source.failure = Refused()
        let model = await loaded(source)
        guard case .failed = model.state else {
            Issue.record("The list was not said to have failed.")
            return
        }
        source.failure = nil
        await model.load(key())
        #expect(model.list?.count == 5)
    }

    @Test func aClosedTabForgetsWhatItShowed() async {
        let model = await loaded(Source())
        (model.typed, model.filter) = ("orders", .buildsStatements)
        model.reset()
        await settle(model)
        #expect(model.list == nil && model.shown.isEmpty && model.typed.isEmpty && model.filter == .all)
    }

    // MARK: Texts that are not kept

    @Test func turningTextsOffSaysThatTheyAreDeleted() async {
        let source = Source(), model = await loaded(source, texts: .notKept)
        #expect(model.deleted == .erased)
        let off = "This connection does not keep the text of functions, procedures and triggers."
        // True also of a connection that never had any.
        #expect(RoutinesText.deleted(.erased) == off + " None is stored now.")
        // Parts that can be left are not called deleted.
        for left in [BerryStore.DeletedContent.waiting, .fileTooLarge] {
            #expect(RoutinesText.deleted(left).contains("can still be in BerryDB's data file"))
        }
        #expect(RoutinesText.deleted(nil) == off)

        let kept = await loaded(source)
        #expect(kept.deleted == nil && source.asksForDeleted == 1)
    }

    @Test func rewritingTheFileSaysHowItEnded() async {
        let source = Source()
        source.deleted = .fileTooLarge
        source.rewrites = [.success(true), .failure(BerryStore.NotEnoughSpace(neededBytes: 200 << 20)), .failure(Refused()), .success(false)]
        let model = await loaded(source, texts: .notKept)
        #expect(RoutinesText.rewritePause.contains("pause for some seconds"))
        await model.rewriteFile()
        #expect(model.rewrite == .gaveWay && model.deleted == .fileTooLarge)
        await model.rewriteFile()
        #expect(model.rewrite == .needsSpace(200 << 20))
        await model.rewriteFile()
        #expect(model.rewrite == .failed)
        source.deleted = .erased
        await model.rewriteFile()
        #expect(model.rewrite == .idle && model.deleted == .erased)
    }

    // MARK: The rest

    @Test func readingTheRestSaysWhatItSends() async throws {
        let lacking = (0..<7).map { ListedRoutines.routine(ListedRoutines.id("p\($0)"), gaps: [.notReadYet]) }
        // The server refused this one, and one statement more would not help.
        let refused = ListedRoutines.routine(ListedRoutines.id("refused"), gaps: [.missingRight(nil)])
        let source = Source(ListedRoutines.shop + lacking + [refused])
        var work = source.work
        let (steps, tell) = AsyncStream.makeStream(of: Void.self)
        work.readRest = { routines, progress in
            source.asked = routines
            await progress(.details(done: 3, total: 7))
            tell.yield()
            try? await Task.sleep(for: .seconds(60))
            return Task.isCancelled ? .cancelled : .read(isComplete: true)
        }
        let model = RoutinesModel(work: work)
        await model.load(key())
        #expect(model.list?.withoutDetails == lacking.map(\.id))
        let details = "Details are the tables and columns that the server finds in each text."
        #expect(RoutinesText.rest(7) == "Details not read yet: 7. \(details) BerryDB would send at least one statement for each.")

        let reading = Task { await model.readRest() }
        for await _ in steps { break }
        #expect(source.asked == lacking.map(\.id))
        #expect(model.isReadingRest && model.restStep == .details(done: 3, total: 7))
        #expect(RoutinesText.progress(model.restStep) == "Details read: 3 of 7")
        model.stop()
        await reading.value
        #expect(!model.isReadingRest && model.restOutcome == .cancelled)
    }

    /// Its outcome is about a connection that the tab does not show any more.
    @Test func aReadingThatOutlivesTheTabSaysNothing() async {
        let source = Source([ListedRoutines.routine(ListedRoutines.id("p"), gaps: [.notReadYet])])
        var work = source.work
        let (begun, tell) = AsyncStream.makeStream(of: Void.self), end = HeldStatement()
        work.readRest = { _, progress in
            tell.yield()
            await end.hold("details")
            await progress(.details(done: 1, total: 1))
            return .failed(.connectionFailed)
        }
        let model = RoutinesModel(work: work)
        await model.load(key())
        let reading = Task { await model.readRest() }
        for await _ in begun { break }
        model.reset()
        #expect(!model.isReadingRest)
        end.release()
        await reading.value
        #expect(model.restOutcome == nil && model.restStep == nil && !model.isReadingRest)
    }

    // MARK: Nothing to list

    @Test func theThreeEmptyStatesDiffer() {
        let read = StoredSchemaPanel.checked.status
        let states = [
            RoutinesText.notRead(read), RoutinesText.none(.postgres, readAt: ListedRoutines.readAt),
            RoutinesText.none(.sqlite, readAt: ListedRoutines.readAt),
        ]
        #expect(Set(states.map(\.title)).count == 3 && Set(states.map(\.detail)).count == 3)
        #expect(states[2].detail.hasPrefix("SQLite has triggers and no stored functions or procedures."))
        // What is in the way of the tables is in the way here too.
        let unread = StoredSchemaPanel.showing().status
        #expect(RoutinesText.notRead(unread).title == unread.title)
    }

    /// The words of an error can quote a value.
    @Test func aFailureShowsNoWordsOfTheServer() {
        var refusal = ServerErrorFields()
        refusal.isRefusal = true
        let errors: [any Error] = [
            DriverError.queryFailed(message: "value zqsecret", code: 1), DriverError.connectionLost("host zqsecret"),
            DriverError.queryFailed(message: "table zqsecret", code: 2, fields: refusal), Refused(),
            // Drivers tell the end of a wait for the network in words alone.
            DriverError.connectionFailed("host zqsecret timed out"),
        ]
        let said = errors.map(RoutinesText.failure)
        #expect(said.filter { $0.isEmpty || $0.contains("zqsecret") }.isEmpty)
        #expect(Set(said).count == 4)
        #expect(said.last?.hasSuffix("the server did not answer in time.") == true)
    }

    // MARK: The assistant

    @Test func factsHoldCountsAlone() async {
        let model = await loaded(Source())
        model.typed = "zqtyped"
        await settle(model)
        let facts = model.facts.joined(separator: " ")
        for number in ["In the list: 5.", "Build statements while they run: 1.", "Text not read: 1."] { #expect(facts.contains(number)) }
        #expect(ListedRoutines.shop.filter { facts.contains($0.id.name) }.isEmpty)
        #expect(!facts.contains("zqtyped") && !facts.contains("shop"))
        #expect(RoutinesModel().facts.count == 1)
    }

    // MARK: Production

    @Test func productionReadsOnlyWhenAsked() async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        for statement in [
            "CREATE TABLE orders (id INTEGER PRIMARY KEY)", "CREATE TABLE audit_log (order_id INTEGER)",
            "CREATE TRIGGER log_insert AFTER INSERT ON orders BEGIN INSERT INTO audit_log VALUES (NEW.id); END",
        ] {
            try await ComparedShops.run(statement, on: file)
        }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", envColor: "production", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        defer { vm.disconnect() }
        let model = vm.routinesModel, heard = Heard(), sessionID = try #require(vm.session?.id)
        await StatementText.$listener.withValue({ heard.add($0) }) {
            await model.load(vm.routinesKey)
            #expect(model.list == nil && vm.productionRoutinesOffer?.hasDetails == false)
            #expect(heard.texts.isEmpty, "\(heard.texts)")

            vm.productionRoutines.start(details: false)
            await vm.productionRoutines.check.task?.value
            #expect(!heard.texts.isEmpty)
        }
        #expect(vm.productionRoutines.check.hasResult && vm.productionRoutines.check.failure == nil)
        await model.load(vm.routinesKey)
        await settle(model)
        #expect(names(model) == ["log_insert"])

        // Its text is found, in memory alone.
        model.typed = "audit_LOG"
        await settle(model)
        #expect(model.hits.map(\.id.name) == ["log_insert"] && model.textSearch == .done)
        #expect(model.shown.isEmpty && model.hits.first?.excerpt.contains("INSERT INTO audit_log") == true)
        #expect(!model.facts.joined().contains("audit") && !model.facts.joined().contains("log_insert"))
        #expect(try vm.store?.fetchForTesting("SELECT 1 FROM schema_routine").isEmpty == true)
        // Nothing of it is stored.
        #expect(try vm.store?.schemaGraphState(profileID: profile.id)?.routinesFrom == nil)

        vm.disconnect()
        #expect(vm.productionRoutines.catalog(of: sessionID) == nil && !vm.productionRoutines.check.hasResult)
        #expect(model.list == nil && model.hits.isEmpty)
    }

    /// The line says what the button sends, so it sends that and no list and no
    /// text again.
    @Test func theRestOfProductionIsAskedForAlone() async throws {
        let session = UUID(), heard = Heard(), server = Source()
        let first = ListedRoutines.catalog(ListedRoutines.shop + [ListedRoutines.routine(ListedRoutines.id("p"), gaps: [.notReadYet])])
        let whole = ListedRoutines.catalog(ListedRoutines.shop)
        server.failure = DriverError.connectionLost("gone")
        let routines = ProductionRoutines { request, _ in
            switch request {
            case .all(let details):
                heard.add("all \(details)")
                return (session, first)
            case .rest(let known):
                heard.add("rest \(known.detailsNotRead.map(\.name))")
                if let failure = server.failure { throw failure }
                return (session, whole)
            }
        }
        // Nothing is held that it could be added to.
        routines.readRest()
        #expect(!routines.check.isReading)
        routines.start(details: false)
        await routines.check.task?.value
        #expect(!routines.hasDetails && routines.catalog(of: session)?.detailsNotRead.count == 1)

        routines.readRest()
        #expect(routines.check.isReading && routines.check.hasResult)
        await routines.check.task?.value
        #expect(routines.check.failure != nil && !routines.hasDetails)
        #expect(routines.catalog(of: session)?.detailsNotRead.count == 1)
        server.failure = nil
        routines.readRest()
        await routines.check.task?.value
        #expect(routines.check.failure == nil && routines.hasDetails)
        #expect(routines.catalog(of: session)?.detailsNotRead.isEmpty == true)
        #expect(heard.texts == ["all false", "rest [\"p\"]", "rest [\"p\"]"])
    }

    @Test func whatIsSentIsSaidBeforeAnyOfIt() {
        let each = "“Read Once” sends one statement for each of them."
        // MariaDB has the same driver.
        #expect(RoutinesText.aboutOnce(.mysql, hasDetails: false).contains(each))
        for driver in [DriverID.postgres, .sqlite, .sqlserver] {
            #expect(!RoutinesText.aboutOnce(driver, hasDetails: driver == .sqlserver).contains(each))
        }
        // The list needs the names of the tables and views, and the details of
        // one routine can take several statements.
        let asked = RoutinesText.aboutOnce(.sqlserver, hasDetails: true)
        #expect(asked.first?.contains("reads the catalog one time: tables and views, functions, procedures and triggers, and their texts.") == true)
        #expect(asked.contains(
            "“Read Once with Details” also sends at least one statement for each function, procedure and trigger."
                + " Details are the tables and columns that the server finds in each text."
        ))
        // Without that button nothing speaks of details.
        #expect(!RoutinesText.aboutOnce(.postgres, hasDetails: false).joined().contains("etails"))
    }

    @Test func aStoppedReadingOfProductionGivesNothing() async throws {
        let (begun, tell) = AsyncStream.makeStream(of: Void.self)
        let routines = ProductionRoutines { _, progress in
            await progress(.texts(done: 1, total: 9))
            tell.yield()
            try? await Task.sleep(for: .seconds(60))
            return (UUID(), ListedRoutines.catalog(ListedRoutines.shop))
        }
        routines.start(details: true)
        let reading = try #require(routines.check.task)
        for await _ in begun { break }
        #expect(routines.check.isReading && routines.step == .texts(done: 1, total: 9))
        routines.stop()
        await reading.value
        #expect(!routines.check.isReading && routines.step == nil && !routines.check.hasResult && routines.check.failure == nil)
        // The next reading sends no statement that nobody asked for.
        #expect(!routines.hasDetails)
    }

    @Test func aReadingStoppedBeforeItsTurnAsksNothing() async throws {
        let heard = Heard()
        let routines = ProductionRoutines { _, _ in
            heard.add("read")
            return (UUID(), ListedRoutines.catalog(ListedRoutines.shop))
        }
        routines.start(details: false)
        let reading = try #require(routines.check.task)
        routines.stop()
        await reading.value
        #expect(heard.texts.isEmpty && !routines.check.isReading && !routines.check.hasResult)
        // The next press reads.
        routines.start(details: false)
        await routines.check.task?.value
        #expect(heard.texts == ["read"] && routines.check.hasResult)
    }
}
