import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// What the comparison of accounts says, and when it asks a server.
@MainActor
@Suite("Comparing the accounts of two connections: the screen", .serialized)
struct AccessCompareTests {
    private typealias Side = SchemaComparison.Side

    private nonisolated static let app = AccountName("app"), report = AccountName("report"), readers = AccountName("readers")
    private nonisolated static let everyone = AccountName("PUBLIC", isEveryone: true)
    private nonisolated static let postgres = AccessScope.Product.postgres(version: 170_002)
    private nonisolated static let mysql = AccessScope.Product.mysql(matchesWildcards: true)
    private nonisolated static let names = AccessCompareNames(source: "Shop dev", target: "Shop live")
    private nonisolated static let day = Date(timeIntervalSince1970: 1_770_000_000)

    // MARK: Readings

    private nonisolated static func read(
        _ product: AccessScope.Product = postgres, _ accounts: [AccountInfo] = [AccountInfo(app)], in memberships: [RoleMembership] = [],
        held: HeldAccess = HeldAccess(), database: String? = "shop", everyoneIsActive: Bool = true
    ) -> AccessRead {
        let listed: String? = switch product {
        case .mysql, .mariadb: nil
        case .postgres, .sqlServer, .azureSQLDatabase: database
        }
        let scope = AccessScope(
            reader: AccountName("reader"), database: listed, everyone: [everyone], everyoneIsActive: everyoneIsActive, product: product
        )
        return AccessRead(
            review: AccessReview(
                listing: AccountListing(scope: scope, accounts: accounts), memberships: memberships, held: held,
                rules: AccessRules(owningCovers: []), riskRules: nil, readAt: day
            ),
            openDatabase: database
        )
    }

    private nonisolated static func holding(_ grants: [HeldGrant]) -> AccessRead { read(postgres, held: HeldAccess(grants: grants)) }

    private nonisolated static func tables(
        _ count: Int, first: String = "orders", to holder: AccountName = app, isGrantable: Bool = false, in database: String = "shop"
    ) -> HeldGrant {
        let object = AccessObject(.table, database: database, schema: "sales")
        return HeldGrant(AccessGrant(holder, ["SELECT"], on: object, isGrantable: isGrantable), count: count, example: first)
    }

    private func compare(_ source: AccessRead, _ target: AccessRead) throws -> AccessCompareResult {
        try AccessCompareResult(source, target, names: Self.names)
    }

    private func lines(_ source: AccessRead, _ target: AccessRead, of name: AccountName = app) throws -> [AccessCompareText.Line] {
        let result = try compare(source, target)
        let row = try #require(result.rows.first { $0.id == name })
        return row.entries.flatMap { AccessCompareText.lines($0, in: result) }
    }

    // MARK: A model on a script

    @MainActor
    private final class Servers {
        /// The sides of each reading, by the name of their connection.
        private(set) var asked: [[Side: String]] = []
        var answers: [String: PairAnswer<AccessRead>] = [:]
        var gate: HoldGate?

        func read(_ sides: AccessCompareModel.Sides) async throws -> [Side: PairAnswer<AccessRead>] {
            asked.append(sides.mapValues(\.name))
            // What it answers is what there was when it was asked.
            let found = sides.compactMapValues { answers[$0.name] }
            await gate?.hold()
            return found
        }
    }

    private nonisolated static func answer(_ read: AccessRead, at date: Date = day) -> PairAnswer<AccessRead> {
        PairAnswer(value: read, failure: nil, readAt: date)
    }

    private nonisolated static func failed(_ reason: String) -> PairAnswer<AccessRead> { PairAnswer(value: nil, failure: reason, readAt: day) }

    private func make(
        _ servers: Servers, _ source: ConnectionProfile = ComparedShops.profile("Shop dev"),
        _ target: ConnectionProfile = ComparedShops.profile("Shop live")
    ) -> AccessCompareModel {
        let choice = PairChoice(source: source.id, profiles: { [source, target] }, isOffered: { _ in true })
        choice.target = target.id
        if servers.answers.isEmpty {
            servers.answers = [
                source.name: Self.answer(Self.read()),
                target.name: Self.answer(Self.read(Self.postgres, [AccountInfo(Self.app), AccountInfo(Self.report)])),
            ]
        }
        return AccessCompareModel(choice: choice) { try await servers.read($0) }
    }

    private static func production(_ name: String) -> ConnectionProfile {
        var profile = ComparedShops.profile(name)
        profile.environment = .production
        return profile
    }

    // MARK: When a server is asked

    @Test func nothingIsReadBeforeThePress() async throws {
        let servers = Servers(), model = make(servers)
        model.followChoice()
        #expect(servers.asked.isEmpty && model.task == nil && model.canCompare)
        model.compare()
        await model.task?.value
        #expect(servers.asked == [[.source: "Shop dev", .target: "Shop live"]])
        let result = try #require(model.result)
        #expect(result.rows.map(\.group) == [.equal, .onlyInTarget] && !model.isRunning)
    }

