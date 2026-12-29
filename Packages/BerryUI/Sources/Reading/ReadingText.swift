import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// The words about a reading of a table, which come from what it asks for.
public enum ReadingText {
    static func title(_ reading: TableReading) -> String {
        let table = reading.table.name
        for case .withoutParent(let key) in reading.measures { return L("Look for rows of “\(table)” without a row in “\(key.parent.name)”") }
        return reading.measures.allSatisfy { $0 == .rows } ? L("Count the rows of “\(table)”") : L("Read the rows of “\(table)”")
    }

    /// What the button says that begins it.
    static func action(_ reading: TableReading) -> String {
        reading.measures.allSatisfy { $0 == .rows } ? L("Count") : L("Read Rows")
    }

    static func again(_ reading: TableReading) -> String {
        reading.measures.allSatisfy { $0 == .rows } ? L("Count Again") : L("Read Again")
    }

    public static func rows(_ count: Int64) -> String { count == 1 ? L("1 row") : L("\(count.formatted()) rows") }

    // MARK: What it takes

    /// How many rows the table has and how large it is, as far as that is
    /// known.
    static func size(_ cost: ReadingCost) -> String {
        let size = cost.tableBytes.map { ObjectText.bytes($0) }
        guard let count = cost.tableRows else {
            return [L("The number of rows is not known."), size.map { L("Size: \($0)") }].compactMap(\.self).joined(separator: " ")
        }
        let known = switch (cost.rowEvidence.count, cost.rowEvidence.source) {
        case (.exact, _): rows(count)
        case (_, .statistics?): L("The statistics say about \(rows(count))")
        case (_, .tableCount?), (_, .emptyStorage?), (_, .query?), (_, .storedSize?), (_, .catalog?), (_, .counters?), (_, .names?),
             (_, .definitionText?), (_, .unknown?), (_, nil):
            L("About \(rows(count))")
        }
        return [known, size].compactMap(\.self).joined(separator: ", ")
    }

    static func name(of way: ReadingWay) -> String {
        switch way {
        case .sample: L("Sample")
        case .parts: L("In parts")
        case .whole: L("In one go")
        }
    }

    /// A way beside its button. How it reads stands below, for the chosen one.
    static func label(_ offer: ReadingCost.Offer) -> String {
        guard let count = offer.rows else { return name(of: offer.way) }
        return name(of: offer.way) + " · " + L("about \(rows(count))")
    }

    static func explanation(of way: ReadingWay) -> String {
        switch way {
        case .sample: L("Reads some of the rows and leaves out the rest.")
        case .parts: L("Reads all rows in short statements, one after another. It can be paused.")
        case .whole: L("Reads all rows in one statement. It can be stopped but not paused. If it ends early, there is no number.")
        }
    }

    static func note(_ note: ReadingCost.Note) -> String {
        switch note {
        case .runsView: L("A query makes these rows, and it runs to its end.")
        case .noKey: L("The table has no key to read it by in parts.")
        case .noParameters: L("This connection takes no parameters, so BerryDB cannot read the table in parts.")
        case .planReadsAll: L("By the plan of the server, a whole table would be read again and again.")
        case .planNotShown: L("The server did not show its plan, so each part may read more than its rows.")
        case .costsMoney: L("The provider can charge for every row that is read.")
        case .groupsWholeColumn: L("The table is too large to group all values of a column in one statement.")
        }
    }

    /// The ways that cannot be chosen, each with the reason. Nobody misses a
    /// sample for a count alone.
    ///
    /// - Parameter shown: reasons that stand on the screen already.
    static func notOffered(_ cost: ReadingCost, countsOnly: Bool, besides shown: [ReadingCost.Note] = []) -> [String] {
        let ways = cost.notOffered.filter { !(countsOnly && $0.key.isSample) && !shown.contains($0.value) }
        return ways.sorted { place(of: $0.key) < place(of: $1.key) }.map { way, reason in
            L("\(name(of: way)) is not offered. \(note(reason))")
        }
    }

    private static func place(of way: ReadingWay) -> Int {
        switch way {
        case .sample: 0
        case .parts: 1
        case .whole: 2
        }
    }

