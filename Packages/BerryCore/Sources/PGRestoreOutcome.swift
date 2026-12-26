import Foundation

/// How a `pg_restore` run ended.
///
/// pg_restore keeps going after a failed statement unless given
/// `--exit-on-error`, then exits with status 1 and prints
/// `pg_restore: warning: errors ignored on restore: N`. A run that could not
/// start (bad connection, unreadable archive) also exits with 1 but prints no
/// such line, so the summary line is what separates a restore that loaded the
/// data with some rejected statements from one that did nothing. Verified with
/// pg_restore 19.0 against PostgreSQL 16.16. pg_restore translates its
/// messages through gettext, which reads `LC_ALL` before `LC_MESSAGES` and
/// `LANG`, so the child runs with `LC_ALL=C` to keep the line matchable.
public enum PGRestoreOutcome: Equatable, Sendable {
    case succeeded
    case completedWithIgnoredErrors(count: Int)
    case failed

    private static let summaryMarker = "errors ignored on restore:"

    public init(exitStatus: Int32, stderr: String) {
        if exitStatus == 0 {
            self = .succeeded
            return
        }
        let count = stderr
            .split(whereSeparator: \.isNewline)
            .last { $0.contains(Self.summaryMarker) }
            .flatMap { line -> Int? in
                guard let range = line.range(of: Self.summaryMarker) else { return nil }
                return Int(line[range.upperBound...].trimmingCharacters(in: .whitespaces))
            }
        if let count, count > 0 {
            self = .completedWithIgnoredErrors(count: count)
        } else {
            self = .failed
        }
    }
}

public enum RestoreLog {
    /// Caps a restore log for display. A restore into a mismatched target can
    /// print two lines per archived object, thousands for a large schema, and
    /// rendering all of it in one text view stalls the sheet. The first lines
    /// usually name the cause and the last line carries pg_restore's summary,
    /// so both are kept.
    public static func truncated(_ log: String, maxLines: Int) -> String {
        let lines = log.components(separatedBy: "\n")
        guard maxLines >= 2, lines.count > maxLines else { return log }
        let head = lines.prefix(maxLines - 1)
        let omitted = lines.count - head.count - 1
        return (head + ["[\(omitted) more lines not shown]", lines[lines.count - 1]]).joined(separator: "\n")
    }
}