    @Test func productionIsReadAfterAYesToItsName() async throws {
        let servers = Servers(), model = make(servers, ComparedShops.profile("Shop dev"), Self.production("Shop live"))
        model.compare()
        let question = try #require(model.question)
        // The side that is no production is not named, and waits as well.
        #expect(question.names == ["Shop live"] && servers.asked.isEmpty && !model.isRunning)
        model.question = nil
        #expect(servers.asked.isEmpty)
        model.compare()
        model.confirm(try #require(model.question))
        await model.task?.value
        #expect(servers.asked.count == 1 && model.question == nil && model.result != nil)

        // Each time again, and only for the side that is read.
        model.readAgain(.source)
        await model.task?.value
        #expect(model.question == nil && servers.asked.last == [.source: "Shop dev"])
        model.readAgain(.target)
        #expect(model.question?.names == ["Shop live"] && servers.asked.count == 2)
    }

    @Test func bothProductionSidesAreNamed() throws {
        let servers = Servers(), model = make(servers, Self.production("Shop dev"), Self.production("Shop live"))
        model.compare()
        let question = try #require(model.question)
        #expect(question.names == ["Shop dev", "Shop live"] && servers.asked.isEmpty)
        let text = AccessCompareText.aboutProduction(question.names)
        #expect(text.hasPrefix("Labelled Production: “Shop dev”, “Shop live”."))
        #expect(text.contains("until this tab closes") && !text.contains("until the connection closes"))
    }

    @Test func swappedSidesAskNoServer() async throws {
        let servers = Servers(), model = make(servers)
        model.compare()
        await model.task?.value
        model.choice.swap()
        #expect(!model.isOfChoice)
        model.followChoice()
        #expect(model.isOfChoice && model.shown == nil && model.isComparing)
        await model.task?.value
        let result = try #require(model.result)
        #expect(result.names == AccessCompareNames(source: "Shop live", target: "Shop dev"))
        #expect(result.rows.map(\.group) == [.equal, .onlyInSource])
        #expect(servers.asked.count == 1 && !model.isRunning)
    }

    /// The result of two connections is not shown below the name of a third.
    @Test func anotherConnectionHidesTheResult() async throws {
        let one = ComparedShops.profile("Shop dev"), other = ComparedShops.profile("Shop live"), third = ComparedShops.profile("Shop test")
        let servers = Servers()
        servers.answers = ["Shop dev": Self.answer(Self.read()), "Shop live": Self.answer(Self.read()), "Shop test": Self.failed("gone")]
        let choice = PairChoice(source: one.id, profiles: { [one, other, third] }, isOffered: { _ in true })
        choice.target = other.id
        let model = AccessCompareModel(choice: choice) { try await servers.read($0) }
        model.compare()
        await model.task?.value
        choice.target = third.id
        model.followChoice()
        #expect(!model.isOfChoice && servers.asked.count == 1)
        model.readAgain(.target)
        #expect(servers.asked.count == 1)
        model.compare()
        #expect(model.kept.isEmpty)
        await model.task?.value
        #expect(model.kept[.target]?.name == "Shop test" && model.result == nil)
        choice.target = one.id
        #expect(!model.canCompare && model.isSameConnection)
    }

    @Test func aStopKeepsWhatWasReadBefore() async throws {
        let servers = Servers(), model = make(servers), gate = HoldGate()
        model.compare()
        await model.task?.value
        servers.gate = gate
        servers.answers["Shop live"] = Self.answer(Self.read())
        model.compare()
        await gate.waitUntilHeld()
        let late = try #require(model.task)
        #expect(model.reading == [.source, .target] && !model.canCompare)
        model.stop()
        #expect(!model.isRunning)
        await gate.release()
        await late.value
        #expect(model.result?.rows.count == 2)
    }

    @Test func aStopBeforeTheReadingBeganAsksNothing() async throws {
        let servers = Servers(), model = make(servers)
        model.compare()
        let reading = try #require(model.task)
        model.stop()
        await reading.value
        #expect(servers.asked.isEmpty && !model.isRunning && model.kept.isEmpty)
    }

    @Test func aClosedTabTakesNoLateAnswer() async throws {
        let servers = Servers(), model = make(servers), gate = HoldGate()
        servers.gate = gate
        model.compare()
        await gate.waitUntilHeld()
        let late = try #require(model.task)
        model.close()
        #expect(late.isCancelled)
        await gate.release()
        await late.value
        #expect(model.kept.isEmpty && model.shown == nil && !model.isRunning)
    }

    // MARK: One side fails

    @Test func aSideThatFailsIsNoDifference() async throws {
        let servers = Servers()
        servers.answers = ["Shop dev": Self.answer(Self.read()), "Shop live": Self.failed("The connection to the server was lost.")]
        let model = make(servers)
        model.compare()
        await model.task?.value
        guard case .oneSide(let summary)? = model.shown else {
            Issue.record("the side that was read is not shown")
            return
        }
        #expect(summary.review.listing.accounts.map(\.name) == [Self.app] && model.result == nil)
        #expect(model.kept[.target]?.failure == "The connection to the server was lost." && model.kept[.target]?.read == nil)

        // The other side alone is read again, and then both are compared.
        servers.answers["Shop live"] = Self.answer(Self.read(), at: Self.day.addingTimeInterval(60))
        model.readAgain(.target)
        await model.task?.value
        #expect(servers.asked.last == [.target: "Shop live"] && model.result != nil)
        #expect(model.kept[.source]?.readAt == Self.day && model.kept[.target]?.readAt == Self.day.addingTimeInterval(60))
    }

    @Test func aSideThatFailsLaterKeepsItsReading() async throws {
        let servers = Servers(), model = make(servers)
        model.compare()
        await model.task?.value
        servers.answers["Shop live"] = Self.failed("The connection to the server was lost.")
        model.readAgain(.target)
        await model.task?.value
        let kept = try #require(model.kept[.target])
        #expect(kept.read != nil && kept.readAt == Self.day && kept.failure == "The connection to the server was lost.")
        #expect(model.result?.rows.count == 2)
    }

    /// What is spoken is how this reading ended, not what an older one gave.
    @Test func eachEndIsSaidOnce() async throws {
        let servers = Servers(), model = make(servers), gate = HoldGate()
        func read() async -> String? {
            model.compare()
            await model.task?.value
            return model.ending?.text
        }
        let first = await read(), turn = model.ending?.turn
        #expect(first == "Accounts and roles that differ: 1 of 2.")

        servers.answers["Shop live"] = Self.failed("gone")
        model.readAgain(.target)
        await model.task?.value
        #expect(model.ending?.text.hasPrefix("“Shop live” could not be read again.") == true && model.ending?.turn != turn)
        // Only the side that was asked.
        model.readAgain(.source)
        await model.task?.value
        #expect(model.ending?.text == "Accounts and roles that differ: 1 of 2.")

        servers.gate = gate
        model.compare()
        await gate.waitUntilHeld()
        model.stop()
        #expect(model.ending?.text == "Stopped")
        servers.gate = nil

        func end(_ one: PairAnswer<AccessRead>, _ other: PairAnswer<AccessRead>) async -> String? {
            let servers = Servers()
            servers.answers = ["Shop dev": one, "Shop live": other]
            let model = make(servers)
            model.compare()
            await model.task?.value
            return model.ending?.text
        }
        let half = await end(Self.answer(Self.read()), Self.failed("gone"))
        #expect(half?.hasPrefix("Only one side was read") == true)
        let none = await end(Self.failed("gone"), Self.failed("gone"))
        #expect(none == "Neither side was read")
        let mixed = await end(Self.answer(Self.read(Self.mysql)), Self.answer(Self.read(.mariadb)))
        #expect(mixed?.hasPrefix("These accounts are not compared. “Shop dev” is MySQL") == true)
    }

    /// An old reading is no proof of how a server is now.
    @Test func whatWasReadApartIsNotCalledTheSame() async throws {
        let servers = Servers()
        servers.answers = ["Shop dev": Self.answer(Self.read()), "Shop live": Self.answer(Self.read())]
        let model = make(servers)
        model.compare()
        await model.task?.value
        #expect(model.result?.isSame == true && model.result?.timing.isEmpty == true)

        func readAgain(_ answer: PairAnswer<AccessRead>) async -> AccessCompareResult? {
            servers.answers["Shop live"] = answer
            model.readAgain(.target)
            await model.task?.value
            return model.result
        }
        let soon = await readAgain(Self.answer(Self.read(), at: Self.day.addingTimeInterval(600)))
        #expect(soon?.isSame == true)
        let after = await readAgain(Self.answer(Self.read(), at: Self.day.addingTimeInterval(601))), late = try #require(after)
        #expect(!late.isSame && late.timing.count == 1 && late.timing[0].hasPrefix("The two sides were not read at the same time"))
        #expect(AccessCompareText.summary(late) == "No account was found to differ, but the two sides were not read at the same time.")
        let ended = await readAgain(Self.failed("gone")), failed = try #require(ended)
        #expect(!failed.isSame && failed.timing.count == 2 && failed.timing[0].hasPrefix("What is compared of “Shop live” was read at "))
        #expect(AccessCompareText.summary(failed) == "No account was found to differ, but “Shop live” could not be read again.")
        #expect(AccessCompareText.symbol(failed) == "exclamationmark.triangle")

        // Both were read together, however long it took.
        servers.answers["Shop dev"] = Self.answer(Self.read(), at: Self.day.addingTimeInterval(9_000))
        servers.answers["Shop live"] = Self.answer(Self.read())
        model.compare()
        await model.task?.value
        #expect(model.result?.isSame == true)
    }

    @Test func mySQLAndMariaDBAreNotCompared() async {
        let servers = Servers()
        servers.answers = ["Shop dev": Self.answer(Self.read(Self.mysql)), "Shop live": Self.answer(Self.read(.mariadb))]
        let model = make(servers)
        model.compare()
        await model.task?.value
        guard case .notComparable(let reason)? = model.shown else {
            Issue.record("the two were compared")
            return
        }
        #expect(reason.contains("“Shop dev” is MySQL and “Shop live” is MariaDB."))
    }

    /// Two accounts of one server see different things there, which is worth
    /// a comparison.
    @Test func twoConnectionsToOneServerAreCompared() async {
        let one = ComparedShops.profile("Shop dev", host: "localhost"), other = ComparedShops.profile("Shop live", host: "localhost")
        let servers = Servers(), model = make(servers, one, other)
        #expect(model.choice.isSameTwice && !model.isSameConnection && model.canCompare)
        model.compare()
        await model.task?.value
        #expect(model.result != nil)
    }

    // MARK: The connections of a reading

    @Test func theConnectionOfAReadingIsClosed() async throws {
        let config = UserAccessCatalog.config()
        let session = Session(
            id: UUID(), profileID: nil, config: config, connection: RecordedConnection(matching: .contains, replies: []),
            capabilities: Capabilities(userManagement: true), dialect: PostgresDialect(), driverDisplayName: "PostgreSQL", tunnel: nil,
            recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let server = RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres)
        let connections = UserAccessCatalog.connections(to: server, named: config.name)
        let read = try await AccessRead.of(session, with: connections)
        #expect(read.openDatabase == "shop" && read.review.listing.accounts.contains { $0.name == Self.app })
        #expect(server.isClosed && !server.statements.isEmpty)

        // Also where nothing could be read.
        let broken = RecordedConnection(matching: .contains, replies: [.fails("rolsuper", with: DriverError.connectionLost("gone"))])
        let others = UserAccessCatalog.connections(to: broken, named: config.name)
        await #expect(throws: (any Error).self) { try await AccessRead.of(session, with: others) }
        #expect(broken.isClosed)

        // And where it was stopped.
        let gate = HoldGate()
        let held = RecordedConnection(matching: .contains, replies: UserAccessCatalog.postgres, hold: { _ in await gate.hold() })
        let pool = UserAccessCatalog.connections(to: held, named: config.name)
        let reading = Task { try await AccessRead.of(session, with: pool) }
        await gate.waitUntilHeld()
        reading.cancel()
        // The connection is still opening, and that goes on to its end.
        await gate.release()
        await #expect(throws: (any Error).self) { try await reading.value }
        #expect(held.isClosed)
        #expect(!held.statements.contains { $0.contains("AS reader") }, "The accounts were asked for after the stop.")
    }

    @Test func theTabHasOneModelUntilItCloses() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openScreen(WorkspaceScreen.accessCompareID)
        let model = try #require(vm.accessCompare)
        vm.openScreen(WorkspaceScreen.accessCompareID)
        #expect(vm.accessCompare === model && vm.tabs.count == 1)
        #expect(!model.canCompare)
        vm.closeTab(id: "tool:\(WorkspaceScreen.accessCompareID)")
        #expect(vm.accessCompare == nil)
        vm.openScreen(WorkspaceScreen.accessCompareID)
        vm.disconnect()
        #expect(vm.accessCompare == nil)
    }

