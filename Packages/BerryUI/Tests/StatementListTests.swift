import AppKit
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the model asked for, and what it is answered.
@MainActor
private final class Record {
    var asked: [String] = []
    var failure: (any Error)?
    var reading: StatementReading?
    var plan: Result<RawPlan, any Error> = .failure(StatementPlanRefused.lacksValues)
    var plansMade = 0
    /// Called when a read begins.
    var onLoad: () -> Void = {}

    func model(_ dialect: any SQLDialect = PostgresDialect(), driver: DriverID = .postgres) -> StatementListModel {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "Shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true), dialect: dialect,
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
        return StatementListModel(
            statistics: dialect.statementStatistics,
            load: { order, isAscending, limit in
                self.asked.append("\(order) \(isAscending ? "up" : "down") \(limit)")
                self.onLoad()
                if let failure = self.failure { throw failure }
                if let reading = self.reading { return reading }
                return .listing(StatementListTests.listing(order: order, limit: limit))
            },
            planned: { PlanResult(statement: $0, session: session) },
            makePlan: { statement, _ in
                self.plansMade += 1
                let raw = try self.plan.get()
                return (raw, await PlanResult.read(raw, statement: statement.text, objects: [], driver: driver))
            }
        )
    }
}

@MainActor
@Suite("Costly statements tab")
struct StatementListTests {
    nonisolated private static let texts: [(String, Double, Double, Double, Bool)] = [
        ("SELECT o.*, c.name FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.status = $1 ORDER BY o.created_at DESC LIMIT $2", 48_210, 1_932.4, 482_100, false),
        ("SELECT date_trunc($1, created_at) AS month, sum(total) FROM orders GROUP BY 1 ORDER BY 1", 12, 604.8, 288, false),
        ("SELECT * FROM products WHERE sku = $1", 2_904_113, 311.2, 2_904_002, false),
        ("SELECT c.relname FROM pg_catalog.pg_class c WHERE c.relkind = $1", 940, 42.6, 71_440, true),
        ("UPDATE stock SET quantity = quantity - $1 WHERE product_id = $2", 48_002, 38.9, 48_002, false),
    ]

    nonisolated static func listing(
        order: StatementOrder = .total, limit: Int = 100, privilege: String? = nil, isPaused: Bool = false,
        of own: [CostlyStatement]? = nil
    ) -> StatementListing {
        var request = StatementRequest(database: "shop")
        (request.order, request.limit) = (order, limit)
        let statements = texts.enumerated().map { place, text in
            CostlyStatement(
                id: place, key: "\(place)", text: text.0, source: text.0, isSourceCut: false, database: "shop", login: "web",
                runs: text.1, total: text.2, average: text.2 / text.1, rows: text.3, isSystem: text.4
            )
        }
        return StatementListing(
            statements: own ?? statements, available: 312, since: Date(timeIntervalSince1970: 1_750_000_000), isPaused: isPaused,
            isFull: isPaused, missingPrivilege: privilege, login: "web", request: request, readAt: Date(timeIntervalSince1970: 1_750_400_000)
        )
    }

    private func loaded(_ record: Record) async -> StatementListModel {
        let model = record.model()
        model.reload()
        await model.waitForLoad()
        return model
    }

    // MARK: The list

    @Test func theFirstReadTakesTheMostCostlyOnesAndHidesTheServersOwn() async {
        let record = Record()
        let model = await loaded(record)
        #expect(record.asked == ["total down 100"])
        #expect(model.shown.count == 4 && model.hiddenCount == 1)
        #expect(model.hasMore)

        model.hidesSystem = false
        #expect(model.shown.count == 5 && model.hiddenCount == 0 && model.hiddenShare == 0)
        model.search = " ORDERS "
        #expect(model.shown.map(\.id) == [0, 1])
        #expect(record.asked.count == 1)
    }

    /// 42.6 of 2,929.9 seconds. A costly read of another program can be hidden.
    @Test func theNoteSaysWhatIsHiddenAndHowMuchItCost() async {
        let model = await loaded(Record())
        #expect(abs(model.hiddenShare - 0.01454) < 0.0001)
        let note = StatementListText.hiddenNote(model.hiddenCount, share: model.hiddenShare)
        #expect(note.hasPrefix(StatementListText.hidden(1)) && note.contains(PlanNumberText.share(0.01)))
        // The kinds are behind a button, since the pane can be narrow.
        #expect(!note.contains(StatementListText.system()))

        // What the search leaves out is not hidden.
        model.search = "stock"
        #expect(model.shown.count == 1 && model.hiddenCount == 1 && model.hiddenShare < 0.02)
    }

