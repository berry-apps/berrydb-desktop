import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The recorded numbers of the table in an object tab, or why there are none.
enum ObjectHistory: Equatable, Sendable {
    case recorded(TableHistory)
    case production
    case unsaved
    /// Left out in "Schemas to Index".
    case schemaNotRead
    /// The tab is not of the database that the saved connection opens.
    case otherDatabase
    /// BerryDB reads no numbers from this engine.
    case notCovered(engine: String)
    case unreadable
}

extension ObjectText {
    // MARK: Change over time

    /// How the table has changed, or why that cannot be said. Nil where the
    /// other facts say already that there are no numbers.
    static func change(
        in history: ObjectHistory, on driver: DriverID, now: Date = Date(), locale: Locale = .current
    ) -> ObjectFact? {
        func fact(_ mark: EvidenceMark?, _ note: String) -> ObjectFact {
            ObjectFact(kind: .change, label: L("Change"), mark: mark, note: note)
        }
        switch history {
        case .production:
            var shown = fact(.notChecked, L("Not recorded for production connections"))
            shown.reason = L("These numbers come from readings in the background. BerryDB makes none on a connection labelled Production, so that it adds no work to that server.")
            return shown
        case .unsaved: return fact(.notChecked, L("Not recorded for a connection that is not saved"))
        case .schemaNotRead: return fact(.notChecked, L("This schema is not read. “Schemas to Index…” sets which are"))
        case .otherDatabase: return fact(.notChecked, L("Recorded only for the database of the saved connection"))
        case .notCovered(let engine):
            // The same for every table of the connection, and nothing to do
            // about it.
            guard !countsRows(driver) else { return nil }
            return fact(.notChecked, L("BerryDB does not record this on \(engine)"))
        case .unreadable: return fact(.notChecked, L("The recorded numbers could not be read"))
        case .recorded(let history):
            // The clock of the Mac can have been ahead for a while.
            let days = history.days.filter { $0.readAt <= now }
            guard let last = days.last else {
                let none = history.hasDaysOfAnotherPlace
                    ? L("Earlier readings are of another server or database of this connection") : L("No reading of this table yet")
                return fact(.notChecked, sentences([none, L("The change shows after readings on two days")]))
            }
            if last.rows == nil, last.sizeBytes == nil { return nil }
            if let earlier = compared(with: last, in: days) {
                guard let told = change(of: last, since: earlier, on: driver, now: now, locale: locale) else {
                    return fact(.notChecked, L("The database gave no numbers to compare"))
                }
                return fact(told.isMeasured ? .measured : .estimated, told.words)
            }
            let isToday = Calendar.current.isDate(last.readAt, inSameDayAs: now)
            let once = isToday ? L("First recorded today") : L("Recorded once, on \(day(last.readAt, locale))")
            let earlier = history.hasDaysOfAnotherPlace ? L("Earlier readings are of another server or database of this connection") : nil
            return fact(nil, sentences([once, earlier, L("The change shows after a reading on another day")]))
        }
    }

    private static func sentences(_ parts: [String?]) -> String {
        parts.compactMap(\.self).map { $0 + "." }.joined(separator: " ")
    }

    /// The last reading of at least thirty days before, or else the first. A
    /// longer time says less about how the table changes now. One without a
    /// number to compare is taken only when no other is there.
    private static func compared(with last: SchemaStatsDay, in days: [SchemaStatsDay]) -> SchemaStatsDay? {
        let all = Array(days.dropLast())
        let known = all.filter { ($0.rows != nil && last.rows != nil) || ($0.sizeBytes != nil && last.sizeBytes != nil) }
        let earlier = known.isEmpty ? all : known
        return earlier.last { last.readAt.timeIntervalSince($0.readAt) >= 30 * 86_400 } ?? earlier.first
    }

