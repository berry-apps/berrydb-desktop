import BerryDriverKit
import Foundation

extension BackupFileHeader {
    /// Whether the file at `url` holds times of MySQL TIMESTAMP columns, in
    /// its rows or as a default, and does not say of which time zone they are.
    /// The versions up to 1.3.0 wrote them in that of the session, and the
    /// server that restores them takes them as times of its own
    /// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html).
    ///
    /// Reads up to the first such time, or in format 2 to the first row when
    /// no table has such a column, else the whole file. A file without the
    /// definitions of its tables does not tell. Throws `CancellationError`
    /// once `isStopped` says so.
    public static func lacksTimeZone(_ url: URL, for driver: DriverID, isStopped: () -> Bool = { false }) throws -> Bool {
        guard driver == .mysql else { return false }
        let file = try ScriptFile(url)
        guard let header = try read(from: file) else { return false }
        if case .format2(let format) = header, format.engine != .mysql { return false }
        // It has all tables before the first row.
        let hasTablesFirst = header != .format1
        var hasColumn = false
        while let line = try file.nextLine() {
            if isStopped() { throw CancellationError() }
            // It comes before the first table.
            if line.starts(with: "SET SESSION time_zone = ".utf8) { return false }
            if let hasTime = timestampColumn(line) {
                if hasTime { return true }
                hasColumn = true
            } else if hasColumn {
                if line.starts(with: "INSERT INTO ".utf8) { return true }
            } else if hasTablesFirst, line.starts(with: "-- Data: ".utf8) {
                return false
            }
        }
        return false
    }

    /// For the line of a TIMESTAMP column in SHOW CREATE TABLE, whether its
    /// default is a time, which is printed in the zone of the session. A zero
    /// date is the same in each. Nil for another line.
    private static func timestampColumn(_ line: Data) -> Bool? {
        guard line.starts(with: "  `".utf8) || line.starts(with: "  \"".utf8), line.count < 4096 else { return nil }
        let text = String(decoding: line, as: UTF8.self)
        let column = #"^  (?:`(?:[^`]|``)+`|"(?:[^"]|"")+") timestamp\b"#
        guard let found = text.range(of: column, options: .regularExpression) else { return nil }
        let rest = String(text[found.upperBound...])
        return rest.range(of: #"^[^']* DEFAULT '[1-9]"#, options: .regularExpression) != nil
    }
}
