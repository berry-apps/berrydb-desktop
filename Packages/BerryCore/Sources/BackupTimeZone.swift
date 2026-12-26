import BerryDriverKit
import Foundation

extension BackupFileHeader {
    /// Whether the file at `url` holds values of MySQL TIMESTAMP columns and
    /// does not say of which time zone they are. The versions up to 1.3.0
    /// wrote them in that of the session, and the server that restores them
    /// takes them as times of its own
    /// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html).
    ///
    /// Reads up to the first row after such a column, else the whole file. A
    /// file without the definitions of its tables does not tell. Ends with an
    /// error when its task is cancelled.
    public static func lacksTimeZone(_ url: URL, for driver: DriverID) async throws -> Bool {
        guard driver == .mysql else { return false }
        let file = try ScriptFile(url)
        guard let header = try read(from: file) else { return false }
        if case .format2(let format) = header, format.engine != .mysql { return false }
        var hasColumn = false
        while let line = try file.nextLine() {
            try Task.checkCancellation()
            // It comes before the first table.
            if line.starts(with: "SET SESSION time_zone = ".utf8) { return false }
            if hasColumn {
                if line.starts(with: "INSERT INTO ".utf8) { return true }
            } else {
                hasColumn = isTimestampColumn(line)
            }
        }
        return false
    }

    /// A line of SHOW CREATE TABLE.
    private static func isTimestampColumn(_ line: Data) -> Bool {
        guard line.starts(with: "  `".utf8) || line.starts(with: "  \"".utf8), line.count < 4096 else { return false }
        let column = #"^  (?:`(?:[^`]|``)+`|"(?:[^"]|"")+") timestamp\b"#
        return String(decoding: line, as: UTF8.self).range(of: column, options: .regularExpression) != nil
    }
}
