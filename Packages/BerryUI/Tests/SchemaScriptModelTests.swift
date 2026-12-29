@testable import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLite
import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryUI

/// A target without a server, for the tests and the pictures of the script.
@MainActor
final class ScriptTarget {
    let source: SchemaSnapshot
    let compared: SchemaSnapshot
    /// What the target has now.
    var objects: [SchemaSnapshot.Object]
    var error: (any Error)?
    private(set) var reads: [Set<SchemaObjectKey>?] = []

    /// - Parameter schemas: those the source was read with, or nil for all.
    init(_ source: [SchemaSnapshot.Object], _ target: [SchemaSnapshot.Object], schemas: [String]? = nil) {
        var from = ComparedShops.snapshot(source)
        from.limitedTo = schemas
        self.source = from
        compared = ComparedShops.snapshot(target)
        objects = target
    }

    /// Two small shops: a table to create, a column to add with its index, and
    /// a table and a column that would be deleted.
    static func shops() -> ScriptTarget {
        typealias Shops = ComparedShops
        let index = TableRules.Index(name: "orders_total", method: "btree", isUnique: false, parts: [.init("total")])
        return ScriptTarget(
            [Shops.table("coupons", [("id", "bigint")]), Shops.table("orders", [("id", "bigint"), ("total", "bigint")], rules: TableRules(indexes: [index]))],
            [Shops.table("audit", [("id", "bigint")]), Shops.table("orders", [("id", "bigint"), ("total", "bigint"), ("note", "text")])]
        )
    }

    /// The designs a server would give for `objects`.
    private func design(_ key: SchemaObjectKey) -> TableDesign? {
        guard let object = objects.first(where: { $0.key == key }) else { return nil }
        var design = SchemaScriptSpelling(engine: .postgres, dialect: PostgresDialect()).table(object)
        for place in design.columns.indices {
            let column = design.columns[place]
            design.columns[place].definition = ColumnDefinition(
                name: column.name, type: column.type, isNullable: column.isNullable, defaultValue: column.defaultValue
            )
        }
        if design.checks == nil { design.checks = [] }
        return design
    }

    func model(doubts: [String] = [], editor: @escaping @MainActor () -> SchemaScriptModel.Open? = { nil }) throws -> SchemaScriptModel {
        let (source, compared) = (self.source, self.compared)
        let comparison = try SchemaComparison(source: source, target: compared)
        return SchemaScriptModel(
            names: .init(source: "Dev · shop", target: "Staging · shop"), driver: .postgres, dialect: PostgresDialect(),
            version: compared.version, readAt: compared.readAt, doubts: doubts,
            make: {
                SchemaScriptBuilder(comparison: comparison, source: source, target: compared, driver: .postgres, dialect: PostgresDialect())
            },
            read: { watched, tables in
                self.reads.append(watched)
                if let error = self.error { throw error }
                var designs: [SchemaObjectKey: TableDesign] = [:]
                for key in tables { designs[key] = self.design(key) }
                return SchemaScriptTarget(objects: self.objects.filter { watched?.contains($0.key) ?? true }, designs: designs)
            },
            editor: editor
        )
    }
}

@MainActor private final class OpenedTexts {
    var texts: [String] = []
}

