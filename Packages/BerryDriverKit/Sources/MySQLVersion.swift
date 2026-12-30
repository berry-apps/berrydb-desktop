import Foundation

/// What `VERSION()` says, taken apart. It reads `8.4.11` on MySQL and
/// `11.8.9-MariaDB-ubu2404` on MariaDB (images mysql:8.4 and mariadb:11).
package struct MySQLVersion {
    /// 0 where the text does not say it.
    package let major: Int
    package let minor: Int
    /// Nil where the text does not begin with three numbers.
    package let release: (Int, Int, Int)?
    package let isMariaDB: Bool
    /// TiDB and Vitess have the version of a MySQL and rules of their own.
    package let isOther: Bool

    /// - Parameter text: nil where the version could not be read.
    package init(_ text: String?) {
        let text = text ?? "", name = text.lowercased()
        let numbers = text.prefix { $0.isNumber || $0 == "." }.split(separator: ".").compactMap { Int($0) }
        major = numbers.first ?? 0
        minor = numbers.dropFirst().first ?? 0
        release = numbers.count >= 3 ? (numbers[0], numbers[1], numbers[2]) : nil
        isMariaDB = name.contains("mariadb")
        isOther = ["tidb", "vitess"].contains { name.contains($0) }
    }

    /// All the numbers at the start, as in 8.4.13. Nil where the text does not
    /// say them, and for TiDB and Vitess, whose number is that of a MySQL and
    /// not their own. MariaDB can put a number of MySQL before its own, as in
    /// 5.5.5-10.11.6-MariaDB
    /// (https://mariadb.com/kb/en/server-system-variables/#version).
    package static func number(_ text: String?) -> String? {
        let prefix = "5.5.5-", text = text ?? "", version = MySQLVersion(text)
        let own = version.isMariaDB && text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
        return version.isOther || MySQLVersion(own).major == 0 ? nil
            : own.prefix { $0.isNumber || $0 == "." }.split(separator: ".").joined(separator: ".")
    }

    /// The first two of them, by which MySQL and MariaDB count their releases.
    package static func release(_ text: String?) -> String? {
        number(text).map { number in
            let version = MySQLVersion(number)
            return "\(version.major).\(version.minor)"
        }
    }

    /// Whether the server could not open a table, by its row in
    /// `information_schema.TABLES`. None of the numbers there is then one of
    /// the table. A view has none either, and is not to be asked about.
    ///
    /// MariaDB, and MySQL before 8.0, give no number of rows for such a table,
    /// and every other one has it (`get_schema_tables_record` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_show.cc). MySQL
    /// from 8.0 on answers 0 for every number. Only for MyISAM does that tell
    /// the two apart: the largest size of a table that opens is never 0 there
    /// (observed on 8.4.13 and 26.10.0), as it can be for CSV or MERGE. The
    /// comment does not decide: the error stands there, but a list of tables
    /// has it in the rows after the one it is about as well (observed on
    /// 8.4.13).
    ///
    /// - Parameter largestSize: `MAX_DATA_LENGTH`: for MyISAM how long the data
    ///   file can become, for MEMORY about the memory that is reserved, and
    ///   unused for InnoDB
    ///   (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html).
    package func isUnopenedTable(engine: String?, rows: Int64?, largestSize: Int64?) -> Bool {
        guard !isOther else { return false }
        let givesZeros = major >= 8 && !isMariaDB
        return givesZeros ? engine == "MyISAM" && largestSize == 0 : rows == nil
    }

    /// `performance_schema.processlist` came with MySQL 8.0.22
    /// (https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-22.html) and
    /// leaves out every thread without a user name, such as those of a
    /// replica after a restart (https://bugs.mysql.com/bug.php?id=113202). It
    /// also lists others of them under the name of whoever started the
    /// replica, so that they look like a session one can end. The changes
    /// that list both as "system user"
    /// (https://github.com/mysql/mysql-server/commit/fa11f592c7185de8b25396cec1121227c907d8c5,
    /// https://github.com/mysql/mysql-server/commit/174795e959cd1ec765254dacd1d925853e4afde2)
    /// are in the source of 8.4.13 and of 9.2.0, and not in that of 8.0.46,
    /// 8.4.11 and 9.1.2. MariaDB does not have the table.
    package var listsEverySession: Bool {
        guard !isMariaDB, let release else { return false }
        if (major, minor) == (8, 4) { return release >= (8, 4, 13) }
        return (major, minor) >= (9, 2)
    }

    /// For a server without CHECK_CONSTRAINTS. MariaDB has checks from 10.2 on
    /// (https://mariadb.com/kb/en/constraint/), and the first releases of 10.2
    /// and 10.3 had no view of them.
    package var hasChecksWithoutAView: Bool { isMariaDB && (major, minor) >= (10, 2) }
}
