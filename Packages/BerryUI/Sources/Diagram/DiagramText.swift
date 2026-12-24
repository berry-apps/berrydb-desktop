import BerryDiagram
import BerryDriverKit
import Foundation

/// The words around a diagram and on it.
enum DiagramText {
    static let systemImage = "rectangle.3.group"

    private static func localized(_ key: String.LocalizationValue, _ bundle: Bundle) -> String {
        String(localized: key, bundle: bundle)
    }

    /// Why a reading failed: the server's own words, or the app's where the
    /// app gave up.
    static func reason(for error: any Error, bundle: Bundle = berryModuleBundle) -> String {
        switch error {
        case DiagramReader.Failure.tookTooLong(let limit):
            localized("The server did not answer within \(limit.components.seconds) seconds.", bundle)
        case DiagramReader.Failure.databaseRefused(let name, let reason):
            localized("The server did not allow reading the database \(name): \(reason)", bundle)
        case is CancellationError:
            localized("The connection was closed.", bundle)
        default:
            error.localizedDescription
        }
    }

    // MARK: On the cards

    /// Stands on a card in place of its columns, so it has to be short.
    static func columnsNotRead(bundle: Bundle = berryModuleBundle) -> String { localized("Columns not read", bundle) }

    static func moreTables(_ count: Int, bundle: Bundle = berryModuleBundle) -> String {
        count == 1 ? localized("1 more table", bundle) : localized("\(count) more tables", bundle)
    }

    static func labels(for reading: DiagramReading, bundle: Bundle = berryModuleBundle) -> DiagramLabels {
        DiagramLabels(
            moreColumns: { $0 == 1 ? localized("1 more column", bundle) : localized("\($0) more columns", bundle) },
            noRelationships: titleOfUnconnectedCard(in: reading, bundle: bundle),
            readingColumns: localized("Reading columns…", bundle), noPermission: localized("Columns not visible", bundle),
            noLongerExists: localized("Does not exist", bundle)
        )
    }

    /// The title above a card that no line leads to. On the diagram of a
    /// table there is one at most: the table itself when it is a partition,
    /// or the card that counts the tables left out. For a table without keys,
    /// `notice` says so.
    private static func titleOfUnconnectedCard(in reading: DiagramReading, bundle: Bundle) -> String {
        if let whole = reading.partitionedRoot { return localized("Partition of \(whole)", bundle) }
        return reading.omittedTableCount > 0 ? localized("Also related", bundle) : ""
    }

    private static func hasNoKeys(_ reading: DiagramReading) -> Bool {
        reading.interruption == nil && reading.model.relationships.isEmpty && reading.model.tables.allSatisfy { $0.state == .loaded }
    }

    // MARK: Above the canvas

    /// What has to be said about a diagram that is not what a person expects.
    static func notice(
        for reading: DiagramReading, of table: String, on driver: DriverID, bundle: Bundle = berryModuleBundle
    ) -> String? {
        switch reading.interruption {
        case .stopped: return localized("Stopped before everything was read.", bundle)
        case .failed(let reason): return localized("The diagram is not complete. \(reason)", bundle)
        case nil: break
        }
        guard hasNoKeys(reading) else { return nil }
        return hidesKeys(driver)
            ? localized("No foreign key that this account can see leaves \(table) or points to it.", bundle)
            : localized("No foreign key leaves \(table), and none points to it.", bundle)
    }

    static func notReloaded(_ reason: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("The diagram was not reloaded. \(reason)", bundle)
    }

    // MARK: Below the canvas

    /// Whether the server can leave out a key without a sign. MySQL, MariaDB
    /// and SQL Server list a key only for an account that may see the table
    /// it belongs to.
    static func hidesKeys(_ driver: DriverID) -> Bool { driver == .mysql || driver == .sqlserver }

    /// What the diagram may lack, with the reason as the longer text.
    static func limit(
        of reading: DiagramReading, on driver: DriverID, bundle: Bundle = berryModuleBundle
    ) -> (label: String, explanation: String)? {
        guard hidesKeys(driver), reading.interruption == nil else { return nil }
        let explanation = localized(
            "This server lists a foreign key only for accounts that may see the table it belongs to. Other tables may refer to these without a sign of it here.",
            bundle
        )
        let count = reading.unnamedParentCount
        guard count > 0 else { return (localized("Only keys this account can see", bundle), explanation) }
        let unnamed = count == 1
            ? localized("1 key leads to a table this account cannot see", bundle)
            : localized("\(count) keys lead to tables this account cannot see", bundle)
        return (unnamed, explanation)
    }

    static func tableCount(of reading: DiagramReading, bundle: Bundle = berryModuleBundle) -> String {
        let count = reading.model.tables.count
        if reading.omittedTableCount > 0 {
            return localized("\(count) of \(count + reading.omittedTableCount) tables", bundle)
        }
        return count == 1 ? localized("1 table", bundle) : localized("\(count) tables", bundle)
    }

    /// - Parameter isConnectionLost: the diagram stays, and nothing can say
    ///   whether the tables have changed since.
    static func readAt(_ date: Date, isConnectionLost: Bool, locale: Locale = .current, bundle: Bundle = berryModuleBundle) -> String {
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
        return isConnectionLost
            ? localized("May be out of date. Read at \(time).", bundle) : localized("Read at \(time)", bundle)
    }

    /// With seconds: a second time within a minute has to look different.
    static func reloaded(at date: Date, locale: Locale = .current, bundle: Bundle = berryModuleBundle) -> String {
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: locale))
        return localized("Reloaded at \(time)", bundle)
    }

    static func progress(_ progress: DiagramLoader.Progress, of table: String, bundle: Bundle = berryModuleBundle) -> String {
        switch progress {
        case .keys: localized("Reading the foreign keys of \(table)…", bundle)
        case .columns(let count): count == 1 ? localized("Reading 1 table…", bundle) : localized("Reading \(count) tables…", bundle)
        }
    }

    static func copied(tableCount count: Int, hasPNG: Bool, hasPDF: Bool, bundle: Bundle = berryModuleBundle) -> String {
        guard hasPNG else {
            return hasPDF
                ? localized("Copied as PDF only. The diagram is too large for a PNG picture.", bundle)
                : localized("This diagram is too large to copy as a picture. Open fewer tables.", bundle)
        }
        return count == 1 ? localized("Picture of 1 table copied.", bundle) : localized("Picture of \(count) tables copied.", bundle)
    }

    /// - Parameter neighbourCount: nil while it is not known.
    static func summary(of table: String, neighbourCount: Int?, bundle: Bundle = berryModuleBundle) -> String {
        switch neighbourCount {
        case nil, 0: localized("Diagram of \(table)", bundle)
        case 1: localized("Diagram of \(table) and 1 related table", bundle)
        case .some(let count): localized("Diagram of \(table) and \(count) related tables", bundle)
        }
    }
}