/// The names of the tests hold the number of the case they cover:
/// 5 what an engine cannot do, 6 what deletes data, 7 differences that need
/// others, 8 the way back, 9 a target that changed meanwhile, 10 nothing
/// chosen, 11 only reads, 12 the gentler form, 15 files.
@MainActor
@Suite("Schema script screen")
struct SchemaScriptModelTests {
    private func wait(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("the awaited condition never held")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func ready(_ target: ScriptTarget, editor: @escaping @MainActor () -> SchemaScriptModel.Open? = { nil }) async throws -> SchemaScriptModel {
        let model = try target.model(editor: editor)
        await model.appear()
        try await wait { model.phase == .done }
        return model
    }

    private func item(_ model: SchemaScriptModel, _ table: String, _ part: SchemaScriptItem.Part) throws -> SchemaScriptItem {
        try #require(model.groups.flatMap(\.items).first { $0.id.object.name == table && $0.id.part == part })
    }

    private func sqls(_ model: SchemaScriptModel) -> [String] { model.rows.map(\.sql) }

    @Test("Case 6: what deletes data has to be chosen by itself") func whatDeletesData() async throws {
        let model = try await ready(.shops())
        let table = try item(model, "audit", .object), column = try item(model, "orders", .column("note"))
        #expect(model.deletingLeftOut == 2 && !model.chosen.contains(table.id) && !model.chosen.contains(column.id))
        #expect(model.rows.count == 2 && sqls(model).allSatisfy { $0.hasPrefix("CREATE ") }, "\(sqls(model))")
        model.chooseAll()
        #expect(model.deletingLeftOut == 2)

        model.set(column, isChosen: true)
        try await wait { model.phase == .done }
        #expect(model.deletingLeftOut == 1)
        let row = try #require(model.rows.first { $0.sql.contains("DROP COLUMN") })
        #expect(row.reasons.map(\.id) == [column.id])
        #expect(row.notes.map(\.text).contains(L("Once it is committed, only a backup brings back the values of \"\("note")\".")))
    }

    @Test("Case 7: a conflict is explained and nothing is chosen") func aConflictIsExplained() async throws {
        let index = TableRules.Index(name: "by_code", method: "btree", isUnique: true, parts: [.init("code")])
        let key = TableRules.ForeignKey(ForeignKeyConstraint(
            source: TableRef(database: "public", name: "lines"), target: TableRef(database: "public", name: "orders"), name: "lines_order",
            ordinal: 0, pairs: [.init(column: "code", referencedColumn: "code")], onDelete: .noAction, onUpdate: .noAction,
            isEnforced: true, isValidated: true
        ))
        var lines = TableRules()
        lines.foreignKeys = [key]
        let target = ScriptTarget(
            [ComparedShops.table("orders", [("code", "text")])],
            [ComparedShops.table("orders", [("code", "text")], rules: TableRules(indexes: [index])), ComparedShops.table("lines", [("code", "text")], rules: lines)]
        )
        let model = try await ready(target)
        let removal = try item(model, "orders", .index("by_code"))
        model.set(removal, isChosen: true)
        #expect(model.chosen.isEmpty && model.notice?.contains("lines") == true)
        model.set(try item(model, "lines", .object), isChosen: true)
        model.set(removal, isChosen: true)
        #expect(model.chosen.count == 2 && model.notice == nil)
        try await wait { model.phase == .done }
        #expect(model.rows.count == 2)
    }

    @Test("Case 8: the way back marks what comes back empty") func theWayBack() async throws {
        let model = try await ready(.shops())
        model.set(try item(model, "audit", .object), isChosen: true)
        try await wait { model.phase == .done }
        model.showsWayBack = true
        let row = try #require(model.rows.first { $0.sql.hasPrefix("CREATE TABLE") })
        let note = L("Brings back the columns, keys and indexes. The data, the triggers and the rights to the table are not restored.")
        #expect(row.notes.map(\.text).contains(note))
        #expect(model.text(ofWayBack: true).contains("-- \(note)"))
        // It is about undoing each difference and not about making it.
        let title = SchemaScriptText.fullTitle(try item(model, "audit", .object))
        #expect(row.reasons.map(\.text) == [L("Undoes: \(title)")])
        #expect(!model.text(ofWayBack: false).contains(L("Undoes: \(title)")))
        #expect(model.script?.isWayBackPartial == false)
    }

    @Test("Case 8: what a removed table had and does not get back is said") func aTableThatComesBackInPart() async throws {
        var rules = TableRules()
        rules.options = ["ROW LEVEL SECURITY"]
        let model = try await ready(ScriptTarget([], [ComparedShops.table("audit", [("id", "bigint")], rules: rules)]))
        let removal = try item(model, "audit", .object)
        model.set(removal, isChosen: true)
        try await wait { model.phase == .done }
        #expect(model.script?.isWayBackPartial == true)
        let (title, option) = (SchemaScriptText.fullTitle(removal), "ROW LEVEL SECURITY")
        let lost = L("“\(option)” is not set again.")
        let line = L("Not restored in full: \(title). \(lost)")
        // Whoever has only the changes reads it too.
        #expect(model.remarks.contains(line) && model.text(ofWayBack: false).contains("-- \(line)"), "\(model.remarks)")
        #expect(model.text(ofWayBack: true).contains("-- \(line)") && model.text(ofWayBack: true).contains("CREATE TABLE"))
    }

    @Test("Case 8: a statement that the server refuses is not said to be missing") func aWayBackThatNeedsACast() async throws {
        let model = try await ready(ScriptTarget(
            [ComparedShops.table("orders", [("code", "text")])], [ComparedShops.table("orders", [("code", "integer")])]
        ))
        #expect(model.script?.wayBack.count == 1)
        #expect(model.remarks.contains(L("On the way back PostgreSQL refuses to turn text into another type until a conversion is added by hand.")))
        #expect(!model.remarks.contains(L("The way back is not complete: BerryDB has no statement for a part of it.")))
    }

    @Test("Case 5: a default that is kept back is named beside the script") func aDefaultThatIsKeptBack() async throws {
        let column = ComparedShops.Column(
            name: "smtp_password", type: "text", nullable: false, defaultValue: TableRules.keptBack, primaryKey: false
        )
        let mail = SchemaSnapshot.Object(
            key: SchemaObjectKey(database: "public", name: "mail", kind: "table"), definition: SchemaDefinition(columns: [column], indexes: []),
            rules: TableRules()
        )
        let model = try await ready(ScriptTarget([mail], []))
        #expect(model.rows.count == 1 && model.rows.first?.sql.contains("kept back") == false)
        let name = "public.mail.smtp_password"
        #expect(model.remarks.contains(L("The default of these columns can hold a password and is not known here. A new column is made without it, and an existing one stays as it is: \(name)")))

        let same = try SchemaComparison(source: ComparedShops.snapshot([mail]), target: ComparedShops.snapshot([mail]))
        #expect(same.isClean && SchemaCompareText.unrecorded(in: same, "Dev", "Staging").first
            == L("What is known of these defaults is the same. A part that can hold a password was not compared: \(name)."))

        // The default was recorded, so it is not among the facts that were not.
        let known = SchemaSnapshot.Object(
            key: mail.key, definition: SchemaDefinition(columns: [.init(
                name: "smtp_password", type: "text", nullable: false, defaultValue: "'x7Kq'::text", primaryKey: false
            )], indexes: []), rules: TableRules()
        )
        var file = ComparedShops.snapshot([mail])
        file.origin = .file
        let half = try SchemaComparison(source: file, target: ComparedShops.snapshot([known]))
        let lines = SchemaCompareText.unrecorded(in: half, "Dev", "Staging")
        #expect(!half.isClean && half.unrecordedCount == 1)
        #expect(lines.first == L("These defaults can hold a password and are not kept, so they were not compared: \(name)."))
        let facts = L("Tables and views with facts that were not recorded: \(1). Those facts are left out and not counted as differences.")
        #expect(!lines.contains { $0.hasPrefix(facts) }, "\(lines)")

        let gap = SchemaComparison.Gap(side: .source, part: "smtp_password", fact: "default")
        let said = L("\("Dev"): the default of “\("smtp_password")” can hold a password and is not kept, so it is not compared.")
        #expect(SchemaCompareText.gap(gap, of: mail, in: "Dev") == said && SchemaCompareText.unrecorded(gap, of: mail, in: "Dev") == said)
    }

