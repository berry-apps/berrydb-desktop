import BerryDiagram
import BerryDriverKit
import Foundation

/// The words around a diagram and on it.
enum DiagramText {
    static let systemImage = "rectangle.3.group"

    static func localized(_ key: String.LocalizationValue, _ bundle: Bundle) -> String {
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

    static func name(of group: DiagramGrouping.Group, bundle: Bundle = berryModuleBundle) -> String {
        group.name ?? localized("Other tables", bundle)
    }

    /// On its card, in the size of a name, which can be read at any zoom.
    static func title(of group: DiagramGrouping.Group, bundle: Bundle = berryModuleBundle) -> String {
        name(of: group, bundle: bundle) + " · " + tables(group.tables.count, bundle)
    }

    private static func tables(_ count: Int, _ bundle: Bundle) -> String {
        count == 1 ? localized("1 table", bundle) : localized("\(count) tables", bundle)
    }

    static func labels(for reading: DiagramReading, bundle: Bundle = berryModuleBundle) -> DiagramLabels {
        DiagramLabels(
            moreColumns: { $0 == 1 ? localized("1 more column", bundle) : localized("\($0) more columns", bundle) },
            fewerColumns: localized("Show fewer columns", bundle),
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
        // After that, there can be cards of any kind.
        guard reading.choice.removed.isEmpty else { return "" }
        if !reading.groups.isEmpty { return reading.groupsHaveKeys ? localized("No foreign keys to other groups", bundle) : "" }
        if reading.root == nil, !reading.model.relationships.isEmpty { return localized("No foreign keys to tables on this diagram", bundle) }
        if let whole = reading.partitionedRoot { return localized("Partition of \(whole)", bundle) }
        return reading.omittedTableCount > 0 ? localized("Also related", bundle) : ""
    }

    private static func hasNoKeys(_ reading: DiagramReading) -> Bool {
        reading.interruption == nil && reading.choice.removed.isEmpty && reading.model.relationships.isEmpty
            && reading.model.guesses.isEmpty && reading.model.tablesWithHiddenKeys.isEmpty
            && reading.model.tables.allSatisfy { $0.state == .loaded }
    }

    // MARK: Above the canvas

    /// What has to be said about a diagram that is not what a person expects.
    /// - Parameter isGroup: The tables are one group of a schema. They can
    ///   have keys to the other groups.
    static func notice(
        for reading: DiagramReading, of table: String, isGroup: Bool = false, on driver: DriverID, bundle: Bundle = berryModuleBundle
    ) -> String? {
        switch reading.interruption {
        case .stopped: return localized("Stopped before everything was read.", bundle)
        case .failed(let reason): return localized("The diagram is not complete. \(reason)", bundle)
        case nil: break
        }
        if !reading.groups.isEmpty {
            let count = localized("\(table) has \(reading.tablesToChoose.count) tables, too many for one diagram. Open a group to see its tables, or type the name of a table.", bundle)
            return reading.groupsHaveKeys ? count : count + " " + noKeys(in: table, on: driver, bundle)
        }
        if isGroup, !reading.tablesToChoose.isEmpty {
            return localized("These are \(reading.tablesToChoose.count) tables, too many for one diagram. Choose the table to start with. Related tables can be added to its diagram.", bundle)
        }
        if !reading.tablesToChoose.isEmpty {
            return localized("\(table) has \(reading.tablesToChoose.count) tables, too many for one diagram. Choose the table to start with. Related tables can be added to its diagram.", bundle)
        }
        if reading.root == nil, reading.choice.removed.isEmpty, reading.model.tables.isEmpty { return localized("\(table) has no tables.", bundle) }
        if let likely = reading.likely { return self.likely(reading.model.likelyCount, likely, bundle) }
        guard hasNoKeys(reading) else { return nil }
        if reading.root == nil {
            let reason = isGroup
                ? localized("No foreign key was found between these tables, so no lines are drawn.", bundle) : noKeys(in: table, on: driver, bundle)
            return reason + " " + localized("Their keys and columns are shown.", bundle)
        }
        return hidesKeys(driver)
            ? localized("No foreign key that this account can see leaves \(table) or points to it.", bundle)
            : localized("No foreign key leaves \(table), and none points to it.", bundle)
    }

    private static func noKeys(in schema: String, on driver: DriverID, _ bundle: Bundle) -> String {
        hidesKeys(driver)
            ? localized("This account can see no foreign keys in \(schema), so no lines are drawn between the tables.", bundle)
            : localized("\(schema) has no foreign keys, so no lines are drawn between the tables.", bundle)
    }

    static func notReloaded(_ reason: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("The diagram was not reloaded. \(reason)", bundle)
    }

    static func notAdded(_ reason: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("No tables were added. \(reason)", bundle)
    }

    // MARK: Below the canvas

    /// - Parameter further: how many tables more refer to `table`.
    static func added(_ count: Int, further: Int, to table: String, on driver: DriverID, bundle: Bundle = berryModuleBundle) -> String {
        if count == 0 {
            return hidesKeys(driver)
                ? localized("No other table that this account can see refers to \(table).", bundle)
                : localized("No other table refers to \(table).", bundle)
        }
        let added = count == 1 ? localized("1 table added.", bundle) : localized("\(count) tables added.", bundle)
        guard further > 0 else { return added }
        return added + " " + (further == 1
            ? localized("1 more table refers to \(table).", bundle) : localized("\(further) more tables refer to \(table).", bundle))
    }

    static func removed(_ table: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("\(table) taken off the diagram.", bundle)
    }

    static func putBack(_ count: Int, bundle: Bundle = berryModuleBundle) -> String {
        count == 1 ? localized("1 table put back.", bundle) : localized("\(count) tables put back.", bundle)
    }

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
        let partial = reading.model.tablesWithHiddenKeys.count
        if partial > 0 {
            let label = partial == 1
                ? localized("Keys of 1 table not drawn: some of their columns are hidden", bundle)
                : localized("Keys of \(partial) tables not drawn: some of their columns are hidden", bundle)
            return (label, explanation)
        }
        let count = reading.unnamedParentCount
        guard count > 0 else { return (localized("Only keys this account can see", bundle), explanation) }
        let unnamed = count == 1
            ? localized("1 key leads to a table this account cannot see", bundle)
            : localized("\(count) keys lead to tables this account cannot see", bundle)
        return (unnamed, explanation)
    }

    static func tableCount(of reading: DiagramReading, bundle: Bundle = berryModuleBundle) -> String {
        let count = max(reading.model.tables.count, reading.tablesToChoose.count)
        if reading.omittedTableCount > 0 {
            return localized("\(count) of \(count + reading.omittedTableCount) tables", bundle)
        }
        return tables(count, bundle)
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
        case .portion(let read, let count): localized("Reading table \(read + 1) of \(count)…", bundle)
        case .columns(let count): count == 1 ? localized("Reading 1 table…", bundle) : localized("Reading \(count) tables…", bundle)
        }
    }

