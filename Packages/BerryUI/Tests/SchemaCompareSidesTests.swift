@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import Synchronization
import Testing

@testable import BerryGraph
@testable import BerryUI

private final class TestClock: Sendable {
    private let time = Mutex(Date.distantPast)
    var now: Date { time.withLock { $0 } }
    func set(_ date: Date) { time.withLock { $0 = date } }
}

@MainActor private final class Calls {
    var reads = 0
    var names: [String] = []
}

/// A side of a comparison that is a past state or a file.
@MainActor
@Suite("Schema comparison with the past or a file", .serialized)
struct SchemaCompareSidesTests {
    private typealias Side = SchemaCompareModel.Side

    private let dev = ComparedShops.profile("Dev"), staging = ComparedShops.profile("Staging")

    private var shop: SchemaSnapshot { ComparedShops.snapshot([ComparedShops.table("orders", [("id", "integer")])]) }

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func makeModel(
        storage: SchemaCompareModel.Storage = .init(), sources: SchemaSideSources = SchemaSideSources(),
        read: @escaping SchemaCompareModel.Read
    ) -> SchemaCompareModel {
        let all = [dev, staging]
        return SchemaCompareModel(
            source: dev.id, profiles: { all }, storedSchemas: { _ in ["public"] }, storage: storage, sources: sources, read: read
        )
    }

