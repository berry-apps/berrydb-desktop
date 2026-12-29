import BerryDriverKit
import Testing

@testable import BerryDriverMySQL

@Suite("What a MySQL account is certain to see")
struct MySQLAccountRightsTests {
    private func rights(
        _ version: String, _ global: Set<String> = [], _ schemas: [String: Set<String>] = [:], revokes: Bool = false
    ) -> MySQLAccountRights {
        var rights = MySQLAccountRights(version: version)
        rights.global = global
        rights.schemas = schemas
        rights.hasPartialRevokes = revokes
        return rights
    }

    @Test func onMySQLTheRightToReadIsEnough() {
        #expect(rights("8.4.3", ["SELECT"]).seeEverything(in: nil))
        #expect(rights("8.4.3", ["USAGE"], ["shop": ["SELECT"]]).seeEverything(in: ["shop"]))
        #expect(!rights("8.4.3", ["USAGE"], ["shop": ["SELECT"]]).seeEverything(in: ["shop", "other"]))
        #expect(!rights("8.4.3", ["USAGE"], ["shop": ["SELECT"]]).seeEverything(in: nil))
        #expect(!rights("8.4.3", ["USAGE"]).seeEverything(in: ["shop"]))
    }

    /// Without another right the checks and keys are left out, without an
    /// error.
    @Test(arguments: ["10.11.6-MariaDB", "11.8.2-MariaDB-ubu2404", "5.7.44"])
    func elsewhereItTakesAnotherRightAsWell(version: String) {
        #expect(!rights(version, ["SELECT"]).seeEverything(in: ["shop"]))
        #expect(!rights(version, ["SELECT", "PROCESS"]).seeEverything(in: ["shop"]))
        #expect(rights(version, ["SELECT", "INSERT"]).seeEverything(in: ["shop"]))
        #expect(rights(version, ["SELECT"], ["shop": ["SHOW VIEW"]]).seeEverything(in: ["shop"]))
    }

    @Test func aPatternThatCanFitHasToBeEnoughToo() {
        let all: Set<String> = ["SELECT", "INSERT"]
        #expect(rights("11.8.2-MariaDB", [], [#"shop\_dev"#: all]).seeEverything(in: ["shop_dev"]))
        #expect(rights("11.8.2-MariaDB", [], ["shop_dev": all]).seeEverything(in: ["shop_dev"]))
        #expect(!rights("11.8.2-MariaDB", [], ["shop%": all]).seeEverything(in: ["shop_dev"]))
        #expect(!rights("11.8.2-MariaDB", [], ["shop_dev": all, "shop%": ["INSERT"]]).seeEverything(in: ["shop_dev"]))
    }

    /// Any right to tables is enough for the checks, and one on a single
    /// table is not among those that are read.
    @Test func theChecksOfMariaDBNeedARightToTheDatabase() {
        let version = "11.8.2-MariaDB"
        #expect(rights(version, ["SELECT"]).listsChecksAndIndexes(in: "shop"))
        #expect(rights(version, ["USAGE"], ["shop": ["SELECT"]]).listsChecksAndIndexes(in: "shop"))
        #expect(rights(version, [], [#"shop\_dev"#: ["TRIGGER"]]).listsChecksAndIndexes(in: "shop_dev"))
        #expect(!rights(version, ["USAGE"]).listsChecksAndIndexes(in: "shop"))
        #expect(!rights(version, ["PROCESS"], ["other": ["SELECT"]]).listsChecksAndIndexes(in: "shop"))
        #expect(!rights(version, [], ["shop": ["EXECUTE", "LOCK TABLES"]]).listsChecksAndIndexes(in: "shop"))
        #expect(!rights(version, [], ["shop": ["SELECT"], "sho%": ["EXECUTE"]]).listsChecksAndIndexes(in: "shop"))
    }

    @Test(arguments: [
        ("10.3.8-MariaDB", true), ("10.2.6-MariaDB-log", true), ("10.3.8-mariadb", true), ("10.1.48-MariaDB", false), ("5.5.68-MariaDB", false),
        ("5.7.44", false), ("8.0.11", false), ("", false),
    ])
    func onlyMariaDBHasHadChecksWithoutAView(version: String, expected: Bool) {
        #expect(MySQLVersion(version).hasChecksWithoutAView == expected)
    }

    @Test func aRightToEverythingWithExceptionsProvesNothing() {
        #expect(!rights("8.4.3", ["SELECT"], revokes: true).seeEverything(in: ["shop"]))
        #expect(rights("8.4.3", ["SELECT"], ["shop": ["SELECT"]], revokes: true).seeEverything(in: ["shop"]))
        #expect(!rights("8.4.3", [], ["sho_": ["SELECT"]], revokes: true).seeEverything(in: ["shop"]))
        var denied = rights("13.1.2-MariaDB", ["SELECT", "INSERT"])
        #expect(denied.canBeDenied && denied.seeEverything(in: ["shop"]))
        denied.isFreeOfDenies = false
        #expect(!denied.seeEverything(in: ["shop"]))
        #expect(!rights("12.3.1-MariaDB").canBeDenied && !rights("26.10.0").canBeDenied)
    }

    @Test func aServerWithTheVersionOfAMySQLProvesNothing() {
        #expect(!rights("8.0.11-TiDB-v8.5.0", ["SELECT", "INSERT"]).seeEverything(in: ["shop"]))
    }
}