    static func copied(
        tableCount count: Int, areGroups: Bool = false, hasPNG: Bool, hasPDF: Bool, bundle: Bundle = berryModuleBundle
    ) -> String {
        guard hasPNG else {
            return hasPDF
                ? localized("Copied as PDF only. The diagram is too large for a PNG picture.", bundle)
                : localized("This diagram is too large to copy as a picture. Open fewer tables.", bundle)
        }
        if areGroups { return localized("Picture of \(count) groups copied.", bundle) }
        return count == 1 ? localized("Picture of 1 table copied.", bundle) : localized("Picture of \(count) tables copied.", bundle)
    }

    static func copied(tableCount count: Int, as format: DiagramCopyFormat, bundle: Bundle = berryModuleBundle) -> String {
        count == 1
            ? localized("Copied 1 table as \(format.rawValue).", bundle) : localized("Copied \(count) tables as \(format.rawValue).", bundle)
    }

    /// The text formats have what the server has.
    static func planLeftOut(bundle: Bundle = berryModuleBundle) -> String {
        localized("Planned changes are not included.", bundle)
    }

    static func all(tableCount count: Int, areGroups: Bool, bundle: Bundle = berryModuleBundle) -> String {
        if areGroups { return localized("All \(count) groups", bundle) }
        return count == 1 ? localized("1 table", bundle) : localized("All \(count) tables", bundle)
    }

    /// The tables that a selection leaves bright, by the name of the first.
    static func selected(_ table: String, others count: Int, bundle: Bundle = berryModuleBundle) -> String {
        switch count {
        case 0: localized("\(table) alone", bundle)
        case 1: localized("\(table) and 1 connected table", bundle)
        default: localized("\(table) and \(count) connected tables", bundle)
        }
    }