    private func wait(_ condition: @MainActor () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while !(try condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("the awaited condition never held")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func written(_ data: Data) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shop-\(UUID().uuidString).berryschema.json")
        try data.write(to: file)
        return file
    }

    // MARK: Two dates

    @Test("Cases 1 to 3: two dates of one connection are read from the history without opening it")
    func twoDatesOpenNoConnection() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("past-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        // Its own, since suites that run beside this one open sessions in the shared one.
        workspace.connectionManager = ConnectionManager()
        let store = try #require(workspace.store)
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: file.path)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig.sqlite(path: file.path))
        let clock = TestClock()
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in session.connection.introspector }, now: { clock.now })
        let steps: [(Double, String)] = [
            (1, "CREATE TABLE orders (id INTEGER PRIMARY KEY, total REAL CHECK (total > 0))"),
            (2, "ALTER TABLE orders ADD COLUMN passing TEXT"),
            (3, "ALTER TABLE orders DROP COLUMN passing"),
            (4, "ALTER TABLE orders ADD COLUMN note TEXT"),
        ]
        for (number, statement) in steps {
            for try await _ in session.connection.execute(statement) {}
            clock.set(day(number))
            _ = await coordinator.request(.userAction, for: profile.id)
            try await wait { try store.schemaGraphState(profileID: profile.id)?.rulesCheckedAt == day(number) }
        }
        await manager.close(session.id)
        // Whatever would open it finds nothing.
        try FileManager.default.removeItem(at: file)

        func side(_ date: Date) -> Side { Side(profile: profile, schema: nil, label: "Shop", origin: .recorded(at: date)) }
        let found = try await workspace.readSchemas([.source: side(day(1)), .target: side(day(9))], report: { _, _ in })
        #expect(await workspace.connectionManager.openSessionCount == 0)
        #expect(found.source.readAt == day(1) && found.target.readAt == day(4))
        let result = try SchemaComparison(source: found.source, target: found.target)
        #expect(result.entries.map(\.outcome) == [.different])
        #expect(result.entries[0].definition?.columnsAdded == ["note"] && result.entries[0].definition?.columnsRemoved == [])
        #expect(result.entries[0].rules.isEmpty, "\(result.entries[0].rules)")
        let undone = try await workspace.readSchemas([.source: side(day(1)), .target: side(day(3))], report: { _, _ in })
        #expect(try SchemaComparison(source: undone.source, target: undone.target).isClean)

        do {
            _ = try await workspace.readSchemas([.source: side(day(0)), .target: side(day(4))], report: { _, _ in })
            Issue.record("a date before the first recording was read")
        } catch {
            let reason = SchemaCompareText.failure(error, "Shop then", "Shop now")
            #expect(reason.contains("Shop then") && reason.contains(SchemaCompareText.text(day(1))), "\(reason)")
        }
    }

    // MARK: Choosing

    @Test("Case 10: of a file only the chosen schemas are compared, and one it does not cover is refused")
    func onlyTheChosenSchemasOfAFileAreCompared() async throws {
        let audit = SchemaSnapshot.Object(
            key: SchemaObjectKey(database: "audit", name: "log", kind: "table"), definition: SchemaDefinition(columns: [], indexes: []),
            rules: TableRules()
        )
        let both = ComparedShops.snapshot(shop.objects + [audit])
        let whole = try SchemaSideFile(name: "whole", data: SchemaFile.data(of: both))
        let one = try SchemaSideFile(name: "one", data: SchemaFile.data(of: both.limited(to: ["public"])))
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        func side(_ file: SchemaSideFile, _ schema: String?) -> Side {
            Side(profile: nil, schema: schema, label: file.name, origin: .file(copy: file))
        }
        for source in [side(whole, "public"), side(one, "public"), side(one, nil)] {
            let found = try await workspace.readSchemas([.source: source, .target: side(whole, "public")], report: { _, _ in })
            #expect(found.target.objects.map(\.key.name) == ["orders"] && found.target.schemas == ["public"])
            let settings = SchemaComparison.Settings(sourceSchemas: source.schemas, targetSchemas: ["public"])
            #expect(try SchemaComparison(source: found.source, target: found.target, settings: settings).isClean)
        }
        // Everything beside one schema: the other one is named and not counted.
        let found = try await workspace.readSchemas([.source: side(whole, nil), .target: side(whole, "public")], report: { _, _ in })
        let result = try SchemaComparison(source: found.source, target: found.target, settings: .init(targetSchemas: ["public"]))
        #expect(result.differences == 0 && result.uncovered == [.init(side: .target, schemas: ["audit"])])
        do {
            _ = try await workspace.readSchemas([.source: side(one, "audit"), .target: side(whole, "audit")], report: { _, _ in })
            Issue.record("a schema that the file does not cover was compared")
        } catch {
            let reason = SchemaCompareText.failure(error, "Then", "Now")
            #expect(reason.contains("Then") && reason.contains("audit"), "\(reason)")
        }
    }

    @Test("Case 17: a past state or a file is never a place to write to")
    func onlyAConnectionAsItIsNowCanBeWrittenTo() async throws {
        let copy = try SchemaSideFile(name: "shop.berryschema.json", data: SchemaFile.data(of: shop))
        let same = shop
        for (origin, isWritable) in [(SchemaSideOrigin.now, true), (.recorded(at: day(1)), false), (.file(copy: copy), false)] {
            let model = makeModel { _, _, _ in (same, same) }
            model.put(.init(profileID: origin.file == nil ? staging.id : nil, origin: origin), on: .target)
            #expect(model.canCompare)
            model.compare()
            try await wait { model.phase == .done }
            let outcome = try #require(model.outcome)
            #expect((outcome.writableTarget != nil) == isWritable, "\(origin)")
            #expect(outcome.source.writable == dev)
        }
        // A connection beside a file or a date is of no help either.
        #expect(Side(profile: dev, schema: nil, label: "Dev", origin: .file(copy: copy)).writable == nil)
    }

    @Test("Case 18: the result names both sides with the time whose schema it is")
    func bothSidesAreNamedWithTheirDate() async throws {
        let (now, past) = (shop, SchemaSnapshot(
            engine: .postgres, version: "", readAt: day(3), schemas: ["public"], objects: shop.objects, facts: nil
        ))
        let model = makeModel { _, _, _ in (past, now) }
        model.put(.init(profileID: dev.id, schema: "public", origin: .recorded(at: day(7))), on: .source)
        model.choose(dev.id, for: .target)
        #expect(!model.isSameTwice)
        model.compare()
        try await wait { model.phase == .done }
        let outcome = try #require(model.outcome)
        // The time of the check, and not the date that was asked for.
        #expect(outcome.name(.source) == "Dev · public (\(SchemaCompareText.text(day(3))))" && outcome.name(.target) == "Dev")
        #expect(outcome.datedName(.source) == L("\("Dev · shop · public"), as recorded on \(SchemaCompareText.text(day(3)))"))
        #expect(outcome.datedName(.target) == L("\("Dev · shop"), read on \(SchemaCompareText.text(day(0)))"))
        model.setDate(nil, for: .source)
        model.source.schema = nil
        #expect(model.isSameTwice)
    }

    @Test("Case 20: a comparison with a date is saved with it, and one with a file is not")
    func aComparisonWithADateIsSavedWithIt() async throws {
        let same = shop
        let model = makeModel { _, _, _ in (same, same) }
        model.setDate(day(2), for: .source)
        model.choose(staging.id, for: .target)
        model.save(as: "since then")
        let saved = try #require(model.saved.first)
        model.setDate(nil, for: .source)
        model.open(saved)
        #expect(model.source.origin == .recorded(at: day(2)) && model.target.origin == .now)
        try await wait { model.phase == .done }
        #expect(model.openSavedID == saved.id)
        // Another date is another comparison.
        model.setDate(day(3), for: .source)
        model.compare()
        #expect(model.openSavedID == nil)
        try await wait { model.phase == .done }
        let copy = try SchemaSideFile(name: "shop.berryschema.json", data: SchemaFile.data(of: shop))
        model.put(.init(origin: .file(copy: copy)), on: .target)
        #expect(model.hasFile && model.canCompare)
        model.save(as: "with a file")
        #expect(model.saved.count == 1)
    }

    // MARK: Files

    @Test("Cases 12 to 14: a file that cannot be read is named and the choice stays")
    func aFileThatCannotBeReadLeavesTheChoice() async throws {
        let same = shop
        let model = makeModel { _, _, _ in (same, same) }
        let whole = String(decoding: try SchemaFile.data(of: shop), as: UTF8.self)
        let newer = whole.replacing(#""format_version" : 1"#, with: #""format_version" : 7"#)
        let texts = [
            (String(whole.prefix(whole.count / 2)), SchemaCompareText.reason(SchemaFile.Failure.damaged)),
            (newer, SchemaCompareText.reason(SchemaFile.Failure.newerVersion(7))),
            ("[1]", SchemaCompareText.reason(SchemaFile.Failure.notSchemaFile)),
            (whole.replacing(#""engine" : "\#(shop.engine.rawValue)""#, with: #""engine" : "abacus""#), SchemaCompareText.reason(SchemaFile.Failure.unknownEngine("abacus"))),
        ]
        #expect(Set(texts.map(\.1)).count == 4)
        for (text, reason) in texts {
            let file = try written(Data(text.utf8))
            defer { try? FileManager.default.removeItem(at: file) }
            await model.open(file, as: .source)
            #expect(model.sources.fileFailures[.source] == reason && model.source == .init(profileID: dev.id))
        }
        // Without blocks on the disk.
        let huge = try written(Data(whole.utf8))
        defer { try? FileManager.default.removeItem(at: huge) }
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(SchemaFile.largest) + 1)
        try handle.close()
        await model.open(huge, as: .source)
        #expect(model.sources.fileFailures[.source] == SchemaCompareText.reason(SchemaFile.Failure.tooLarge))
        let file = try written(Data(whole.utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        model.choose(staging.id, for: .target)
        await model.open(file, as: .source)
        #expect(model.sources.fileFailures.isEmpty && model.source.origin.file?.snapshot.readAt == shop.readAt)
        #expect(model.source.profileID == nil && model.schemas(on: .source) == ["public"] && model.canCompare)
        #expect(model.connections(beside: model.source).count == 2)
        // Back from the file, the connection chosen before is there again.
        model.setDate(day(1), for: .source)
        #expect(model.source == .init(profileID: dev.id, origin: .recorded(at: day(1))) && model.target.profileID == staging.id)
    }

    @Test("Cases 15 and 16: nothing is read before the person was told what the file holds")
    func savingAsksFirst() async throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("saved-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: place) }
        let (calls, now) = (Calls(), shop)
        let saver = SchemaFileSaver(
            read: { _ in
                calls.reads += 1
                return now
            },
            choosePlace: { name in
                calls.names.append(name)
                return place
            }
        )
        let side = Side(profile: dev, schema: "public", label: "Dev (db1:5432)")
        saver.ask(side)
        #expect(saver.asked == side && calls.reads == 0 && calls.names.isEmpty)
        let told = SchemaCompareText.fileContents(.postgres)
        #expect(told.contains("comment"), "said in every language")
        // There the file names the database.
        #expect(SchemaCompareText.fileContents(.sqlserver).hasPrefix(told) && SchemaCompareText.fileContents(.sqlserver) != told)
        saver.save(side)
        try await wait { saver.phase != .idle && saver.phase != .reading }
        #expect(saver.phase == .saved(name: place.lastPathComponent, unread: 0) && saver.asked == nil && calls.reads == 1)
        // Neither the connection nor its host is in the name.
        #expect(calls.names == ["shop-public.berryschema.json"])
        let file = try await SchemaSideFile.open(place)
        #expect(try SchemaComparison(source: file.snapshot, target: now).isClean)
        // The past has been read by then, and cannot be saved as the present.
        saver.ask(Side(profile: dev, schema: nil, label: "Dev", origin: .recorded(at: day(1))))
        #expect(saver.asked == nil)
        // A mark after the slash makes one `Character` of both.
        let odd = SchemaFileSaver.fileName(of: ComparedShops.profile("Dev", database: "a/\u{301}b"), schema: nil)
        #expect(odd == "a_\u{301}b.berryschema.json" && !odd.unicodeScalars.contains("/"))
        #expect(SchemaFileSaver.fileName(of: dev, schema: "shop") == "shop.berryschema.json")
        let local = ConnectionProfile(driverID: "sqlite", name: "Mine", filePath: "/data/notes.sqlite")
        #expect(SchemaFileSaver.fileName(of: local, schema: nil) == "notes.berryschema.json")
        #expect(SchemaFileSaver.fileName(of: dev, database: "old", schema: nil, fileExtension: "berrynames.json") == "old.berrynames.json")
    }

    @Test("A default that can hold a password is written once the person has chosen", arguments: [true, false, nil])
    func savingAsksAboutDefaults(masks: Bool?) async throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("saved-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: place) }
        let column = SchemaDefinition.Column(
            name: "smtp_password", type: "text", nullable: false, defaultValue: "'x7Kq'::text", primaryKey: false
        )
        let now = ComparedShops.snapshot([SchemaSnapshot.Object(
            key: SchemaObjectKey(database: "public", name: "mail", kind: "table"),
            definition: SchemaDefinition(columns: [column], indexes: []), rules: TableRules()
        )])
        let saver = SchemaFileSaver(read: { _ in now }, choosePlace: { _ in place })
        let side = Side(profile: dev, schema: "public", label: "Dev")
        saver.save(side)
        try await wait { saver.found != nil }
        let found = try #require(saver.found)
        #expect(found.columns == ["public.mail.smtp_password"] && saver.phase == .asking)
        #expect(!FileManager.default.fileExists(atPath: place.path))
        saver.ask(side)
        #expect(saver.asked == nil, "one question at a time")
        guard let masks else {
            saver.dismissFound()
            #expect(saver.found == nil && saver.phase == .idle && !FileManager.default.fileExists(atPath: place.path))
            return
        }
        saver.save(found, masksDefaults: masks)
        // The alert goes, which is no Cancel then.
        saver.dismissFound()
        #expect(saver.found == nil && saver.phase == .reading)
        try await wait { saver.phase != .reading }
        #expect(saver.phase == .saved(name: place.lastPathComponent, unread: 0))
        #expect(String(decoding: try Data(contentsOf: place), as: UTF8.self).contains("x7Kq") == !masks)
        let file = try await SchemaSideFile.open(place)
        let result = try SchemaComparison(source: file.snapshot, target: now)
        #expect(result.differences == 0 && result.isClean == !masks)
        let lines = SchemaCompareText.unrecorded(in: result, "File", "Dev")
        #expect(lines.contains { $0.contains("public.mail.smtp_password") } == masks)
    }

    // MARK: Words

    @Test("The question before a file names the columns, and counts the rest of many")
    func theColumnsOfTheQuestionAreListed() {
        let names = (1...8).map { "public.mail.password\($0)" }
        let text = SchemaCompareText.defaultsInFile(names)
        #expect(names.prefix(5).allSatisfy { text.contains("• " + $0) } && !text.contains(names[5]))
        #expect(text.contains(L("And \(3) more")))
        #expect(SchemaCompareText.defaultsInFile(Array(names.prefix(6))).contains(names[5]))
    }

    @Test("Case 7: what was not recorded is said, and is not called equal")
    func whatWasNotRecordedIsSaid() throws {
        var past = SchemaSnapshot(
            engine: .postgres, version: "", readAt: day(1), schemas: ["public"],
            objects: shop.objects.map { object in
                var old = SchemaSnapshot.Object(key: object.key, definition: object.definition, rules: TableRules())
                old.unrecorded = ["constraints", "type_length"]
                return old
            }, facts: nil
        )
        past.origin = .history
        past.limitedTo = ["public"]
        past.unchecked = RecordedSchemaSpan(from: day(0.5), to: day(4))
        let extra = SchemaSnapshot.Object(
            key: SchemaObjectKey(database: "audit", name: "log", kind: "table"), definition: SchemaDefinition(columns: [], indexes: []),
            rules: TableRules()
        )
        let result = try SchemaComparison(source: past, target: ComparedShops.snapshot(shop.objects + [extra]))
        #expect(result.differences == 0 && SchemaCompareText.symbol(of: result) == "exclamationmark.triangle")
        #expect(SchemaCompareText.summary(of: result) == L("No differences in what could be compared."))
        #expect(SchemaCompareText.doubts(of: result, "Then", "Now") == [
            SchemaCompareText.unknownCollation, SchemaCompareText.unchecked("Then", RecordedSchemaSpan(from: day(0.5), to: day(4))),
        ])
        #expect(SchemaCompareText.doubts(of: result, "Then", "Now").last?.contains(SchemaCompareText.text(day(0.5))) == true)
        let lines = SchemaCompareText.unrecorded(in: result, "Then", "Now")
        #expect(lines.count == 3 && lines[0].contains("Then") && lines[0].contains("audit"))
        // Which facts, in words.
        #expect(lines[1].contains(L("Length and precision of types")) && !lines[1].contains("_"), "\(lines[1])")
        // Nor the comment of any table, on either side.
        #expect(lines[2] == L("Comments of tables and views were not recorded in \("“Then”, “Now”"), so they are not compared."))
        // A side that has them of a part of its tables.
        var read = TableRules()
        read.comment = "Shown"
        func pair(_ rules: TableRules) -> SchemaSnapshot {
            ComparedShops.snapshot([
                ComparedShops.table("orders", [("id", "integer")], rules: rules), ComparedShops.table("lines", [("id", "integer")], rules: TableRules()),
            ])
        }
        let mixed = try SchemaComparison(source: pair(read), target: pair(TableRules()))
        #expect(SchemaCompareText.unrecorded(in: mixed, "Then", "Now") == [
            L("Comments of tables and views were not recorded in \("“Now”"), so they are not compared."),
            L("Comments of some tables and views were not recorded in \("“Then”"), so those are not compared."),
        ])
        let entry = try #require(result.entries.first)
        #expect(SchemaCompareModel.Row(entry).hasGaps && entry.unrecorded.count == 2)
        for gap in entry.unrecorded {
            let text = SchemaCompareText.unrecorded(gap, of: entry.source, in: "Then")
            #expect(text.contains("Then") && !text.contains("_"), "\(text)")
        }
        #expect(SchemaCompareText.versions(past, shop) == nil)
        #expect(!SchemaCompareText.recordedLimits(of: result, .postgres).isEmpty)
        #expect(try SchemaCompareText.recordedLimits(of: SchemaComparison(source: shop, target: shop), .postgres).isEmpty)
    }
}
