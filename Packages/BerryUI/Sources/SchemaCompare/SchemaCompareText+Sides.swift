import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words for a side that is a past state or a file.
extension SchemaCompareText {
    /// To the second: two checks of a history can be within a minute.
    static func text(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .standard) }

    /// The name of a side with the time whose schema it is.
    static func dated(_ name: String, _ origin: SchemaSideOrigin, _ date: Date) -> String {
        switch origin {
        case .now: L("\(name), read on \(text(date))")
        case .recorded: L("\(name), as recorded on \(text(date))")
        case let .point(point): L("\(name), named point “\(point.name)” of \(text(point.takenAt))")
        case .file: L("\(name), saved on \(text(date))")
        }
    }

    static func waiting(_ side: String, _ origin: SchemaSideOrigin) -> String {
        if case .now = origin { return L("\(side): connecting and listing tables…") }
        return L("\(side): waiting for the other side…")
    }

    // MARK: Choosing

    static func span(_ span: RecordedSchemaSpan) -> String {
        L("Recorded from \(text(span.from)) to \(text(span.to)). A later date shows the last check.")
    }

    static func file(_ snapshot: SchemaSnapshot) -> String {
        let server = [engine(snapshot.engine), snapshot.version].filter { !$0.isEmpty }.joined(separator: " ")
        return L("Schema file of \(server), saved on \(text(snapshot.readAt))")
    }

    /// Why a past state or a file cannot be a side.
    static func reason(_ error: any Error) -> String {
        switch error {
        case RecordedSchemaReader.Refusal.nothingRecorded:
            return L("Nothing is recorded for this connection yet. The history begins when the connection is opened and its schema is read for the first time.")
        case let RecordedSchemaReader.Refusal.tooEarly(earliest):
            return L("The details of that date are not recorded or no longer kept. The earliest date that can be used is \(text(earliest)).")
        case let RecordedSchemaReader.Refusal.schemasNotRecorded(schemas):
            return L("These schemas were not recorded all the time since that date: \(schemas.joined(separator: ", ")).")
        case RecordedSchemaReader.Refusal.engineNotCompared:
            return L("The schema of this kind of database cannot be compared.")
        case SchemaPoints.Refusal.deleted:
            return SchemaPointText.deleted
        case SchemaFile.Failure.tooLarge:
            return L("The schema file is larger than 64 MB, the most that BerryDB opens.")
        case SchemaFile.Failure.notSchemaFile:
            return L("This is not a schema file of BerryDB.")
        case SchemaFile.Failure.damaged:
            return L("The schema file is damaged: a part of it is missing or was changed so that it cannot be read.")
        case let SchemaFile.Failure.newerVersion(version):
            return L("The schema file was written by a newer version of BerryDB (format \(version), this version reads up to \(SchemaFile.version)). Update BerryDB to open it.")
        case let SchemaFile.Failure.unknownEngine(engine):
            return L("The schema file is of a kind of database that this version of BerryDB does not know: \(engine). Update BerryDB to open it.")
        case let SchemaFile.Failure.schemasNotCovered(schemas):
            return L("The schema file does not cover these schemas: \(schemas.joined(separator: ", ")).")
        default:
            return error.localizedDescription
        }
    }

    // MARK: Saving

    /// Said before a file is saved, so it promises only what holds for every
    /// definition: the texts are the server's own.
    static func fileContents(_ driver: DriverID?) -> String {
        let contents = L("The file holds the structure of the database: tables, columns, defaults, constraints, indexes, foreign keys, comments and the text of views, with the engine and its version. View queries, defaults, checks and comments can contain values, such as data or the name of a host, a user or a file. Passwords that BerryDB recognizes in them are replaced. BerryDB itself adds no rows and no host, user or connection name.")
        guard driver == .sqlserver else { return contents }
        return contents + " " + L("It also names the database, because definitions on SQL Server can contain that name.")
    }

    /// Asked before a file is written with the defaults of `columns`.
    static func defaultsInFile(_ columns: [String]) -> String {
        let list = [L("The names of these columns say that their default can hold a password, a key or a token:")] + UnsavedWorkAlert.list(columns)
        return list.joined(separator: "\n") + "\n\n"
            + L("Only these defaults are masked. Checks, comments and view queries stay as they are. Later comparisons and scripts leave masked defaults out. Everyone who reads the file can see kept values.")
    }

    // MARK: Result

    static func unknownRights(_ side: String) -> String {
        L("It is not known whether the account of “\(side)” saw everything at that time, so there can be more differences.")
    }

    static func unchecked(_ side: String, _ span: RecordedSchemaSpan) -> String {
        L("“\(side)” is as it was last checked, on \(text(span.from)). Changes found on \(text(span.to)) can be older than the chosen date.")
    }

    static var unknownCollation: String {
        L("The default collation of a database was not recorded. Columns without a collation of their own follow it, so they can sort and compare text differently.")
    }

    /// What the past or a file does not tell, a line for each reason.
    static func unrecorded(in comparison: SchemaComparison, _ source: String, _ target: String) -> [String] {
        var lines = comparison.uncovered.map { part in
            let side = part.side == .source ? source : target
            return L("“\(side)” does not cover these schemas, so they were left out: \(firstNames(part.schemas)).")
        }
        let partly = comparison.partlyComparedDefaults
        if !partly.isEmpty {
            lines.append(L("What is known of these defaults is the same. A part that can hold a password was not compared: \(firstNames(partly))."))
        }
        let keptBack = comparison.uncomparedDefaults
        if !keptBack.isEmpty {
            lines.append(L("These defaults can hold a password and are not kept, so they were not compared: \(firstNames(keptBack))."))
        }
        let onBoth = comparison.entries.filter { $0.source != nil && $0.target != nil }
        // The defaults were recorded, and the line above has them.
        let unrecorded = onBoth.map { entry in entry.unrecorded.filter { !$0.isKeptBackDefault(of: entry.object($0.side)) } }.filter { !$0.isEmpty }
        if !unrecorded.isEmpty {
            var line = L("Tables and views with facts that were not recorded: \(unrecorded.count). Those facts are left out and not counted as differences.")
            let facts = Set(unrecorded.joined().compactMap(\.fact)).sorted().map(fact)
            if !facts.isEmpty { line += " " + L("Not recorded: \(facts.joined(separator: "; ")).") }
            lines.append(line)
        }
        return lines + withoutTableComments(comparison, source, target)
    }

    /// A recorded schema has some of the comments while only a part of it was
    /// read again since the app began to record them.
    private static func withoutTableComments(_ comparison: SchemaComparison, _ source: String, _ target: String) -> [String] {
        let without = SchemaComparison.Side.allCases.filter(comparison.sidesWithoutTableComments.contains)
        func names(_ sides: [SchemaComparison.Side]) -> String {
            sides.map { "“\($0 == .source ? source : target)”" }.joined(separator: ", ")
        }
        let partly = without.filter { side in comparison.entries.contains { $0.object(side)?.rules?.comment != nil } }
        let wholly = without.filter { !partly.contains($0) }
        var lines: [String] = []
        if !wholly.isEmpty { lines.append(L("Comments of tables and views were not recorded in \(names(wholly)), so they are not compared.")) }
        if !partly.isEmpty { lines.append(L("Comments of some tables and views were not recorded in \(names(partly)), so those are not compared.")) }
        return lines
    }

    static func unrecorded(_ gap: SchemaComparison.Gap, of object: SchemaSnapshot.Object?, in side: String) -> String {
        if gap.part == nil, gap.fact == nil {
            switch object?.unread {
            case .refused?: return L("\(side): not recorded, because the account could not see it.")
            case .failed?, .noAnswer?, nil: return L("\(side): not recorded. The table or view was listed, but not described.")
            }
        }
        if let text = keptBack(gap, of: object, in: side) { return text }
        let what = [gap.part, gap.fact.map(fact)].compactMap { $0 }.joined(separator: ": ")
        return L("\(side): “\(what)” was not recorded.")
    }

    private static func fact(_ name: String) -> String {
        switch name {
        case "rules": L("Constraints, indexes and foreign keys")
        case "columns": L("Collation, comment, identity and expression of columns")
        case "indexes": L("Details of indexes")
        case "key_rules": L("ON DELETE, ON UPDATE and state of foreign keys")
        case "column_order": L("Order of columns")
        case "type_length": L("Length and precision of types")
        case "generated_type": L("Type of generated columns")
        default: SchemaChangeText.ruleName(name)
        }
    }

    /// What a comparison with the recorded past never tells.
    static func recordedLimits(of comparison: SchemaComparison, _ engine: SchemaSnapshot.Engine) -> [String] {
        guard comparison.sourceOrigin == .history || comparison.targetOrigin == .history else { return [] }
        var limits = [
            L("The past is what the checks of the schema found. A change that was made and undone between two checks is not in it, and a change counts from the check that found it."),
        ]
        switch engine {
        case .mysql, .mariadb:
            limits.append(L("The history does not tell a text from an expression of the same letters as the default of a column."))
        case .sqlserver:
            limits.append(L("The history does not say which names the server chose, so names that look like it are taken for such."))
        case .postgres:
            limits.append(L("The history leaves out the schema of a type, a function or a sequence that the account finds without it. Where one side leaves it out, the schema is not compared."))
        case .sqlite: break
        }
        return limits
    }
}
