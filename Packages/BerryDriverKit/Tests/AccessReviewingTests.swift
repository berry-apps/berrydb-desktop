import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@Suite("What a review of all accounts reads")
struct AccessReviewingTests {
    private static let lacking = AccessGap(.accounts, .reason(.missingRight("VIEW ANY DEFINITION")))

    private static func scope(missing: String?) -> AccessScope {
        AccessScope(reader: AccountName("app"), database: "shop", missingPrivilege: missing, product: .sqlServer)
    }

    /// The server answers with the accounts it shows and no error.
    @Test func aReaderWhoSeesSomeAccountsHasAGap() {
        let other = AccessGap(.database("sales"), .notChosen)
        let held = HeldAccess(signIn: [SignInFacts(AccountName("app")), SignInFacts(AccountName("sa"))], gaps: [other])
        let limited = held.limited(by: Self.scope(missing: "VIEW ANY DEFINITION"))
        #expect(limited.gaps == [Self.lacking, other])
        #expect(limited.signIn == held.signIn)
        #expect(limited.limited(by: Self.scope(missing: "VIEW ANY DEFINITION")) == limited)
    }

    @Test func aReaderWhoSeesAllHasNone() {
        let held = HeldAccess(signIn: [SignInFacts(AccountName("app"))])
        #expect(held.limited(by: Self.scope(missing: nil)) == held)
    }

    /// Another cause for the same subject says something else, and both stay.
    @Test func aGapOfTheReaderStaysBesideTheOneOfTheScope() {
        let inMaster = AccessGap(.accounts, .keptIn(database: "master"))
        let held = HeldAccess(gaps: [inMaster]).limited(by: Self.scope(missing: "VIEW ANY DEFINITION"))
        #expect(held.gaps == [Self.lacking, inMaster])
    }

    private static func failed(_ code: String, isStop: Bool = false, isRefusal: Bool = false) -> DriverError {
        var fields = ServerErrorFields()
        fields.code = code
        fields.isStop = isStop
        fields.isRefusal = isRefusal
        return .queryFailed(message: "no such value 'secret'", code: nil, fields: fields)
    }

    @Test(arguments: [
        (failed("42501", isRefusal: true), .missingRight("SELECT ON pg_class")),
        (failed("42P01"), .serverError(code: "42P01")),
        (failed("55P03", isStop: true), .stoppedByServer),
        (failed("57014", isStop: true), .tookTooLong),
        (.cancelled, .tookTooLong),
    ] as [(DriverError, Evidence.Reason)])
    func aPartWithoutAnAnswerIsAGapWithoutTheWordsOfTheServer(error: DriverError, reason: Evidence.Reason) async throws {
        let catalog = ScriptedCatalog(failing: [("SELECT", error)])
        var gaps: [AccessGap] = []
        let answer = try await gaps.answer(about: .tables, needing: "SELECT ON pg_class", on: .postgres) {
            try await catalog.rows("SELECT 1").rows.count
        }
        #expect(answer == nil)
        #expect(gaps == [AccessGap(.tables, .reason(reason))])
    }

    @Test func twoStatementsThatFailAlikeAreOneGap() async throws {
        var gaps: [AccessGap] = []
        for _ in 1...2 {
            _ = try await gaps.answer(about: .tables, needing: "SELECT", on: .postgres) { () async throws -> Int in throw Self.failed("42P01") }
        }
        #expect(gaps == [AccessGap(.tables, .reason(.serverError(code: "42P01")))])
    }

    @Test func aPartWithAnAnswerLeavesNoGap() async throws {
        var gaps: [AccessGap] = []
        let answer = try await gaps.answer(about: .tables, needing: "SELECT", on: .postgres) { 3 }
        #expect(answer == 3 && gaps.isEmpty)
    }

    /// Half a review must not look like a whole one.
    @Test func aLostConnectionEndsTheReading() async {
        let catalog = ScriptedCatalog(failing: [("SELECT", DriverError.connectionLost("gone"))])
        await #expect(throws: DriverError.self) {
            var gaps: [AccessGap] = []
            _ = try await gaps.answer(about: .tables, needing: "SELECT", on: .postgres) { try await catalog.rows("SELECT 1").rows.count }
        }
    }
}