    /// Where the reading ends at the latest.
    static func limits(_ limits: ReadingLimits, of way: ReadingWay) -> String {
        if way == .whole { return L("The statement ends after \(duration(limits.statement)) at the latest.") }
        let most = way == .parts ? limits.mostRows.map(rows) : nil
        return switch (limits.run < ReadingChoice.noLimit, most) {
        case (true, let most?): L("Ends after \(duration(limits.run)) or \(most) at the latest.")
        case (true, nil): L("Ends after \(duration(limits.run)) at the latest.")
        case (false, let most?): L("Ends after \(most) at the latest.")
        case (false, nil): L("Reads to the end of the table, however long that takes.")
        }
    }

    static func connection(rests: Bool, way: ReadingWay?) -> String {
        rests && way == .parts
            ? L("BerryDB reads on a connection of its own and rests between two parts.")
            : L("BerryDB reads on a connection of its own.")
    }

    /// In hours, minutes and seconds, as whole words.
    public static func duration(_ duration: Duration) -> String { duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide)) }

    // MARK: While it reads

    static func progress(percent: Int) -> String {
        let share = Self.share(percent)
        return L("\(share) read")
    }

    static func progress(rows count: Int64) -> String { L("\(rows(count)) read") }

    private static func share(_ percent: Int) -> String { (Double(percent) / 100).formatted(.percent.precision(.fractionLength(0))) }

    /// - Parameter run: the time for the reading while it goes on. One that
    ///   would take longer ends before, so the time left is not said then.
    static func progress(_ result: ReadingResult?, percent: Int?, within run: Duration? = nil) -> String {
        guard let result, result.rowsRead > 0 else { return L("Reading…") }
        let left = result.timeLeft.flatMap { left in run.map { left <= $0 } == true ? timeLeft(left) : nil }
        return [progress(rows: result.rowsRead), percent.map(share), left].compactMap(\.self).joined(separator: " · ")
    }

    private static func timeLeft(_ time: Duration) -> String {
        guard time >= .seconds(60) else { return L("Less than a minute at this pace") }
        let about = time.formatted(.units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 1))
        return L("About \(about) at this pace")
    }

    // MARK: How it ended

    /// Why the reading ended before the table did. Nil when it did not.
    static func end(of result: ReadingResult, isPaused: Bool) -> String? {
        switch result.end {
        case .finished, nil: return nil
        case .rowLimit: return L("Stopped at the limit. There can be more rows.")
        case .tableChanged: return L("The table changed while it was read, so its parts do not belong together. Start again.")
        case .notInParts(let cost):
            let reason = note(cost.notOffered[.parts] ?? .noKey)
            return L("The table cannot be read on in parts.") + " " + reason
        case .early(.stopped) where isPaused: return L("Paused")
        case .early(let reason): return FindingWords.reason(reason, isPartial: result.rowsRead > 0)
        }
    }

    /// For VoiceOver, whose focus can be elsewhere.
    static func spokenEnd(of result: ReadingResult, for reading: TableReading, isPaused: Bool) -> String {
        let count = result.number(.rows).flatMap { number in
            // The rows of a sample are not those of the table.
            number.value.map { number.evidence.count == .sample ? progress(rows: $0) : value(of: number.evidence, $0) }
        }
        return [title(reading), count, end(of: result, isPaused: isPaused)].compactMap(\.self).joined(separator: ". ")
    }

    /// A number of rows with what it is worth.
    static func value(of evidence: Evidence, _ count: Int64) -> String {
        evidence.count == .atLeast ? L("At least \(rows(count))") : rows(count)
    }

    /// Why it is not known what a reading takes.
    static func problem(_ error: any Error) -> String {
        switch error {
        case is SideConnectionInUse: L("Another reading of this connection is going on. Wait until it ends, or stop it.")
        case is SideReadTimedOut: L("The server did not answer in time.")
        case is SidePlanRefused:
            L("BerryDB cannot open a second connection to this database, so it does not read the table here. A query tab can.")
        default: QueryFailure(error).message
        }
    }
}

/// The limits that a person can choose.
enum ReadingChoice {
    /// Longer than anybody waits: a reading always has a time.
    static let noLimit: Duration = .seconds(366 * 86_400)
    static let statements: [Duration] = [.seconds(60), .seconds(300), .seconds(1_800)]
    static let runs: [Duration] = [.seconds(600), .seconds(1_800), .seconds(7_200), noLimit]
}

extension ReadingLimits {
    /// The time for the one statement of a reading in one go. The time for all
    /// of the reading grows with it, or it would end the statement before.
    var wholeStatement: Duration {
        get { statement }
        set {
            statement = newValue
            run = newValue + .seconds(600)
        }
    }
}
