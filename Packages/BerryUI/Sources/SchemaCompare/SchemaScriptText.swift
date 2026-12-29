import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words of a script for schema differences, on the screen and in its
/// comments.
enum SchemaScriptText {
    typealias Item = SchemaScriptItem

    // MARK: Differences

    /// What is done to the target, as in "Remove column “total”".
    static func title(_ item: Item) -> String {
        let name = item.sourceName ?? item.targetName
        switch item.id.action {
        case .create where item.id.part == .object: return L("Create \(noun(item, name))")
        case .create: return L("Add \(noun(item, name))")
        case .change: return L("Change \(noun(item, name))")
        case .drop: return L("Remove \(noun(item, item.targetName))")
        case .rename: return L("Rename \(noun(item, item.targetName)) to “\(item.sourceName ?? "")”")
        }
    }

    /// The same with the table it belongs to, for where that is not in sight.
    static func fullTitle(_ item: Item) -> String {
        switch item.id.part {
        case .object, .tableName: title(item)
        default: "\(item.id.object.qualifiedName): \(title(item))"
        }
    }

    private static func noun(_ item: Item, _ name: String?) -> String {
        switch item.id.part {
        case .object, .tableName:
            let name = name ?? item.id.object.name
            return item.id.object.kind == SchemaObjectKind.view.rawValue ? L("view “\(name)”") : L("table “\(name)”")
        case let .column(own), let .columnName(own): return L("column “\(name ?? own)”")
        case .columnOrder: return L("the order of the columns")
        case .primaryKey: return L("the primary key")
        case let .index(own): return L("index “\(name ?? own)”")
        case let .check(own): return L("check “\(name ?? own)”")
        case let .exclusion(own): return L("exclusion constraint “\(name ?? own)”")
        case let .foreignKey(own): return L("foreign key “\(name ?? own)”")
        case .options: return L("the options of the table")
        case .comment:
            return item.id.object.kind == SchemaObjectKind.view.rawValue ? L("the comment of the view") : L("the comment of the table")
        }
    }

    /// Why a difference has no statement.
    static func reason(_ obstacle: SchemaScriptObstacle, in builder: SchemaScriptBuilder?) -> String {
        switch obstacle {
        case .notRead(nil): L("Its definition was not read completely, so no statement is written for it.")
        case let .notRead(name?): L("“\(name)” was not read completely, so no statement is written for it.")
        case .sourceHides: L("The account of the source may not see everything. It can be there too, so removing it is not offered.")
        case let .schemaNotRead(.source, schema): L("The source was read without the schema “\(schema)”, so this can be there too. Removing it is not offered.")
        case let .schemaNotRead(.target, schema): L("The target was read without the schema “\(schema)”, so this can be there already.")
        case .notRecorded: L("A part of its definition was not recorded in the source, so no statement is written for it.")
        case .password: L("Its definition can hold a password, which BerryDB does not keep.")
        case .markInStatement: L("Its statement would hold “••••••” or “(kept back)”. These stand for a text that BerryDB does not keep.")
        case .columnOrder: L("The order of columns is only set when a table is made.")
        case .generatedColumn: L("A generated column cannot be changed here. Remove it and add it again by hand.")
        case .identity: L("This server cannot give an existing column an identity, or take it away.")
        case let .sequence(name): L("The default takes its numbers from the sequence “\(name)”, and sequences are not compared.")
        case .requiredColumn: L("SQLite does not add a required column without a default to an existing table.")
        case .defaultWorkedOut: L("SQLite does not add a column to an existing table when its default is worked out, as CURRENT_TIMESTAMP is.")
        case .columnCheck: L("The check is written at its column, and BerryDB does not change it there.")
        case .tableOfFile: L("SQLite has no statement for this on an existing table.")
        case .exclusion: L("BerryDB does not change exclusion constraints.")
        case .unfinishedIndex: L("The index in the source is not finished or cannot be used.")
        case let .stillReferenced(name): L("“\(name)” keeps a foreign key to it, also in the source. Removing the table could delete the rows there.")
        case .notEnforced: L("The source does not enforce it, or has not checked it on the existing rows. A statement would make another one.")
        case let .option(text): L("BerryDB has no statement for “\(text)”.")
        case .partitioned: L("The table is partitioned. Removing it would also remove its partitions and their rows, and they are not listed here.")
        case .materializedView: L("BerryDB does not change materialized views.")
        case .indexedView: L("The view has indexes, which would be lost when it is made again.")
        case let .needs(id): L("It needs another difference that is not in the script: \(builder?.item(id).map(fullTitle) ?? id.object.qualifiedName)")
        case let .otherMeaning(mode): L("In the sql_mode \(mode) of the target, this definition would mean something else, so no statement is written for it.")
        case let .blocked(edit): edit.sqlMode.map { reason(.otherMeaning(mode: $0), in: builder) } ?? blockedEditMessage(edit)
        case .noStatement: L("BerryDB has no statement for this on this server.")
        case .tableNotRead: L("The table could not be read from the target.")
        }
    }

