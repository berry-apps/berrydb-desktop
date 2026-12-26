/// The opening of a MySQL or MariaDB executable comment, `/*!NNNNN` or
/// `/*M!NNNNN`. A server reads the text behind it as code or skips it,
/// depending on its own version, so one text can be two statements.
package struct ExecutableComment: Hashable, Sendable {
    /// Opened with `/*M!`, which MySQL reads as a plain comment.
    package let isMariaDBOnly: Bool
    /// 0 when the comment names none; every server reads such a `/*!`.
    package let version: Int

    package init(isMariaDBOnly: Bool, version: Int?) {
        self.isMariaDBOnly = isMariaDBOnly
        self.version = version ?? 0
    }

    /// Versions of `/*!` that MariaDB skips although they can be below its
    /// own, because they stand for MySQL 5.7 and later.
    private static let skippedByMariaDB = 50700...99999

    /// How many different comments of one text `skippedSets(of:)` combines.
    private static let limit = 8

    /// Whether a supported server may skip the comment. MySQL skips one for
    /// a version above its own
    /// (https://dev.mysql.com/doc/refman/8.4/en/comments.html), and MariaDB
    /// skips `/*!50700` to `/*!99999` as well
    /// (https://mariadb.com/kb/en/comment-syntax/). MySQL 5.7 and later and
    /// MariaDB all read a lower version.
    package var isSkippable: Bool { isMariaDBOnly || version >= Self.skippedByMariaDB.lowerBound }

    /// Whether `sql` holds the opening of an executable comment, in a string
    /// or a plain comment too. One pass over the bytes, so that a long text
    /// without any is not lexed for them.
    package static func mayOccur(in sql: String) -> Bool {
        var sql = sql
        return sql.withUTF8 { bytes in
            bytes.indices.dropFirst(2).contains { index in
                guard bytes[index] == UInt8(ascii: "!") else { return false }
                let star = bytes[index - 1] == UInt8(ascii: "M") ? index - 2 : index - 1
                guard star > 0, bytes[star] == UInt8(ascii: "*") else { return false }
                return bytes[star - 1] == UInt8(ascii: "/")
            }
        }
    }

    /// Which of `comments` are skipped together, one set for each kind of
    /// server that skips any; the first set holds every skippable one. A
    /// server's version decides about all of its comments, so there are
    /// about as many sets as versions, not one for every combination.
    /// `isComplete` is false when there are too many versions to try, and
    /// only the first set is given.
    package static func skippedSets(of comments: Set<Self>) -> (sets: [Set<Self>], isComplete: Bool) {
        let skippable = comments.filter(\.isSkippable)
        guard !skippable.isEmpty else { return ([], true) }
        guard skippable.count <= limit else { return ([skippable], false) }
        var sets = [skippable]
        for server in Set(skippable.map(\.version)).union([0]).sorted() {
            let mySQL = skippable.filter { $0.isMariaDBOnly || $0.version > server }
            let mariaDB = skippable.filter { comment in
                if comment.version > server { return true }
                return !comment.isMariaDBOnly && skippedByMariaDB.contains(comment.version)
            }
            for set in [mySQL, mariaDB] where !set.isEmpty && !sets.contains(set) { sets.append(set) }
        }
        return (sets, true)
    }
}