    static func pixels(_ size: CGSize, locale: Locale = .current, bundle: Bundle = berryModuleBundle) -> String {
        let (width, height) = (Int(size.width).formatted(.number.locale(locale)), Int(size.height).formatted(.number.locale(locale)))
        return localized("\(width) × \(height) pixels", bundle)
    }

    static func saved(_ file: String, bundle: Bundle = berryModuleBundle) -> String { localized("\(file) saved.", bundle) }

    /// What the statements need to run. Nil when they make all of it.
    static func incomplete(without tables: [TableRef], bundle: Bundle = berryModuleBundle) -> String? {
        guard !tables.isEmpty else { return nil }
        // Never "1 more", which takes as much room as the name.
        let isLong = tables.count > 7
        let names = tables.prefix(isLong ? 6 : 7).map(\.name).joined(separator: ", ")
        return isLong
            ? localized("Not complete: foreign keys lead to \(names) and \(tables.count - 6) more tables that this file does not make.", bundle)
            : localized("Not complete: foreign keys lead to tables that this file does not make: \(names).", bundle)
    }

    /// What is on the diagram and has no place in the format, counted by kind.
    /// Empty when the text has all of it.
    /// - Parameter ofFile: also says what the cards leave out, as the text
    ///   does, and that the text does not hold where they are.
    static func notIncluded(_ losses: [TextLoss], ofFile: Bool = false, bundle: Bundle = berryModuleBundle) -> [String] {
        let columns = ofFile ? losses.first { $0.kind == .columnsLeftOut }?.subjects.count ?? 0 : 0
        let leftOut = switch columns {
        case 0: [String]()
        case 1: [localized("1 column in no primary or foreign key", bundle)]
        default: [localized("\(columns) columns in no primary or foreign key", bundle)]
        }
        let places = ofFile ? [localized("the positions of the tables", bundle)] : []
        let missing = places + leftOut + losses.compactMap { missingPart($0, bundle) }
        var sentences: [String] = []
        if !missing.isEmpty { sentences.append(localized("Not included: \(missing.joined(separator: ", ")).", bundle)) }
        if losses.contains(where: { $0.kind == .tooLongToDraw }) {
            sentences.append(localized("Too long for most viewers to draw.", bundle))
        }
        return sentences
    }

    /// Nil for what the diagram leaves out too, for what the text itself says,
    /// in a word next to the key or in a comment, and for what has a sentence
    /// of its own.
    private static func missingPart(_ loss: TextLoss, _ bundle: Bundle) -> String? {
        let count = loss.subjects.count
        func counted(_ one: String.LocalizationValue, _ many: String.LocalizationValue) -> String {
            localized(count == 1 ? one : many, bundle)
        }
        return switch loss.kind {
        case .keysInComments: counted("1 foreign key", "\(count) foreign keys")
        case .tablesWithoutColumns: counted("1 table without columns", "\(count) tables without columns")
        case .names: counted("the exact spelling of 1 name", "the exact spelling of \(count) names")
        case .schemaName: localized("the schema name", bundle)
        case .nullability: counted("that 1 column may be NULL", "that \(count) columns may be NULL")
        case .uniqueKeys: counted("1 unique key", "\(count) unique keys")
        case .keyNames: counted("1 key name", "\(count) key names")
        case .actions: counted("the ON DELETE or ON UPDATE of 1 key", "the ON DELETE or ON UPDATE of \(count) keys")
        case .columnsNotRead, .uniqueKeysNotRead, .columnsLeftOut, .parentNotKnown, .parentNotOnDiagram,
             .keyColumnsNotKnown, .repeatedKeys, .notEnforced, .notValidated, .enforcementNotKnown, .periods,
             .actionColumns, .severalSelfReferences, .tooLongToDraw: nil
        }
    }

    /// - Parameter tableCount: nil while it is not known.
    static func summary(ofSchema schema: String, tableCount: Int?, bundle: Bundle = berryModuleBundle) -> String {
        switch tableCount {
        case nil, 0: localized("Diagram of \(schema)", bundle)
        case 1: localized("Diagram of \(schema) with 1 table", bundle)
        case .some(let count): localized("Diagram of \(schema) with \(count) tables", bundle)
        }
    }

    static func summary(ofSchema schema: String, groupCount: Int, bundle: Bundle = berryModuleBundle) -> String {
        localized("Diagram of \(schema) with \(groupCount) groups of tables", bundle)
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