    /// Why there are no files for a migration tool.
    static func reason(_ obstacle: SchemaScript.MigrationObstacle) -> String {
        switch obstacle {
        case .copiesTables:
            L("Not as a migration: SQLite copies a table here, and in the transaction of a migration tool that would delete rows of other tables. Save it as an SQL file instead.")
        case .standsAlone:
            L("Not as a migration: an index that lets others go on writing cannot be made in the transaction of a migration tool. Turn that off, or save it as an SQL file.")
        }
    }

    /// Said beside the files for a migration tool, which others will read.
    static func defaultsInFiles(_ columns: [String]) -> String {
        L("The files hold the default of these columns as the target has it, and it can hold a password: \(firstNames(columns)). Read the files before they go into a repository.")
    }

    /// What the way back does not bring back of something that was removed.
    private static func loss(_ obstacle: SchemaScriptObstacle, in builder: SchemaScriptBuilder?) -> String {
        switch obstacle {
        case let .option(text): L("“\(text)” is not set again.")
        case .password, .sequence, .requiredColumn, .defaultWorkedOut, .tableOfFile: reason(obstacle, in: builder)
        case let .otherMeaning(mode): L("In the sql_mode \(mode) of the target, a part of it comes back as something else.")
        default: L("Not all of its definition can be written.")
        }
    }

    static func conflict(_ item: Item, needs missing: [Item]) -> String {
        let names = missing.map(fullTitle).joined(separator: "; ")
        return L("Not selected: “\(fullTitle(item))” also needs a change that deletes data. Select that first: \(names)")
    }

    /// The script reads the target alone, so that is the side it is about.
    static func failure(_ error: any Error, _ names: SchemaScriptModel.Names) -> String {
        let failure = error as? SchemaSidesReader.SideFailure ?? SchemaSidesReader.SideFailure(side: .target, error: error)
        return SchemaCompareText.failure(failure, names.source, names.target)
    }

    // MARK: Statements

    /// What is said beside each statement. A warning that is true for several
    /// stands at the first.
    static func rows(
        of statements: [SchemaScript.Statement], isWayBack: Bool, server: SchemaServer, driver: DriverID, dialect: any SQLDialect,
        in builder: SchemaScriptBuilder?
    ) -> [SchemaScriptModel.Row] {
        let planned = statements.map(\.planned)
        let costs = server.costs(of: planned)
        let waiting = server.otherTablesWaiting(in: planned)
        let requirements = server.requirements(of: planned, dialect: dialect)
        var said: Set<String> = []
        var number = 0
        return statements.indices.map { place in
            let statement = statements[place]
            var texts = warnings(statement, driver)
            texts = texts.filter { said.insert($0).inserted }
            var notes = texts.map { SchemaNote(mark: .measured, text: $0) }
            let isSetting = statement.planned.online?.isSetting == true
            // A statement for a view has no change of the engine, and what it
            // costs is not known here.
            if let cost = costs[place], !statement.planned.changes.isEmpty {
                let table = statement.planned.changes.first?.table.name ?? ""
                notes.append(SchemaReviewText.note(of: cost, on: table, and: waiting[place], isOlderRule: server.isNewerThanRules))
            }
            notes += requirements[place].map { SchemaReviewText.note(of: $0, result: nil) }
            notes += online(statement.planned, cost: costs[place], engine: server.engine)
            notes += SchemaReviewText.oldNames(in: statement.planned) + SchemaReviewText.losses(in: statement.planned)
            if !isSetting { number += 1 }
            let reasons = statement.items.compactMap { builder?.item($0) }.map { item in
                SchemaScriptModel.Reason(id: item.id, text: isWayBack ? L("Undoes: \(fullTitle(item))") : fullTitle(item))
            }
            return SchemaScriptModel.Row(
                id: statement.id, number: isSetting ? nil : number, sql: statement.sql, reasons: reasons, notes: notes
            )
        }
    }