    // MARK: What is said of the whole

    @Test func theSameRightsAreSaidOnlyOfAWholeReading() throws {
        let same = try compare(Self.read(), Self.read())
        #expect(same.isSame && AccessCompareText.symbol(same) == "checkmark.circle")
        #expect(AccessCompareText.summary(same).hasPrefix("No difference was found in what was compared. What was compared: the rights on both servers and in the open database of each. Other databases were not compared."))
        // It names each line that is folded below.
        #expect(same.unchecked.count == 2)
        #expect(AccessCompareText.summary(same).hasSuffix("by the first name. Not checked: Whether a password is empty – both servers; When a password expires – both servers."))
        // The list does not say it a second time.
        #expect(AccessCompareText.method(same) == ["Matched by name. The same name does not have to be the same person."])

        // MySQL reads all of its databases.
        let version = HeldAccess(version: "8.4.11")
        let whole = try compare(Self.read(Self.mysql, held: version), Self.read(Self.mysql, held: version))
        #expect(whole.isSame && !AccessCompareText.summary(whole).contains("Other databases"))

        let gap = AccessGap(.tables, .reason(.tookTooLong))
        let short = try compare(Self.read(), Self.read(Self.postgres, held: HeldAccess(gaps: [gap])))
        #expect(!short.comparison.isClean && short.rows.map(\.group) == [.notCompared])
        #expect(AccessCompareText.summary(short) == "No account was found to differ. That is not certain: see what was not checked. Not certain: 1. The list of accounts says why.")
        let line = try #require(short.unchecked.first { $0.title.contains("Privileges on tables and routines") })
        #expect(line.title.hasSuffix(" – Shop live") && line.text == "Not checked. The server took too long to answer.")
        let lines = short.rows.flatMap(\.entries).flatMap { AccessCompareText.lines($0, in: short) }
        #expect(lines == [.init(
            title: "No difference was found, and not everything could be compared.", details: ["Not checked: Privileges on tables and routines"]
        )])

        let more = try compare(Self.read(), Self.read(Self.postgres, [AccountInfo(Self.app), AccountInfo(Self.report)]))
        #expect(AccessCompareText.summary(more) == "Accounts and roles that differ: 1 of 2." && AccessCompareText.symbol(more) == "pencil.circle")
    }

    @Test func whatEveryoneIsGivenIsNoAccountThatDiffers() throws {
        let given = HeldGrant(AccessGrant(Self.everyone, ["CONNECT"], on: AccessObject(.database, database: "crm")))
        let result = try compare(Self.holding([given]), Self.read())
        #expect(AccessCompareText.summary(result) == "Accounts and roles that differ: 0 of 1. What every account is given is not the same.")
        #expect(AccessCompareText.symbol(result) == "pencil.circle" && result.rows.map(\.group).contains(.onlyInSource) == false)
    }

    /// The accounts are the same, and what they reach can still differ.
    @Test func aDifferenceOfTheServersIsNotCalledTheSame() throws {
        let version = HeldAccess(version: "8.4.11")
        let result = try compare(Self.read(Self.mysql, held: version), Self.read(Self.mysql, held: version, everyoneIsActive: false))
        #expect(result.rows.map(\.group) == [.equal] && result.differenceCount == 0)
        #expect(result.server.count == 1 && result.server.first?.contains("only on “Shop dev”") == true)
        #expect(AccessCompareText.summary(result) == "No account was found to differ. That is not certain: see what differs between the servers.")
    }

    /// Two servers that keep their version back are not known to differ.
    @Test func aVersionThatWasNotGivenIsNoDifference() throws {
        let azure = try compare(Self.read(.azureSQLDatabase), Self.read(.azureSQLDatabase))
        #expect(AccessCompareText.summary(azure) == "No account was found to differ. The versions of the servers were not given, so equal accounts can still reach different things.")
        let known = HeldAccess(version: "16.0.4215.2")
        let half = try compare(Self.read(.sqlServer, held: known), Self.read(.sqlServer))
        #expect(AccessCompareText.summary(half) == "No account was found to differ. The version of “Shop live” was not given, so equal accounts can still reach different things.")
    }

    /// The reason is with the account, and nothing was left unread.
    @Test func anAccountThatIsNotCertainIsCounted() throws {
        let result = try compare(Self.holding([Self.tables(3)]), Self.holding([Self.tables(3, first: "bills")]))
        #expect(result.comparison.isReadInFull && result.rows.map(\.group) == [.notCompared])
        #expect(AccessCompareText.summary(result) == "No account was found to differ. Not certain: 1. The list of accounts says why.")
    }

    @Test func eachGapIsSaidOnce() throws {
        let slow = AccessGap(.files, .reason(.tookTooLong)), kinds = AccessGap(.otherKinds, .notRead)
        let one = HeldAccess(gaps: [slow, kinds, AccessGap(.database("crm"), .notChosen)])
        let other = HeldAccess(gaps: [
            slow, kinds, AccessGap(.database("crm"), .notChosen), AccessGap(.database("hr"), .notChosen),
            AccessGap(.otherDatabases, .reason(.missingRight("VIEW ANY DATABASE"))),
        ])
        let lines = try compare(Self.read(Self.postgres, held: one), Self.read(Self.postgres, held: other)).unchecked
        #expect(lines.filter { $0.title == "Functions that open files of the server – both servers" }.count == 1)
        #expect(lines.filter { $0.title.hasPrefix("Kinds of objects") }.map { $0.title.hasSuffix("both servers") } == [true])
        let databases = lines.filter { $0.title.hasPrefix("Other databases") }.map(\.text)
        #expect(databases.first == "Not checked: crm." && databases.count == 2)
        // The names are not all there are.
        #expect(databases.last?.hasPrefix("Not checked: crm, hr. There can be more.") == true)
        #expect(databases.last?.contains("VIEW ANY DATABASE") == true)
    }

    /// PostgreSQL keeps back what a role leads to, the others whole accounts.
    @Test func whatIsMissingOfTheAccountsIsSaidByEngine() throws {
        let held = HeldAccess(gaps: [AccessGap(.accounts, .reason(.tookTooLong)), AccessGap(.signInRules, .notRead)])
        func titles(_ product: AccessScope.Product) throws -> [String] {
            try compare(Self.read(product, held: held), Self.read(product, held: held)).unchecked.map(\.title)
        }
        #expect(try titles(Self.postgres).prefix(2) == [
            "Which roles an account can give itself – both servers", "Rules for signing in outside the database – both servers",
        ])
        #expect(try titles(.sqlServer).first == "Some accounts – both servers")
        // On MySQL the accounts themselves say from where they sign in.
        #expect(try titles(Self.mysql).contains { $0.hasPrefix("Rules for signing in") } == false)
    }

    @Test func whatNeitherServerSaysStandsBesideNoDifferences() throws {
        let result = try compare(Self.read(), Self.read())
        let line = try #require(result.unchecked.first { $0.title == "Whether a password is empty – both servers" })
        #expect(line.text == "Not known on either server, so it is not compared. Accounts that may sign in with a password on both: 1.")
    }

    @Test func thePlacesAreNamedWithTheirVersion() throws {
        #expect(AccessCompareText.product(Self.read().reading) == "PostgreSQL 17.2")
        #expect(AccessCompareText.product(Self.read(.postgres(version: 90_624)).reading) == "PostgreSQL 9.6.24")
        #expect(AccessCompareText.product(Self.read(.mariadb, held: HeldAccess(version: "11.4.2-MariaDB-log")).reading) == "MariaDB 11.4.2")
        #expect(AccessCompareText.product(Self.read(.mariadb, held: HeldAccess(version: "5.5.5-10.11.6-MariaDB")).reading) == "MariaDB 10.11.6")
        #expect(AccessCompareText.product(Self.read(.sqlServer).reading) == "SQL Server")
        #expect(AccessCompareText.database(Self.read(Self.mysql, database: nil).reading) == "This connection names no database.")

        let older = try compare(Self.read(), Self.read(.postgres(version: 150_004), database: "shop_live"))
        #expect(older.server == ["The servers have different versions (17 and 15). The same privilege can reach further in one of them."])
        // One privilege can reach further in the other release.
        #expect(older.comparison.isClean && !older.isSame && AccessCompareText.symbol(older) == "exclamationmark.triangle")
        #expect(AccessCompareText.summary(older) == "No account was found to differ. That is not certain: see what differs between the servers.")
        #expect(AccessCompareText.method(older).contains("The databases “shop” and “shop_live” are compared as one."))
        let unknown = try compare(Self.read(.sqlServer), Self.read(.sqlServer))
        #expect(unknown.server.first?.hasPrefix("The versions of the servers were not given.") == true && !unknown.isSame)
        #expect(try !compare(Self.read(.azureSQLDatabase), Self.read(.azureSQLDatabase)).isSame)
        func sqlServer(_ version: String) -> AccessRead { Self.read(.sqlServer, held: HeldAccess(version: version)) }
        #expect(AccessCompareText.product(sqlServer("16.0.4215.2").reading) == "SQL Server 2022 (16)")
        #expect(AccessCompareText.product(sqlServer("99.0.1").reading) == "SQL Server 99.0.1")
        let upgraded = try compare(sqlServer("15.0.2000.5"), sqlServer("16.0.4215.2"))
        #expect(upgraded.server.first?.hasPrefix("The servers have different versions (2019 (15) and 2022 (16)).") == true)
        #expect(try compare(sqlServer("16.0.1000.6"), sqlServer("16.0.4215.2")).isSame)
    }

    /// Only where the owner is an administrator does the trust lead further.
    @Test func aTrustedDatabaseIsALineOfTheServer() throws {
        func result(_ source: [TrustedDatabase], _ target: [TrustedDatabase], gaps: [AccessGap] = []) throws -> [String] {
            let one = Self.read(.sqlServer, held: HeldAccess(trustedDatabases: source))
            let other = Self.read(.sqlServer, held: HeldAccess(trustedDatabases: target, gaps: gaps))
            return Array(try compare(one, other).server.dropFirst())
        }
        let safe = TrustedDatabase("crm", isOwnerAdministrator: false), risky = TrustedDatabase("crm", isOwnerAdministrator: true)
        #expect(try result([safe], [risky]) == [
            "Both servers trust the code in the database “crm”. Its owner is an administrator only on “Shop live”, so only there that code can lead to every right.",
        ])
        #expect(try result([safe], []) == [
            "Only “Shop dev” trusts the code in the database “crm”. There is no such database on “Shop live”. Its owner is no administrator, so that alone leads to no more rights.",
        ])
        let open = try result([], [risky], gaps: [])
        #expect(open.first?.hasPrefix("Only “Shop live” trusts") == true && open.first?.hasSuffix("can lead to every right.") == true)
        let unread = try result([risky], [], gaps: [AccessGap(.trustedDatabases, .reason(.tookTooLong))])
        #expect(unread.first?.contains("Whether “Shop live” does is not known.") == true)
    }

    // MARK: What is said of one account

    @Test func aCountHasItsNumberAndAnExample() throws {
        let place = "SELECT on tables in the schema “sales”"
        let many = try lines(Self.holding([Self.tables(12)]), Self.holding([Self.tables(10, first: "bills")]))
        #expect(many == [.init(title: place, details: ["Shop dev: 12, for example orders", "Shop live: 10, for example bills"])])
        let alone = try lines(Self.holding([Self.tables(1)]), Self.read())
        #expect(alone == [.init(title: place, details: ["Only in Shop dev: 1, for example orders"])])
        // Of columns the server names the table they are in.
        let columns = AccessObject(.column, database: "shop", schema: "sales")
        let held = HeldGrant(AccessGrant(Self.app, ["UPDATE"], on: columns), count: 2, example: "orders")
        #expect(try lines(Self.holding([held]), Self.read()) == [
            .init(title: "UPDATE on columns of tables in the schema “sales”", details: ["Only in Shop dev: 2, for example in orders"]),
        ])
        // As many, and not surely the same ones.
        let others = try lines(Self.holding([Self.tables(3)]), Self.holding([Self.tables(3, first: "bills")]))
        #expect(others.first?.details.last?.contains("The numbers are equal and the first names are not") == true)
        #expect(others.first?.details.count == 3)
    }

    @Test func thePartsOfOnePrivilegeAreOneLine() throws {
        let one = Self.holding([Self.tables(3, isGrantable: true)]), other = Self.holding([Self.tables(3)])
        #expect(try lines(one, other).map(\.details) == [[
            "Shop dev: 3, for example orders · may pass it on", "Shop live: 3, for example orders · may not pass it on",
        ]])
        #expect(try compare(one, other).rows.first?.note.hasSuffix("Differences: 1") == true)
    }

    @Test func aDatabaseThatOneSideLacksIsNamedAsTheReason() throws {
        let holder = Self.everyone, object = AccessObject(.database, database: "crm")
        let source = Self.read(Self.postgres, held: HeldAccess(
            grants: [HeldGrant(AccessGrant(holder, ["CONNECT"], on: object))], gaps: [AccessGap(.database("crm"), .notChosen)]
        ))
        #expect(try lines(source, Self.read(), of: holder) == [.init(
            title: "CONNECT on the database “crm”", details: ["Only in Shop dev", "There is no such database on “Shop live”."]
        )])
        // On a server that did not give all of its databases nobody knows.
        let hidden = Self.read(Self.postgres, held: HeldAccess(gaps: [AccessGap(.otherDatabases, .reason(.tookTooLong))]))
        #expect(try lines(source, hidden, of: holder).first?.details == ["Only in Shop dev"])
    }

    /// A user of a database has nothing without its login.
    @Test func aLoginStandsWithItsUser() throws {
        let user = AccountName("app_user", database: "shop"), table = AccessObject(.table, database: "shop", schema: "dbo", name: "orders")
        let source = Self.read(
            .sqlServer, [AccountInfo(Self.app)], in: [RoleMembership(Self.app, in: user)],
            held: HeldAccess(grants: [HeldGrant(AccessGrant(user, ["SELECT"], on: table))])
        )
        let result = try compare(source, Self.read(.sqlServer, []))
        #expect(result.rows.map(\.title) == ["app"] && result.rows.map(\.group) == [.onlyInSource])
        let row = try #require(result.rows.first)
        #expect(row.entries.count == 2 && AccessCompareText.heading(row.entries[1]) == "User “app_user” in the database “shop”")
        #expect(result.differenceCount == 1)
        // What holds for both is said once.
        let said = "Privileges are not listed here, since the other server has nothing to compare them with."
        #expect(AccessCompareText.parts(row, in: result).map { $0.lines.map(\.title) } == [["Only in Shop dev"], ["Only in Shop dev", said]])
    }

    /// They are what to put it in on the other server.
    @Test func anAccountOfOneSideNamesItsRoles() throws {
        let staff = AccountName("staff"), user = AccountName("web", database: "shop"), inDatabase = AccountName("writers", database: "shop")
        let one = Self.read(in: [RoleMembership(Self.app, in: staff), RoleMembership(Self.app, in: Self.readers), RoleMembership(Self.report, in: staff)])
        #expect(try lines(one, Self.read(Self.postgres, [])) == [
            .init(title: "Only in Shop dev", details: ["Password", "In the roles: readers, staff"]),
        ])
        // The user of a login is no role of it.
        let server = Self.read(.sqlServer, in: [RoleMembership(Self.app, in: user), RoleMembership(user, in: inDatabase)])
        #expect(try lines(server, Self.read(.sqlServer, [])) == [
            .init(title: "Only in Shop dev", details: ["Password"]), .init(title: "Only in Shop dev", details: ["In the roles: writers"]),
        ])
    }

    /// What it holds is the same, and somebody else gets in.
    @Test func aUserThatAnotherLoginOpensDiffers() throws {
        let user = AccountName("web", database: "shop"), table = AccessObject(.table, database: "shop", schema: "dbo", name: "orders")
        func reading(_ login: String) -> AccessRead {
            Self.read(
                .sqlServer, [AccountInfo(AccountName(login))], in: [RoleMembership(AccountName(login), in: user)],
                held: HeldAccess(grants: [HeldGrant(AccessGrant(user, ["SELECT"], on: table))])
            )
        }
        let one = reading("DEV\\svc"), other = reading("PROD\\svc"), result = try compare(one, other)
        let row = try #require(result.rows.first { $0.title == "web" })
        #expect(row.group == .different)
        #expect(row.note.hasSuffix("Opened on “Shop dev” by DEV\\svc, on “Shop live” by PROD\\svc · Differences: 1"))
        #expect(try lines(one, other, of: row.id) == [
            .init(title: "Opened by another login", details: ["Shop dev: DEV\\svc", "Shop live: PROD\\svc"]),
        ])
    }

    /// Nobody can say of it that it differs from one whose login is gone.
    @Test func aLoginThatWasNotSeenIsNotCompared() throws {
        let user = AccountName("web", database: "shop"), gap = AccessGap(.accounts, .reason(.missingRight("VIEW ANY DEFINITION")))
        let gone = Self.read(.sqlServer, [AccountInfo(user, kind: .databaseUser(orphaned: true), canSignIn: false)])
        let hidden = Self.read(
            .sqlServer, [AccountInfo(user, kind: .databaseUser(orphaned: false), hasHiddenLogin: true)], held: HeldAccess(gaps: [gap])
        )
        let row = try #require(try compare(gone, hidden).rows.first { $0.title == "web" })
        let found = try lines(gone, hidden, of: row.id)
        let kind = try #require(found.first { $0.title == "Kind" }), signIn = try #require(found.first { $0.title == "Can sign in" })
        #expect(kind.details.prefix(2) == ["Shop dev: Orphaned: its login is gone", "Shop live: User, login not seen"])
        #expect(signIn.details.prefix(2) == ["Shop dev: no", "Shop live: not checked"])
        #expect(kind.details.last?.hasPrefix("It is not certain that this differs.") == true)
    }

    @Test func anAccountOfOneSideSaysWhatItIs() throws {
        let admin = AccountInfo(Self.report, isAdministrator: true)
        let found = try lines(Self.read(), Self.read(Self.postgres, [AccountInfo(Self.app), admin]), of: Self.report)
        #expect(found.map(\.title) == ["Only in Shop live"])
        #expect(found.first?.details == ["Password · Administrator"])
        // A server that hides accounts can have it all the same.
        let gap = AccessGap(.accounts, .reason(.missingRight("VIEW ANY DEFINITION")))
        let hidden = try lines(Self.read(.sqlServer, [], held: HeldAccess(gaps: [gap])), Self.read(.sqlServer, [admin]), of: Self.report)
        #expect(hidden.map(\.title) == ["Not seen on “Shop dev”, which can still have it."])
        #expect(hidden.first?.details.first?.contains("VIEW ANY DEFINITION") == true)
    }

    @Test func factsAndRolesAreSaidForBothSides() throws {
        let role = AccountInfo(Self.readers, kind: .role, canSignIn: false)
        let source = Self.read(
            Self.postgres, [AccountInfo(Self.app, isAdministrator: true), role], in: [RoleMembership(Self.app, in: Self.readers)],
            held: HeldAccess(signIn: [SignInFacts(Self.app, expiry: .never)])
        )
        let target = Self.read(
            Self.postgres, [AccountInfo(Self.app), role], in: [RoleMembership(Self.app, in: Self.readers, isActive: false, isGrantable: true)],
            held: HeldAccess(
                signIn: [SignInFacts(Self.app, expiry: .expired)],
                later: [LaterGrant(maker: Self.readers, schema: nil, holder: Self.app, privileges: ["SELECT"])]
            )
        )
        // The row says only what holds for both.
        #expect(try compare(source, target).rows.first { $0.id == Self.app }?.note == "Password · Differences: 4")
        #expect(try compare(source, source).rows.first { $0.id == Self.app }?.note == "Password · Administrator")
        #expect(try lines(source, target) == [
            .init(title: "Administrator", details: ["Shop dev: yes", "Shop live: no"]),
            .init(title: "Password expires", details: ["Shop dev: no end date is set", "Shop live: expired"]),
            .init(title: "In the role “readers”", details: ["Shop dev: active at once", "Shop live: only after SET ROLE · may pass it on"]),
            .init(title: "SELECT on tables that “readers” makes later in every schema", details: ["Only in Shop live"]),
        ])
    }

    /// Made by the server, they are no work of the person who compares.
    @Test func accountsOfTheServerStandApart() throws {
        let own = AccountInfo(AccountName("pg_monitor"), kind: .role, canSignIn: false, isSystem: true)
        let result = try compare(Self.read(Self.postgres, [AccountInfo(Self.app), own]), Self.read())
        #expect(result.rows.first { $0.title == "pg_monitor" }?.group == .ofSystem && result.differenceCount == 0)
        #expect(AccessCompareText.summary(result) == "Accounts and roles that differ: 0 of 1. Made by the server and not the same: 1.")
        #expect(AccessCompareText.symbol(result) == "exclamationmark.triangle")
    }

    // MARK: The list

    @Test func theListOpensClosesAndSearches() async throws {
        let many = (0..<30).map { AccountInfo(AccountName(String(format: "worker_%02d", $0))) }
        let servers = Servers()
        servers.answers = ["Shop dev": Self.answer(Self.read()), "Shop live": Self.answer(Self.read(Self.postgres, [AccountInfo(Self.app)] + many))]
        let model = make(servers)
        model.compare()
        await model.task?.value
        let rows = model.rows(in: .onlyInTarget)
        #expect(rows.count == 30 && model.listed(rows, of: .onlyInTarget).count == FindingsModel.firstRows)
        #expect(!model.isOpen(.group(.equal)))
        model.selection = .all(.onlyInTarget)
        #expect(model.activate())
        #expect(model.selection == .account(many[FindingsModel.firstRows].name) && model.listed(rows, of: .onlyInTarget).count == 30)

        #expect(model.activate() && model.isOpen(.account(many[FindingsModel.firstRows].name)))
        #expect(model.fold(false) && !model.isOpen(.account(many[FindingsModel.firstRows].name)))
        #expect(model.fold(false) && model.selection == .group(.onlyInTarget))
        #expect(model.fold(false) && !model.isOpen(.group(.onlyInTarget)) && !model.fold(false))

        model.search = "WORKER_07"
        #expect(model.rows(in: .onlyInTarget).map(\.title) == ["worker_07"] && model.rows(in: .equal).isEmpty)
        model.search = "nobody"
        #expect(model.selection == nil && model.hasNoMatch)

        // A match can be seen in a group that was closed.
        model.search = "app"
        #expect(model.isOpen(.group(.equal)) && model.selectable.contains(.account(Self.app)) && !model.hasNoMatch)
        model.setOpen(.group(.equal), false)
        #expect(!model.isOpen(.group(.equal)) && !model.selectable.contains(.account(Self.app)))
        model.search = ""
        #expect(!model.isOpen(.group(.equal)) && !model.isOpen(.group(.onlyInTarget)))
    }

    @Test func whatWasNotCheckedIsOneLineAtFirst() async throws {
        let servers = Servers(), model = make(servers)
        model.compare()
        await model.task?.value
        let count = try #require(model.result?.unchecked.count)
        #expect(count > 0 && model.selectable.first == .notChecked && !model.selectable.contains(.unchecked(0)))
        model.selection = .notChecked
        #expect(model.activate())
        #expect(Array(model.selectable.dropFirst().prefix(count)) == (0..<count).map { AccessCompareModel.RowID.unchecked($0) })
        model.selection = .unchecked(0)
        #expect(model.fold(false) && model.selection == .notChecked)
        #expect(model.fold(false) && !model.isOpen(.notChecked))
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let wide = CGSize(width: 1_100, height: 760), narrow = CGSize(width: 480, height: 420)
        func write(_ name: String, _ size: CGSize, _ model: AccessCompareModel) async throws {
            try await ViewSnapshot.write(name, size: size, settle: .milliseconds(400), AccessCompareView(model: model, onClose: {}))
        }
        try await write("access-compare-start", wide, make(Servers()))
        try await write("access-compare-start-narrow", narrow, make(Servers()))

        let role = AccountInfo(Self.readers, kind: .role, canSignIn: false)
        let gaps = [AccessGap(.files, .reason(.missingRight("EXECUTE ON has_function_privilege"))), AccessGap(.otherKinds, .notRead)]
        let one = Self.read(
            Self.postgres, [AccountInfo(Self.app, isAdministrator: true), role, AccountInfo(Self.report)],
            in: [RoleMembership(Self.app, in: Self.readers)], held: HeldAccess(grants: [Self.tables(12), Self.tables(4, to: Self.report)], gaps: gaps)
        )
        let other = Self.read(
            .postgres(version: 150_004),
            [AccountInfo(Self.app), role, AccountInfo(AccountName("an_account_with_a_rather_long_name_for_a_narrow_pane"))],
            held: HeldAccess(grants: [Self.tables(10, first: "bills", in: "shop_live")]), database: "shop_live"
        )
        let servers = Servers()
        servers.answers = ["Shop dev": Self.answer(one), "Shop live": Self.answer(other)]
        let model = make(servers)
        model.compare()
        await model.task?.value
        model.setOpen(.account(Self.app), true)
        try await write("access-compare-result", wide, model)
        try await write("access-compare-result-narrow", narrow, model)
        try await write("access-compare-result-narrowest", CGSize(width: 340, height: 560), model)
        model.setOpen(.notChecked, true)
        try await write("access-compare-not-checked", wide, model)

        servers.answers["Shop live"] = Self.failed("The connection to the server was lost.")
        let half = make(servers)
        half.compare()
        await half.task?.value
        try await write("access-compare-one-side", wide, half)

        servers.answers = ["Shop dev": Self.answer(Self.read()), "Shop live": Self.answer(Self.read())]
        let same = make(servers)
        same.compare()
        await same.task?.value
        try await write("access-compare-same", wide, same)
        servers.answers["Shop live"] = Self.failed("The connection to the server was lost.")
        same.readAgain(.target)
        await same.task?.value
        try await write("access-compare-older-side", wide, same)
    }
}
