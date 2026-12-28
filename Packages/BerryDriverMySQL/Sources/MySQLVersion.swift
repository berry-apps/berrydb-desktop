import Foundation

/// What `VERSION()` says, taken apart. It reads `8.4.11` on MySQL and
/// `11.8.9-MariaDB-ubu2404` on MariaDB (images mysql:8.4 and mariadb:11).
struct MySQLVersion {
    let major: Int
    let isMariaDB: Bool
    /// TiDB and Vitess have the version of a MySQL and rules of their own.
    let isOther: Bool

    init(_ text: String) {
        let name = text.lowercased()
        major = Int(text.prefix { $0.isNumber }) ?? 0
        isMariaDB = name.contains("mariadb")
        isOther = ["tidb", "vitess"].contains { name.contains($0) }
    }
}