    /// The warnings of a review, but for those that tell what the app does
    /// around a statement: a file is run by something else.
    private static func warnings(_ statement: SchemaScript.Statement, _ driver: DriverID) -> [String] {
        var planned = statement.planned
        var texts: [String] = []
        for note in statement.notes {
            switch note {
            case let .viewMadeAgain(name):
                texts.append(L("The view “\(name)” is removed and made again. The rights to it, the comments of its columns and its triggers are lost."))
            case .withoutData: texts.append(L("Brings back the structure, not the data that was deleted or converted."))
            case .tableWithoutData:
                texts.append(L("Brings back the columns, keys and indexes. The data, the triggers and the rights to the table are not restored."))
            case .definerChanges:
                texts.append(L("Whoever runs this becomes the definer of the view, and its readers then read with that account’s rights."))
            case let .needsType(name): texts.append(L("Needs the type \(name). No column of the target uses it yet, so create it first if it is missing."))
            case let .needsCast(type): texts.append(L("PostgreSQL does not turn text into \(type) by itself and refuses this. Add USING with the conversion by hand."))
            case let .implicitValue(column):
                texts.append(L("Rows that are there get a value such as 0 or an empty text in “\(column)”, because it is required and has no default."))
            }
        }
        if planned.risks.remove(.tableCopied) != nil {
            texts.append(L("SQLite cannot make this change in the table itself, so a copy of the table takes its place. Make a backup first."))
        }
        if planned.risks.remove(.foreignKeyGap) != nil {
            texts.append(L("The old foreign key is removed before the new one is added. If the server refuses the new one, the old one stays removed."))
        }
        if planned.risks.remove(.indexRebuild) != nil {
            texts.append(L("The index is removed and built again. Until that is done, queries cannot use it."))
        }
        if planned.sql.hasPrefix("PRAGMA foreign_key_check") {
            texts.append(L("Lists rows that refer to a row that is not there. It stops nothing: if it lists any, run ROLLBACK in place of COMMIT."))
        }
        return texts + alterationWarnings(for: [planned], driver: driver)
    }

    private static func online(_ statement: PlannedStatement, cost: StatementCost?, engine: KeptPlan.Engine?) -> [SchemaNote] {
        switch statement.online {
        case .lockLimit:
            let text = statement.sql.hasPrefix("SET LOCAL ") ? L("The limit ends with the transaction.")
                : L("The limit stays for the session, so run the script on a connection of its own.")
            return [SchemaNote(mark: .measured, text: text)]
        case .validation:
            let text = L("Checks the rows that are there. If one breaks the rule, this statement fails, and the constraint stays for new and changed rows.")
            return [SchemaNote(mark: .measured, text: text)]
        case nil, .noLockLimit, .concurrentIndex, .unvalidated, .onlineOrRefused:
            return SchemaReviewText.online(statement, cost: cost, engine: engine)
        }
    }

    // MARK: The whole script