    @Test("Case 8: a real default in the files is told beside the button") func aDefaultInTheFiles() async throws {
        func mail(_ value: String?, _ name: String = "smtp_password") -> SchemaSnapshot.Object {
            let column = ComparedShops.Column(name: name, type: "text", nullable: false, defaultValue: value, primaryKey: false)
            return SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "public", name: "mail", kind: "table"),
                definition: SchemaDefinition(columns: [column], indexes: []), rules: TableRules()
            )
        }
        let model = try await ready(ScriptTarget([mail(nil)], [mail("'x7Kq'::text")]))
        #expect(model.text(ofWayBack: true, isMigration: true).contains("DEFAULT 'x7Kq'::text"))
        #expect(model.migrationReason == nil && model.migrationRemark == SchemaScriptText.defaultsInFiles(["public.mail.smtp_password"]))
        // Of a column that holds no secret nothing is said.
        #expect(try await ready(ScriptTarget([mail(nil, "host")], [mail("'db'::text", "host")])).migrationRemark == nil)
    }

    @Test("Case 9: a target that changed holds the script back") func aTargetThatChanged() async throws {
        let target = ScriptTarget.shops()
        let opened = OpenedTexts()
        let model = try await ready(target, editor: { { opened.texts.append($0) } })
        await model.open()
        #expect(opened.texts.count == 1 && !model.isOutdated)

        target.objects = [ComparedShops.table("orders", [("id", "bigint"), ("total", "text"), ("note", "text")])]
        await model.open()
        #expect(model.isOutdated && !model.canTake && opened.texts.count == 1)
        #expect(!model.rows.isEmpty)
        let before = target.reads.count
        await model.open()
        #expect(target.reads.count == before && opened.texts.count == 1)
    }

    @Test("Case 9: coming back to the script looks at the target again") func comingBack() async throws {
        let target = ScriptTarget.shops()
        let model = try await ready(target)
        // The name of the new table is taken by now.
        target.objects.append(ComparedShops.table("coupons", [("id", "bigint")]))
        await model.appear()
        #expect(model.isOutdated)
    }

    @Test("Case 9: a target that cannot be asked is said") func aTargetOutOfReach() async throws {
        let target = ScriptTarget.shops()
        let opened = OpenedTexts()
        let model = try await ready(target, editor: { { opened.texts.append($0) } })
        target.error = DriverError.connectionFailed("refused")
        await model.open()
        #expect(opened.texts.count == 1 && !model.isOutdated && model.notice?.contains("refused") == true)
        // The file says it too, without what the server answered.
        let line = "-- " + L("The target could not be reached when this was saved, so it can have changed since then.")
        #expect(opened.texts.first?.contains(line) == true && opened.texts.first?.contains("refused") == false)
        #expect(model.text(ofWayBack: true).contains(line))
        target.error = nil
        await model.open()
        #expect(opened.texts.count == 2 && opened.texts.last?.contains(line) == false)
        target.error = DriverError.connectionFailed("refused")

        let late = try target.model()
        await late.appear()
        try await wait { if case .failed = late.phase { true } else { false } }
        #expect(late.rows.isEmpty && !late.canTake)
        target.error = nil
        late.write()
        try await wait { late.phase == .done }
        #expect(!late.rows.isEmpty)
    }

    @Test("Case 10: nothing chosen gives no script") func nothingChosen() async throws {
        let model = try await ready(.shops())
        model.chooseNone()
        #expect(model.phase == .done && model.script == nil && model.rows.isEmpty && !model.canTake)
        #expect(model.text(ofWayBack: false).isEmpty)
    }

    @Test("Case 11: reading for a script changes nothing") func onlyReads() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let manager = ConnectionManager()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = try await manager.open(ConnectionConfig.sqlite(path: file.path))
        for sql in ["CREATE TABLE orders (id INTEGER PRIMARY KEY, note TEXT)", "CREATE VIEW notes AS SELECT note FROM orders"] {
            for try await _ in session.connection.execute(sql) {}
        }
        await manager.close(session.id)
        let before = try Data(contentsOf: file)

        let side = SchemaSidesReader.Side(config: .sqlite(path: file.path), profileID: nil, isProduction: true, schemas: nil)
        let reader = SchemaSidesReader(manager: manager)
        let all = try await reader.read(source: side, target: side, report: { _, _ in }).target.objects
        let table = try #require(all.first { $0.key.name == "orders" })
        let found = try await reader.readAgain(side, watched: Set(all.map(\.key)), tables: [table.key])
        #expect(Set(found.objects.map(\.key)) == Set(all.map(\.key)))
        #expect(found.designs[table.key]?.columns.map(\.name) == ["id", "note"])
        #expect(try Data(contentsOf: file) == before)
    }

    @Test("Case 12: the gentler form can be chosen") func theGentlerForm() async throws {
        let model = try await ready(.shops())
        #expect(model.gentler == .postgres && model.script?.hasGentlerForm == true)
        model.isGentle = true
        try await wait { model.phase == .done }
        #expect(sqls(model).contains { $0.hasPrefix("CREATE INDEX CONCURRENTLY") })
        #expect(model.remarks.contains(SchemaReviewText.severalSteps()))
        #expect(model.rows.contains { $0.number == nil })
        // It cannot run in the transaction of a migration tool.
        #expect(model.migrationReason == SchemaScriptText.reason(.standsAlone))
        var asked = false
        await model.saveMigration {
            asked = true
            return nil
        }
        #expect(!asked && model.text(ofWayBack: false, isMigration: true).isEmpty)
        model.isGentle = false
        try await wait { model.phase == .done }
        #expect(model.migrationReason == nil && !model.text(ofWayBack: false, isMigration: true).isEmpty)
    }

    @Test("Case 15: that a script changes the mode of its session is said") func theModeOfTheSession() {
        let line = L("The script changes sql_mode for its session and sets it back at the end. If it stops before that, run its last two lines or close the connection.")
        for (engine, literal, isSaid) in [
            (.mysql, #"'C:\\import'"#, true), (.mariadb, #"'C:\\import'"#, true), (.mysql, "'plain'", false), (.postgres, #"'C:\import'"#, false),
        ] as [(SchemaSnapshot.Engine, String, Bool)] {
            let statement = SchemaScript.Statement(id: 0, planned: PlannedStatement(sql: "ALTER TABLE orders COMMENT \(literal)"), items: [])
            let script = SchemaScript(
                engine: engine, statements: [statement], wayBack: [], left: [:], isWayBackPartial: false, columnsAtEnd: [], hasGentlerForm: false
            )
            #expect(SchemaScriptText.remarks(on: script, isWayBack: false, in: nil).contains(line) == isSaid)
        }
    }

    @Test("Case 15: one file, or two for a migration") func files() async throws {
        let model = try await ready(.shops())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("changes.sql")
        await model.save { _ in file }
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix("-- ") && text.contains("Staging · shop") && text.contains("BEGIN;") && model.notice == nil)

        let time = Date(timeIntervalSince1970: 0)
        await model.saveMigration(at: time) { folder }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["U19700101000000__staging_shop.sql", "V19700101000000__staging_shop.sql", "changes.sql"])
        let forward = try String(contentsOf: folder.appendingPathComponent(names[1]), encoding: .utf8)
        #expect(forward.contains("CREATE TABLE") && !forward.contains("BEGIN;"))
        // A file that is there stays as it is.
        model.showsWayBack = true
        await model.saveMigration(at: time) { folder }
        #expect(model.notice != nil)
        #expect(try String(contentsOf: folder.appendingPathComponent(names[1]), encoding: .utf8) == forward)
        // Neither is one left alone when only the other is there.
        try FileManager.default.removeItem(at: folder.appendingPathComponent(names[1]))
        await model.saveMigration(at: time) { folder }
        #expect(model.notice?.contains(names[0]) == true)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(names[1]).path))
    }

    @Test("Case 15: the file lists what is not in it, and why") func whatTheFileLeavesOut() async throws {
        func log(_ name: String) -> SchemaSnapshot.Object {
            SchemaSnapshot.Object(
                key: SchemaObjectKey(database: "audit", name: name, kind: "table"), definition: SchemaDefinition(columns: [], indexes: []),
                rules: TableRules()
            )
        }
        func scaled(_ expression: String) -> TableRules {
            var column = TableRules.Column(name: "scaled")
            column.expression = expression
            column.generation = .stored
            var rules = TableRules()
            rules.columns = [column]
            return rules
        }
        let one = ComparedShops.table("orders", [("id", "bigint"), ("scaled", "bigint"), ("total", "bigint"), ("mail", "text")], rules: scaled("id * 2"))
        let other = ComparedShops.table("orders", [("total", "bigint"), ("id", "bigint"), ("scaled", "bigint"), ("email", "text")], rules: scaled("id * 3"))
        let target = ScriptTarget([one, ComparedShops.table("new", [("id", "bigint")])], [other, log("a"), log("b")], schemas: ["public"])
        let model = try target.model(doubts: ["A doubt."])
        await model.appear()
        try await wait { model.phase == .done }
        model.set(try item(model, "new", .object), isChosen: false)
        try await wait { model.phase == .done }

        let text = model.text(ofWayBack: false)
        for part in [SchemaScriptItem.Part.columnOrder, .column("scaled")] {
            let left = try item(model, "orders", part)
            let obstacle = try #require(left.obstacle)
            #expect(text.contains("\(SchemaScriptText.fullTitle(left)). \(SchemaScriptText.reason(obstacle, in: model.builder))"), "\(text)")
        }
        let (count, schema) = (2, "audit")
        #expect(text.contains(L("Not in this script: removing \(count) tables and views in “\(schema)”. The source was read without that schema.")))
        let unasked = 1
        #expect(model.deletingLeftOut == unasked)
        #expect(text.contains(L("Not selected because they delete data or need a change that does: \(unasked).")))
        #expect(text.contains(L("Other differences that were not selected: \(unasked).")))
        #expect(text.contains("-- A doubt.") && !model.text(ofWayBack: true).contains("A doubt."))
        // The question about a rename is still open for both columns.
        let column = try item(model, "orders", .column("mail"))
        let removed = try item(model, "orders", .column("email"))
        #expect(column.mayBeRename && removed.mayBeRename)
        #expect(text.contains(L("This may be a rename, which would keep the data. Answer that under Differences first: \(SchemaScriptText.fullTitle(column))")))
    }

    /// Every reason has words of its own.
    @Test("Case 5: a difference without a statement says why") func reasons() async throws {
        let some = SchemaScriptItem.ID(object: SchemaObjectKey(database: "public", name: "orders", kind: "table"), part: .options, action: .change)
        let all: [SchemaScriptObstacle] = [
            .notRead(nil), .notRead("by_id"), .sourceHides, .schemaNotRead(.source, "audit"),
            .schemaNotRead(.target, "audit"), .notRecorded, .password, .columnOrder, .generatedColumn, .identity, .sequence("ids"), .requiredColumn,
            .defaultWorkedOut, .columnCheck, .tableOfFile, .exclusion, .unfinishedIndex, .stillReferenced("lines"), .notEnforced, .option("UNLOGGED"), .otherMeaning(mode: "ORACLE"), .partitioned,
            .materializedView, .indexedView, .needs(some),
            .noStatement, .tableNotRead,
        ]
        let texts = all.map { SchemaScriptText.reason($0, in: nil) }
        #expect(Set(texts).count == all.count && !texts.contains(""))

        let one = [ComparedShops.table("orders", [("id", "bigint"), ("total", "bigint")])]
        let other = [ComparedShops.table("orders", [("total", "bigint"), ("id", "bigint")])]
        let model = try await ready(ScriptTarget(one, other))
        let order = try item(model, "orders", .columnOrder)
        #expect(model.obstacle(of: order) == .columnOrder && model.rows.isEmpty)
        model.set(order, isChosen: true)
        #expect(model.chosen.isEmpty)
    }

    @Test("a file or a past state as the target gets no script") func onlyForAServerAsItIsNow() async throws {
        let target = ScriptTarget.shops()
        let sides = (source: target.source, target: target.compared)
        let all = [ComparedShops.profile("Dev"), ComparedShops.profile("Staging")]
        let copy = try SchemaSideFile(name: "shop.berryschema.json", data: SchemaFile.data(of: target.compared))
        for (origin, isWritable) in [(SchemaSideOrigin.now, true), (.recorded(at: Date(timeIntervalSince1970: 0)), false), (.file(copy: copy), false)] {
            let model = SchemaCompareModel(source: all[0].id, profiles: { all }, storedSchemas: { _ in [] }, read: { _, _, _ in sides })
            model.makeScript = { _ in try? target.model() }
            model.put(.init(profileID: origin.file == nil ? all[1].id : nil, origin: origin), on: .target)
            model.showsScript = true
            model.compare()
            try await wait { model.phase == .done }
            #expect(model.offersScript == isWritable && (model.script != nil) == isWritable, "\(origin)")
            model.close()
        }
    }

    @Test func theScriptFollowsTheComparison() async throws {
        let target = ScriptTarget.shops()
        let sides = (source: target.source, target: target.compared)
        let all = [ComparedShops.profile("Dev"), ComparedShops.profile("Staging")]
        let model = SchemaCompareModel(source: all[0].id, profiles: { all }, storedSchemas: { _ in [] }, read: { _, _, _ in sides })
        model.choose(all[1].id, for: .target)
        model.makeScript = { _ in try? target.model() }
        model.compare()
        try await wait { model.phase == .done }
        #expect(model.script == nil)
        model.showsScript = true
        let first = try #require(model.script)
        model.showsScript = false
        model.showsScript = true
        #expect(model.script === first)
        // Another result needs another script.
        model.setIgnored(.names, true)
        try await wait { model.phase == .done }
        #expect(model.script != nil && model.script !== first)
        model.close()
    }
}
