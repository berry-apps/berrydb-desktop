import Testing

@testable import BerryDriverKit

@Suite("Version of a MySQL server")
struct MySQLVersionTests {
    /// Each row as `information_schema.TABLES` gives it. MySQL from 8.0 on has
    /// 0 for a table that it cannot open and for one that is empty.
    @Test(arguments: [
        ("8.4.13", "MyISAM", 0, 0, true),
        ("8.4.13", "MyISAM", nil, 0, true),
        ("8.0.46", "MyISAM", 0, 0, true),
        ("8.4.13", "MyISAM", 0, 1_970_324_836_974_591, false),
        ("8.4.13", "MyISAM", 12, 1_970_324_836_974_591, false),
        ("8.4.13", "InnoDB", 0, 0, false),
        ("8.4.13", "MEMORY", 0, 0, false),
        ("8.4.13", "CSV", 0, 0, false),
        ("5.7.44-log", "MyISAM", nil, nil, true),
        ("5.7.44-log", "MyISAM", 0, 0, false),
        ("11.8.10-MariaDB", nil, nil, nil, true),
        ("11.8.10-MariaDB", "MyISAM", nil, 0, true),
        ("11.8.10-MariaDB", "MyISAM", 0, nil, false),
        ("11.8.10-MariaDB", "InnoDB", 0, nil, false),
        ("8.0.11-TiDB-v8.5.0", "MyISAM", 0, 0, false),
        ("8.0.30-Vitess", "InnoDB", nil, 0, false),
    ] as [(String, String?, Int64?, Int64?, Bool)])
    func aTableThatDoesNotOpenIsToldFromAnEmptyOne(version: String, engine: String?, rows: Int64?, largest: Int64?, isUnopened: Bool) {
        #expect(MySQLVersion(version).isUnopenedTable(engine: engine, rows: rows, largestSize: largest) == isUnopened)
    }
}