    /// What should be known about all of the statements.
    static func remarks(on script: SchemaScript, isWayBack: Bool, in builder: SchemaScriptBuilder?) -> [String] {
        let statements = isWayBack ? script.wayBack : script.statements
        var lines: [String] = []
        if script.isWayBackPartial {
            lines.append(L("The way back is not complete: BerryDB has no statement for a part of it."))
            let written = Set(script.statements.flatMap(\.items))
            for item in builder?.items ?? [] where written.contains(item.id) {
                guard let obstacle = item.unrestored else { continue }
                lines.append(L("Not restored in full: \(fullTitle(item)). \(loss(obstacle, in: builder))"))
            }
        }
        if script.needsCastOnWayBack {
            lines.append(L("On the way back PostgreSQL refuses to turn text into another type until a conversion is added by hand."))
        }
        if !isWayBack, !script.columnsAtEnd.isEmpty {
            let names = script.columnsAtEnd.compactMap { builder?.item($0) }.map { "\($0.id.object.qualifiedName).\($0.sourceName ?? "")" }
            lines.append(L("These columns stand elsewhere in the source and come last in the target: \(names.joined(separator: ", "))"))
        }
        if !isWayBack, let builder {
            let keptBack = builder.columnsKeptBack(in: script)
            if !keptBack.defaults.isEmpty {
                let names = keptBack.defaults.joined(separator: ", ")
                lines.append(L("The default of these columns can hold a password and is not known here. A new column is made without it, and an existing one stays as it is: \(names)"))
            }
            if !keptBack.comments.isEmpty {
                let names = keptBack.comments.joined(separator: ", ")
                lines.append(L("The comment of these columns can hold a password and is not known here. A new column is made without it, and an existing one stays as it is: \(names)"))
            }
        }
        let functions: [String] = isWayBack ? [] : builder?.functionsWithoutSchema(in: script) ?? []
        if !functions.isEmpty {
            lines.append(L("The history does not tell the schema of these functions in defaults. Check that the target finds the right ones: \(functions.joined(separator: ", "))"))
        }
        if !isWayBack {
            let written = Set(script.statements.flatMap(\.items))
            let open = (builder?.items ?? []).filter { $0.mayBeRename && written.contains($0.id) }.map(fullTitle)
            if !open.isEmpty {
                lines.append(L("This may be a rename, which would keep the data. Answer that under Differences first: \(open.joined(separator: "; "))"))
            }
        }
        if statements.contains(where: { $0.planned.online?.standsAlone == true }) { lines.append(SchemaReviewText.severalSteps()) }
        if script.changesSessionMode(in: statements) {
            lines.append(L("The script changes sql_mode for its session and sets it back at the end. If it stops before that, run its last two lines or close the connection."))
        }
        if script.engine == .sqlite, !statements.isEmpty {
            // https://www.sqlite.org/cli.html
            lines.append(L("Run it with a client that stops at the first error, as sqlite3 -bail does."))
        }
        return lines
    }

    /// The comment on top of a text. It says what the screen says, for a
    /// person who has the file alone.
    /// - Parameter doubts: what the comparison could not tell.
    /// - Parameter isUnchecked: whether the last look at the target failed.
    static func header(
        _ names: SchemaScriptModel.Names, _ script: SchemaScript, version: String, readAt: Date, isWayBack: Bool, chosen: Set<Item.ID>,
        doubts: [String], isUnchecked: Bool, in builder: SchemaScriptBuilder?
    ) -> [String] {
        let title = isWayBack ? L("Way back for \(names.target)") : L("Changes for \(names.target)")
        let engine = "\(SchemaCompareText.engine(script.engine)) \(version)"
        var lines = [title, L("Source: \(names.source)"), L("Target read at \(readAt.formatted(.iso8601)), \(engine)")]
        if isUnchecked { lines.append(L("The target could not be reached when this was saved, so it can have changed since then.")) }
        lines += remarks(on: script, isWayBack: isWayBack, in: builder)
        guard !isWayBack, let builder else { return lines }
        return lines + doubts + leftOut(script, chosen, builder)
    }

    /// The differences that have no statement in the file, and why.
    private static func leftOut(_ script: SchemaScript, _ chosen: Set<Item.ID>, _ builder: SchemaScriptBuilder) -> [String] {
        var lines: [String] = []
        /// Everything in a schema that one side was read without is one line.
        var schemas: [(obstacle: SchemaScriptObstacle, count: Int)] = []
        for item in builder.items {
            guard let obstacle = item.obstacle ?? script.left[item.id] else { continue }
            if case .schemaNotRead = obstacle {
                if let place = schemas.firstIndex(where: { $0.obstacle == obstacle }) {
                    schemas[place].count += 1
                } else {
                    schemas.append((obstacle: obstacle, count: 1))
                }
            } else {
                let text = "\(fullTitle(item)). \(reason(obstacle, in: builder))"
                lines.append(L("Not in this script: \(text)"))
            }
        }
        for (obstacle, count) in schemas {
            guard case let .schemaNotRead(side, schema) = obstacle else { continue }
            lines.append(
                side == .source ? L("Not in this script: removing \(count) tables and views in “\(schema)”. The source was read without that schema.")
                    : L("Not in this script: creating \(count) tables and views in “\(schema)”. The target was read without that schema.")
            )
        }
        let open = builder.items.filter { $0.obstacle == nil && !chosen.contains($0.id) }
        let unasked = open.filter { !builder.usual.contains($0.id) }.count
        if unasked > 0 { lines.append(L("Not selected because they delete data or need a change that does: \(unasked).")) }
        if open.count > unasked { lines.append(L("Other differences that were not selected: \(open.count - unasked).")) }
        return lines
    }
}
