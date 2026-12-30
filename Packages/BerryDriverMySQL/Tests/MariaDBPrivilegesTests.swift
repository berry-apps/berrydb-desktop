import BerryDriverKit
import Testing

@testable import BerryDriverMySQL

/// Each number was written by a server, or follows from its source.
@Suite("Privileges of MariaDB as bits")
struct MariaDBPrivilegesTests {
    private static func names(_ access: UInt64, on version: String?, from entryVersion: Int? = 131_002) -> (names: [String], isWhole: Bool) {
        MariaDBPrivileges(version: version).names(of: access, entryVersion: entryVersion)
    }

    @Test func aBitIsAPrivilege() {
        let two = Self.names(33_554_944, on: "13.1.2-MariaDB")
        #expect(two.names == ["FILE", "CREATE USER"] && two.isWhole)
        let last = Self.names(1 << 39 | 1 << 30, on: "11.8.10-MariaDB")
        #expect(last.names == ["SET USER", "SHOW CREATE ROUTINE"] && last.isWhole)
        #expect(Self.names(0, on: "11.8.10-MariaDB").names.isEmpty)
    }

    /// The bit of each was read after a GRANT of it alone, on 10.6.28 without
    /// the last, on 11.8.10 and on 13.1.2.
    @Test func everyBitHasTheNameThatTheServerGivesIt() {
        let measured = [
            "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "RELOAD", "SHUTDOWN", "PROCESS", "FILE",
            "GRANT OPTION", "REFERENCES", "INDEX", "ALTER", "SHOW DATABASES", "SUPER", "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE",
            "REPLICATION SLAVE",
            "BINLOG MONITOR", "CREATE VIEW", "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "CREATE USER", "EVENT", "TRIGGER",
            "CREATE TABLESPACE", "DELETE HISTORY",
            "SET USER", "FEDERATED ADMIN", "CONNECTION ADMIN", "READ_ONLY ADMIN", "REPLICATION SLAVE ADMIN", "REPLICATION MASTER ADMIN",
            "BINLOG ADMIN", "BINLOG REPLAY", "SLAVE MONITOR", "SHOW CREATE ROUTINE",
        ]
        for (version, count) in [("10.6.28-MariaDB", 39), ("11.8.10-MariaDB", 40), ("13.1.2-MariaDB", 40)] {
            let found = (0..<count).map { Self.names(1 << UInt64($0), on: version).names }
            #expect(found == measured.prefix(count).map { [$0] }, "\(version)")
        }
    }

    /// What a release has no name for is not left out without a word.
    @Test(arguments: [(40, "13.1.2-MariaDB"), (39, "10.6.28-MariaDB"), (30, "10.4.34-MariaDB"), (30, nil)] as [(UInt64, String?)])
    func aBitWithoutAMeaningIsNotLeftOutInSilence(bit: UInt64, version: String?) {
        let found = Self.names(1 << bit | 1, on: version)
        #expect(found.names == ["SELECT"] && !found.isWhole)
    }

    /// The installation gives `root` a number with all 64 bits.
    @Test(arguments: [("13.1.2-MariaDB", 40), ("10.6.28-MariaDB", 39), ("10.4.34-MariaDB", 30), ("5.5.5-10.6.28-MariaDB", 39)])
    func allBitsAreAllPrivileges(version: String, count: Int) {
        let found = Self.names(.max, on: version, from: nil)
        #expect(found.names.count == count && found.isWhole)
    }

    @Test func aRenamedPrivilegeHasTheNameOfItsRelease() {
        #expect(Self.names(1 << 20, on: "10.4.34-MariaDB").names == ["REPLICATION CLIENT"])
        #expect(Self.names(1 << 20, on: "10.5.29-MariaDB").names == ["BINLOG MONITOR"])
    }

    /// The server adds them itself after an upgrade.
    @Test func superFromBefore11StandsForMore() {
        #expect(Self.names(1 << 15, on: "11.8.10-MariaDB", from: 110_810).names == ["SUPER"])
        #expect(Self.names(1 << 15, on: "10.6.28-MariaDB", from: 100_628).names == ["SUPER"])
        let upgraded = Self.names(1 << 15, on: "11.8.10-MariaDB", from: 100_628)
        #expect(upgraded.names.contains("SET USER") && upgraded.names.contains("READ_ONLY ADMIN") && upgraded.isWhole)
        #expect(!Self.names(1 << 15, on: "11.8.10-MariaDB", from: 101_106).names.contains("READ_ONLY ADMIN"))
    }

    /// Before 10.4 each privilege is a column.
    @Test func theColumnsMakeTheSameNumber() {
        let sql = MariaDBPrivileges.accessOfColumns
        #expect(sql.hasPrefix("((Select_priv = 'Y') << 0) | ((Insert_priv = 'Y') << 1) | "))
        #expect(sql.contains("((File_priv = 'Y') << 9)") && sql.contains("((Create_user_priv = 'Y') << 25)"))
        #expect(sql.hasSuffix(" | ((Create_tablespace_priv = 'Y') << 28)"))
    }
}