    /// The change in rows and size between two readings. The size is told
    /// whenever it is known for both. The rows are an estimate: where the
    /// numbers differ by no more than their error, only the size is told, and
    /// without one the words say why there is no change to tell. Nil when
    /// nothing is known for both. `sizeNote` says whether the size is
    /// measured.
    static func change(
        of latest: SchemaStatsDay, since earlier: SchemaStatsDay, on driver: DriverID, now: Date = Date(), locale: Locale = .current
    ) -> (words: String, isMeasured: Bool)? {
        var parts: [String] = []
        var rows: (count: String, grew: Bool)?
        let isSizeMeasured = sizeNote(on: driver).isMeasured
        var isMeasured = isSizeMeasured
        var doubt: String?
        if let before = earlier.rows, let after = latest.rows {
            if isClear(rows: before, after, on: driver) {
                let style = IntegerFormatStyle<Int64>(locale: locale).precision(.significantDigits(1...2))
                let count = abs(after - before).formatted(style)
                rows = (count: count, grew: after > before)
                parts.append(after > before ? L("about \(count) more rows") : L("about \(count) fewer rows"))
                isMeasured = false
            } else {
                doubt = switch driver {
                case .mysql: L("The number of rows is an estimate that can be off by about half, too much to show a change")
                case .sqlserver: L("The number of rows is approximate, and it differs too little to show a change")
                default: L("The number of rows is an estimate that can be off by about a tenth, too much to show a change")
                }
            }
        }
        if let before = earlier.sizeBytes, let after = latest.sizeBytes {
            let measured = ObjectText.bytes(abs(after - before))
            let size = isSizeMeasured ? measured : L("about \(measured)"), grew = after > before
            if after == before {
                // InnoDB counts its pages anew only once a tenth of the rows
                // has changed
                // (https://dev.mysql.com/doc/refman/8.4/en/innodb-persistent-stats.html).
                parts.append(isSizeMeasured ? L("no change in size") : L("no change in the estimated size"))
            } else if let rows, rows.grew == grew {
                // One text, since a language can say "more" once for both.
                parts = [grew ? L("about \(rows.count) more rows, \(size) larger") : L("about \(rows.count) fewer rows, \(size) smaller")]
            } else {
                parts.append(grew ? L("\(size) larger") : L("\(size) smaller"))
            }
        }
        guard !parts.isEmpty else { return doubt.map { (words: $0, isMeasured: false) } }
        let change = parts.joined(separator: ", "), since = day(earlier.readAt, locale)
        let text = Calendar.current.isDate(latest.readAt, inSameDayAs: now)
            ? L("\(change) since \(since)") : L("\(change) from \(since) to \(day(latest.readAt, locale))")
        return (words: text.prefix(1).uppercased() + text.dropFirst(), isMeasured: isMeasured)
    }

    /// Whether two numbers of rows differ by more than their error.
    ///
    /// PostgreSQL updates its estimate by itself once a tenth of the rows and
    /// 50 more have changed
    /// (https://www.postgresql.org/docs/current/runtime-config-vacuum.html).
    /// That of InnoDB can be 40% to 50% off
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html).
    /// Each of the two numbers can be off, and the other way than the other
    /// one: a table of InnoDB that has not changed can be read as half its
    /// rows and then as one and a half times as many. SQL Server calls its
    /// number approximate and names no error
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-partitions-transact-sql),
    /// so it is treated with the care that PostgreSQL needs.
    private static func isClear(rows before: Int64, _ after: Int64, on driver: DriverID) -> Bool {
        let less = Double(min(before, after)), more = Double(max(before, after))
        if driver == .mysql { return more > 3 * less && more - less > 50 }
        return more - less > 100 + more / 5
    }

    private static func day(_ date: Date, _ locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
    }

    // MARK: Use of indexes

    /// The line below an index without a scan. Nil for one that was scanned
    /// or keeps values unique, and where the scans are not known.
    static func use(of index: IndexInfo, in history: ObjectHistory, locale: Locale = .current) -> String? {
        guard case .recorded(let recorded) = history, let use = recorded.indexes[index.name],
              use.hasNoScans(isUnique: index.isUnique) else { return nil }
        switch use.period {
        case .counted(let start, let wasReset, let watchedSince):
            let since = day(start, locale)
            let counted = wasReset
                ? L("0 scans on this server since the counters were reset on \(since); the index may be newer")
                : L("0 scans on this server since the counters began on \(since); the index may be newer")
            return watchedSince.map { counted + " · " + L("0 scans in every reading since \(day($0, locale))") } ?? counted
        case .watched(let since):
            return L("0 uses counted on this server in every reading since \(day(since, locale))")
        case .unknown:
            return L("0 uses counted on this server, which does not say since when it counts")
        }
    }

    /// What stands once below the indexes: that a line of `use(of:in:)` is no
    /// reason yet to drop one, or why there is none.
    static func useNote(for indexes: [IndexInfo], in history: ObjectHistory) -> String? {
        guard case .recorded(let recorded) = history else { return nil }
        let uses = indexes.compactMap { index in recorded.indexes[index.name].map { (use: $0, isUnique: index.isUnique) } }
        // Of one server, so all are alike.
        let isStartLoose = uses.contains { $0.use.isStartLoose }
        if uses.contains(where: { !$0.use.isCounted }) { return FindingWords.indexUseNotCounted(recorded.notCounted) }
        guard uses.contains(where: { $0.use.hasNoScans(isUnique: $0.isUnique) }) else { return nil }
        let isOnStandby = uses.contains { $0.use.isOnStandby }
        let need = isOnStandby
            ? L("An index without scans can still be needed: by a job at the end of a month or a year, or by queries on the primary, whose scans this standby does not count.")
            : L("An index without scans can still be needed: by a job at the end of a month or a year, or by queries on a standby, whose scans this server does not count.")
        return need + " " + (isStartLoose
            ? L("A restart and some other changes clear the counters, and a server that takes over has its own.")
            : L("A crash resets the counters, and a server that takes over has its own."))
    }
}
