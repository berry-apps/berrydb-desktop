import Testing

@testable import BerryDriverMySQL

@Suite("MySQL backup definitions")
struct MySQLSchemaDumpTests {
    @Test(arguments: [("InnoDB", false), ("FEDERATED", true), ("CONNECT", true), ("Spider", true), (nil, false)] as [(String?, Bool)])
    func tablesOfAnotherServerAreNamedOnly(engine: String?, isNamedOnly: Bool) {
        #expect(MySQLIntrospector.mayHoldPassword(engine: engine) == isNamedOnly)
    }

    /// A restore that stops early knows by the first statement that there is
    /// something to put back.
    @Test func openingStartsWithWhatIsKept() {
        for ansiQuotes in [true, false] {
            let opening = MySQLIntrospector.opening(ansiQuotes: ansiQuotes)
            #expect(opening.first?.contains("@@SESSION") == true)
            #expect(!opening.dropFirst().contains { $0.contains("@@SESSION") })
        }
        #expect(MySQLIntrospector.opening(ansiQuotes: false, skipsKeyChecks: false, setsMode: false) == [])
        #expect(MySQLIntrospector.opening(ansiQuotes: false, setsMode: false).last == "SET SESSION foreign_key_checks = 0")
    }

    @Test(arguments: [
        ("`day` date DEFAULT '0000-00-00'", true), ("`at` datetime DEFAULT '2026-02-30 10:00:00'", true),
        ("`day` date DEFAULT '2026-01-01'", false), ("`code` varchar(20) DEFAULT '0000'", true),
        ("`path` text COMMENT 'C:\\\\temp'", true), ("`id` int NOT NULL", false),
    ])
    func aModeDecidesAboutADefaultOrABackslash(column: String, dependsOnMode: Bool) {
        #expect(MySQLIntrospector.dependsOnMode("CREATE TABLE `t` (\n  \(column)\n) ENGINE=InnoDB") == dependsOnMode)
    }

    @Test func onlyTheNextNumberIsTakenOut() {
        let columns = "CREATE TABLE `t` (\n  `id` int NOT NULL AUTO_INCREMENT COMMENT ') ENGINE=InnoDB AUTO_INCREMENT=5',\n"
        for (start, end) in [
            (") ENGINE=InnoDB", " DEFAULT CHARSET=utf8mb4 COMMENT='AUTO_INCREMENT=7'"), (") ENGINE=MyISAM", "\n PARTITION BY HASH (`id`)"),
            (") /*!50100 TABLESPACE `a b` */ ENGINE=InnoDB", " DEFAULT CHARSET=latin1"),
        ] {
            #expect(MySQLIntrospector.withoutNextNumber(columns + start + " AUTO_INCREMENT=12" + end) == columns + start + end)
            #expect(MySQLIntrospector.withoutNextNumber(columns + start + end) == columns + start + end)
        }
    }
}