    /// The narrowest pane has 320 points. The margins, the icon, the button for
    /// the kinds and the gaps take 96 of them, the edges of the other button 18.
    @Test(arguments: ["en", "vi"])
    func theNoteTakesThreeLinesAtMost(language: String) throws {
        let bundle = try PlanPicture.bundle(language)
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        func size(_ words: String, _ font: NSFont, width: CGFloat) -> CGSize {
            let room = CGSize(width: width, height: 10_000)
            return (words as NSString).boundingRect(with: room, options: .usesLineFragmentOrigin, attributes: [.font: font]).size
        }
        let font = NSFont.preferredFont(forTextStyle: .caption1)
        let button = size(text("Show Them"), .systemFont(ofSize: NSFont.smallSystemFontSize), width: 10_000).width
        let note = StatementListText.hiddenNote(100, share: 1, text)
        let height = size(note, font, width: 320 - 96 - 18 - button).height
        #expect(height < size("A", font, width: 10_000).height * 3.5, "\(note)")
    }

    /// It has no text, so it stays out of what can be selected, opened and
    /// planned, whatever is searched for or hidden.
    @Test func theRemainderIsNoRowOfTheList() async throws {
        let record = Record()
        var listing = Self.listing()
        listing.remainder = StatementRemainder(runs: 1_200, total: 3.5, rows: nil)
        record.reading = .listing(listing)
        let model = await loaded(record)
        model.hidesSystem = false
        #expect(model.shown == listing.statements && model.listing?.remainder?.runs == 1_200)
        let words = StatementListText.remainder(try #require(model.listing?.remainder))
        #expect(words.contains(StatementListText.count(1_200)) && words.contains(StatementListText.time(3.5)))
        #expect(!words.contains(StatementListText.title(of: .rows)))
    }

    @Test func anEmptyListSaysWhetherStatementsAreHidden() {
        let none = StatementListText.empty(hidden: 0, source: "Query Store")
        let one = StatementListText.empty(hidden: 1, source: "Query Store")
        #expect(none.title != one.title && none.detail == "Query Store")
        #expect(one.detail == StatementListText.hidden(1))
        #expect(StatementListText.hidden(1) == L("1 system statement hidden"))
        #expect(StatementListText.hidden(2) == L("\(2) system statements hidden"))
    }

    /// The first ones by another column can be ones that were not read.
    @Test func anotherOrderAndMoreStatementsComeFromTheServer() async {
        let record = Record()
        let model = await loaded(record)
        model.sort(by: .runs, isAscending: false)
        await model.waitForLoad()
        model.sort(by: .runs, isAscending: false)
        model.readMore()
        await model.waitForLoad()
        #expect(record.asked == ["total down 100", "runs down 100", "runs down 500"])
        #expect(!model.hasMore)
    }

    /// The wish of a click during a read is read after it, and once.
    @Test func aClickDuringAReadIsNotLost() async {
        let record = Record()
        let model = record.model()
        record.onLoad = {
            guard record.asked.count == 1 else { return }
            model.sort(by: .rows, isAscending: true)
            model.sort(by: .average, isAscending: true)
        }
        model.reload()
        await model.waitForLoad()
        #expect(record.asked == ["total down 100", "average up 100"])
        #expect(model.listing?.request.order == .average)
    }

    @Test func aTabShownAgainDuringItsFirstReadReadsOnce() async {
        let record = Record()
        let model = record.model()
        model.loadIfNeeded()
        record.onLoad = { model.loadIfNeeded() }
        await model.waitForLoad()
        model.loadIfNeeded()
        await model.waitForLoad()
        #expect(record.asked == ["total down 100"])
    }

    @Test func aFailedReadKeepsTheListAndSaysWhy() async {
        let record = Record()
        let model = await loaded(record)
        model.selection = 2
        record.failure = DriverError.connectionLost("reset")
        model.reload()
        await model.waitForLoad()
        #expect(model.state == .failed(DriverError.connectionLost("reset").localizedDescription))
        #expect(model.shown.count == 4 && model.selected?.id == 2)
    }

    /// Also when the server answered none of the wishes since.
    @Test func aFailedReadMoreCanBeTriedAgain() async {
        let record = Record()
        let model = await loaded(record)
        record.failure = DriverError.connectionLost("reset")
        model.readMore()
        await model.waitForLoad()
        #expect(model.hasMore)
        record.failure = nil
        model.readMore()
        await model.waitForLoad()
        #expect(record.asked == ["total down 100", "total down 500", "total down 500"])
        #expect(!model.hasMore)
    }

    /// The rows are still in the old one.
    @Test func aFailedSortLeavesTheOrderOfTheList() async {
        let record = Record()
        let model = await loaded(record)
        record.failure = DriverError.connectionLost("reset")
        model.sort(by: .runs, isAscending: true)
        await model.waitForLoad()
        #expect(model.order == .total && !model.isAscending)
        record.failure = nil
        model.sort(by: .runs, isAscending: true)
        await model.waitForLoad()
        #expect(model.order == .runs && record.asked == ["total down 100", "runs up 100", "runs up 100"])
    }

    @Test func theSelectionStaysInItsDatabase() async {
        func statement(_ id: Int, _ database: String) -> CostlyStatement {
            CostlyStatement(
                id: id, key: "same", text: "SELECT a FROM t", source: nil, isSourceCut: false, database: database, login: "web",
                runs: 1, total: 1, average: 1, rows: 1, isSystem: false
            )
        }
        let record = Record()
        record.reading = .listing(Self.listing(of: [statement(0, "shop"), statement(1, "archive")]))
        let model = await loaded(record)
        model.selection = 1
        record.reading = .listing(Self.listing(of: [statement(0, "archive"), statement(1, "shop")]))
        model.reload()
        await model.waitForLoad()
        #expect(model.selected?.database == "archive")
    }

    // MARK: The plan

    private static let rawPlan = RawPlan(
        format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "JSON")],
        rows: [[.json("""
            [{"Plan": {"Node Type": "Index Scan", "Relation Name": "products", "Schema": "public", "Alias": "products",
              "Index Name": "products_sku_key", "Scan Direction": "Forward", "Startup Cost": 0.29, "Total Cost": 8.3,
              "Plan Rows": 1, "Plan Width": 64, "Index Cond": "(products.sku = $1)"}}]
            """)]]
    )

    @Test func aPlanTakesThePlaceOfTheListUntilItIsClosed() async throws {
        let record = Record()
        record.plan = .success(Self.rawPlan)
        let model = await loaded(record)
        model.showPlan(of: model.shown[2])
        await model.waitForPlan()
        guard case .plan? = model.plan?.result.reading else {
            Issue.record("no plan: \(String(describing: model.plan?.result.reading))")
            return
        }
        #expect(model.plan?.buffer.state == .complete)
        model.closePlan()
        #expect(model.plan == nil && model.shown.count == 4)
    }

    /// PostgreSQL can run a function of whoever wrote the statement for it.
    @Test(arguments: ["batch", nil] as [String?])
    func thePlanOfAStatementOfAnotherLoginIsAskedAbout(login: String?) async {
        let record = Record()
        record.plan = .success(Self.rawPlan)
        record.reading = .listing(Self.listing(of: [
            CostlyStatement(
                id: 0, key: "0", text: "SELECT f()", source: "SELECT f()", isSourceCut: false, database: "shop", login: login,
                runs: 1, total: 1, average: 1, rows: 1, isSystem: false
            ),
        ]))
        let model = await loaded(record)
        model.showPlan(of: model.shown[0])
        await model.waitForPlan()
        #expect(record.plansMade == 0 && model.plan == nil && model.unanswered == model.shown[0])

        model.showPlan(of: model.shown[0], isConfirmed: true)
        await model.waitForPlan()
        #expect(record.plansMade == 1 && model.plan != nil && model.unanswered == nil)
    }

    @Test func aStatementWithoutAPlanSaysWhy() async throws {
        let record = Record()
        let model = await loaded(record)
        let reasons: [any Error] = [StatementPlanRefused.lacksValues, StatementPlanRefused.notUnderstood, SidePlanRefused.statement]
        for reason in reasons {
            record.plan = .failure(reason)
            model.showPlan(of: model.shown[0])
            await model.waitForPlan()
            guard case .failed(let message)? = model.plan?.buffer.state else {
                Issue.record("the plan did not fail")
                return
            }
            let text = try #require(StatementListText.refusal(reason))
            #expect(message == text)
        }
    }

    /// The server plans a statement of somebody else, with its values.
    @Test(arguments: [
        (DriverError.queryFailed(message: "Incorrect DATE value: 'ann@example.com'", code: 1525), "1525"),
        (.queryFailed(message: "invalid input syntax: \"ann@example.com\"", code: nil, fields: sqlState("22P02")), "22P02"),
    ])
    func anErrorOfTheServerIsShownWithoutItsMessage(error: DriverError, code: String) async {
        let record = Record()
        record.plan = .failure(error)
        let model = await loaded(record)
        model.showPlan(of: model.shown[0])
        await model.waitForPlan()
        guard case .failed(let message)? = model.plan?.buffer.state else {
            Issue.record("the plan did not fail")
            return
        }
        #expect(message.contains(code) && !message.contains("ann"), "\(message)")
        #expect(model.plan?.buffer.failure?.message.contains("ann") != true)
    }

    nonisolated private static func sqlState(_ code: String) -> ServerErrorFields {
        var fields = ServerErrorFields()
        fields.code = code
        return fields
    }

    // MARK: The texts of the server

    /// They can hold data values.
    @Test func aStatementOpenedFromTheListIsNotStoredBeforeItIsChanged() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        #expect(!viewModel.statementListSupported)
        viewModel.openServerStatement("SELECT ${1:a} FROM orders")
        guard case .editor(let document)? = viewModel.activeTab else {
            Issue.record("no editor")
            return
        }
        #expect(document.text == "SELECT ${1:a} FROM orders")
        let stored = { try BerryStore(path: store.path).editorSessions(profileID: nil).map(\.text) }
        #expect(!viewModel.persistEditor(document))
        #expect(try stored().isEmpty)
        #expect(try BerryStore(path: store.path).recentWorkspaceActions(profileID: nil).allSatisfy { !$0.description.contains("orders") })
        document.text = "SELECT 1"
        #expect(viewModel.persistEditor(document))
        #expect(try stored() == ["SELECT 1"])
    }

    // MARK: Words

    @Test func everyMissingSourceAndRefusalIsExplainedInBothLanguages() throws {
        let english = try PlanPicture.bundle("en"), vietnamese = try PlanPicture.bundle("vi")
        func words(_ bundle: Bundle) -> [String] {
            func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
            var words: [String] = []
            for engine in [DriverID.postgres, .mysql, .sqlserver] {
                for state in StatementSourceState.allCases {
                    let missing = StatementSourceMissing(state: state, database: "shop", privilege: "P", login: "web", version: nil)
                    let texts = StatementListText.missing(missing, source: "SOURCE", engine: engine, text)
                    words += [texts.title, texts.detail]
                }
            }
            let refusals: [any Error] = [
                StatementPlanRefused.lacksValues, StatementPlanRefused.cutOff, StatementPlanRefused.noPlan, StatementPlanRefused.notKept,
                StatementPlanRefused.notUnderstood, SidePlanRefused.statement, SidePlanRefused.noConnection, DriverError.queryFailed(message: "", code: 1525),
            ]
            let nameless = StatementSourceMissing(state: .needsPrivilege, database: "shop", privilege: "P", login: nil, version: nil)
            words.append(StatementListText.missing(nameless, source: "SOURCE", engine: .mysql, text).detail)
            words += [StatementListText.question(text).title, StatementListText.question(text).detail]
            words.append(StatementListText.paused("SOURCE", isFull: false, text))
            words.append(StatementListText.paused("SOURCE", isFull: true, text))
            words += [StatementListText.hiddenNote(1, share: 0.2, text), StatementListText.hiddenNote(2, share: 0.2, text)]
            words.append(StatementListText.remainder(StatementRemainder(runs: 5, total: 2, rows: 3), text))
            words.append(StatementListText.remainderReason(text))
            words += [StatementListText.system(text), text("Which statements are hidden"), text("Show Them")]
            return words + refusals.compactMap { StatementListText.refusal($0, text) }
        }
        let first = words(english), second = words(vietnamese)
        #expect(first.count == second.count && first.count == 74)
        for (first, second) in zip(first, second) { #expect(first != second, "\(first)") }
        #expect(first.contains("It lacks P. An administrator can grant it."))
    }

    // MARK: Pictures

    private func view(_ model: StatementListModel, _ driver: DriverID = .postgres) -> StatementListView {
        StatementListView(model: model, driver: driver, onOpen: { _ in }, onClose: {})
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let record = Record()
        let model = await loaded(record)
        try await ViewSnapshot.write("statements-list", size: CGSize(width: 1_100, height: 420), view(model))
        model.selection = 0
        for width in [1_100, 420, 320] {
            try await ViewSnapshot.write("statements-selected-\(width)", size: CGSize(width: width, height: 460), view(model))
        }
        model.search = "nothing like it"
        try await ViewSnapshot.write("statements-no-match", size: CGSize(width: 700, height: 320), looks: [.light], view(model))
        model.search = ""

        var full = Self.listing()
        full.remainder = StatementRemainder(runs: 812_400, total: 96.3, rows: 40_110)
        let crowded = Record()
        crowded.reading = .listing(full)
        let rest = crowded.model(MySQLDialect(), driver: .mysql)
        rest.reload()
        await rest.waitForLoad()
        for width in [1_100, 420, 320] {
            try await ViewSnapshot.write("statements-remainder-\(width)", size: CGSize(width: width, height: 420), view(rest, .mysql))
        }

        record.plan = .success(Self.rawPlan)
        model.showPlan(of: model.shown[2])
        await model.waitForPlan()
        for width in [1_100, 420] {
            try await ViewSnapshot.write("statements-plan-\(width)", size: CGSize(width: width, height: 420), view(model))
        }
        record.plan = .failure(StatementPlanRefused.lacksValues)
        model.showPlan(of: model.shown[0])
        await model.waitForPlan()
        try await ViewSnapshot.write("statements-no-plan", size: CGSize(width: 900, height: 360), looks: [.light], view(model))
        model.closePlan()

        record.reading = .listing(Self.listing(privilege: "pg_read_all_stats", isPaused: true))
        model.reload()
        await model.waitForLoad()
        record.failure = DriverError.connectionLost("The server closed the connection.")
        model.reload()
        await model.waitForLoad()
        for width in [1_100, 420] {
            try await ViewSnapshot.write("statements-notices-\(width)", size: CGSize(width: width, height: 460), view(model))
        }

        let cases: [(any SQLDialect, DriverID, [StatementSourceState])] = [
            (PostgresDialect(), .postgres, [.notLoaded, .notInstalled, .off]),
            (MySQLDialect(), .mysql, [.off, .notGrouped, .needsPrivilege]),
            (SQLServerDialect(), .sqlserver, [.off, .systemDatabase, .needsNewerServer, .needsPrivilege]),
        ]
        for (dialect, driver, states) in cases {
            for state in states {
                let record = Record()
                let privilege = state == .needsPrivilege ? dialect.statementStatistics?.privilege : nil
                record.reading = .missing(StatementSourceMissing(
                    state: state, database: "shop", privilege: privilege, login: "web", version: nil
                ))
                let model = record.model(dialect, driver: driver)
                model.reload()
                await model.waitForLoad()
                try await ViewSnapshot.write(
                    "statements-missing-\(driver.rawValue)-\(state.rawValue)", size: CGSize(width: 620, height: 400), looks: [.light],
                    view(model, driver)
                )
                // The states with a statement to copy have three actions.
                guard state == .notInstalled || state == .needsPrivilege else { continue }
                for width in [420, 320] {
                    try await ViewSnapshot.write(
                        "statements-missing-\(driver.rawValue)-\(state.rawValue)-\(width)", size: CGSize(width: width, height: 460),
                        looks: [.light], view(model, driver)
                    )
                    try await ViewSnapshot.write(
                        "statements-missing-\(driver.rawValue)-\(state.rawValue)-\(width)-low", size: CGSize(width: width, height: 260),
                        looks: [.light], view(model, driver)
                    )
                }
            }
        }
    }
}
