import Foundation

/// What `VERSION()` says, taken apart. It reads `8.4.11` on MySQL and
/// `11.8.9-MariaDB-ubu2404` on MariaDB (images mysql:8.4 and mariadb:11).
struct MySQLVersion {
    /// 0 where the text does not say it.
    let major: Int
    let minor: Int
    /// Nil where the text does not begin with three numbers.
    private let release: (Int, Int, Int)?
    let isMariaDB: Bool
    /// TiDB and Vitess have the version of a MySQL and rules of their own.
    let isOther: Bool

    /// - Parameter text: nil where the version could not be read.
    init(_ text: String?) {
        let text = text ?? "", name = text.lowercased()
        let numbers = text.prefix { $0.isNumber || $0 == "." }.split(separator: ".").compactMap { Int($0) }
        major = numbers.first ?? 0
        minor = numbers.dropFirst().first ?? 0
        release = numbers.count >= 3 ? (numbers[0], numbers[1], numbers[2]) : nil
        isMariaDB = name.contains("mariadb")
        isOther = ["tidb", "vitess"].contains { name.contains($0) }
    }

    /// The first two numbers, by which MySQL and MariaDB count their releases.
    /// Nil where the text does not say them, and for TiDB and Vitess, whose
    /// number is that of a MySQL and not their own. MariaDB can put a number
    /// of MySQL before its own, as in 5.5.5-10.11.6-MariaDB
    /// (https://mariadb.com/kb/en/server-system-variables/#version).
    static func release(_ text: String?) -> String? {
        let prefix = "5.5.5-", text = text ?? "", version = MySQLVersion(text)
        let own = version.isMariaDB && text.hasPrefix(prefix) ? MySQLVersion(String(text.dropFirst(prefix.count))) : version
        return own.isOther || own.major == 0 ? nil : "\(own.major).\(own.minor)"
    }

    /// How the server sets a variable for one statement.
    var perStatementForm: MySQLDriverConnection.PerStatementForm {
        guard let release else { return .none }
        if isMariaDB { return release >= (10, 1, 2) ? .setStatement : .none }
        return release >= (8, 0, 3) ? .optimizerHints : .none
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
    var listsEverySession: Bool {
        guard !isMariaDB, let release else { return false }
        if (major, minor) == (8, 4) { return release >= (8, 4, 13) }
        return (major, minor) >= (9, 2)
    }

    /// For a server without CHECK_CONSTRAINTS. MariaDB has checks from 10.2 on
    /// (https://mariadb.com/kb/en/constraint/), and the first releases of 10.2
    /// and 10.3 had no view of them.
    var hasChecksWithoutAView: Bool { isMariaDB && (major, minor) >= (10, 2) }
}
