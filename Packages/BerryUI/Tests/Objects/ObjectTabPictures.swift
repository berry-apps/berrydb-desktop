import BerryDriverKit
import BerryDriverTestKit
import BerryGraph
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Every state of an object tab, for a person to look at.
@MainActor
@Suite("Object tab pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ObjectTabPictures {
    private static let size = CGSize(width: 900, height: 720)
    /// The narrowest pane a window can have.
    private static let narrowest = CGSize(width: 320, height: 720)

    private func makeState(
        of object: SchemaObject = ObjectSamples.object(), at section: ObjectTabState.Section = .overview, driver: DriverID = .postgres,
        database: String = "shop", isProduction: Bool = false, _ server: ObjectServer = ObjectServer()
    ) async -> ObjectTabState {
        // The servers give the same comment beside the numbers.
        server.change { $0.rules?.comment = $0.stats.comment ?? "" }
        let state = ObjectTabState(
            object, at: section, driver: driver, database: database, reader: server.reader,
            isTransactionOpen: { server.isTransactionOpen }, isProduction: { isProduction }, pasteboard: .withUniqueName(),
            now: { ObjectSamples.day }
        )
        state.show(section)
        await state.waitUntilRead()
        // The keyboard would leave a caret in some pictures and not in others.
        state.wantsFocus = false
        return state
    }

    /// `settle` is long enough for the message of a slow reading.
    private func write(
        _ name: String, _ state: ObjectTabState, isConnectionLost: Bool = false, size: CGSize = size, looks: [ViewSnapshot.Look] = [.light],
        settle: Duration = .milliseconds(400)
    ) async throws {
        try await ViewSnapshot.write(
            name, size: size, looks: looks, settle: settle, ObjectTabView(state: state, isConnectionLost: isConnectionLost) { _ in }
        )
    }

    private static let error = DriverError.queryFailed(message: "permission denied for table orders", code: nil)

    // MARK: Overview

    @Test func overview() async throws {
        let state = await makeState()
        try await write("object-overview", state, looks: ViewSnapshot.Look.allCases)
        try await write("object-overview-narrow", state, size: Self.narrowest, looks: ViewSnapshot.Look.allCases)
        try await write("object-overview-medium", state, size: CGSize(width: 640, height: 720))
        try await write("object-overview-wide", state, size: CGSize(width: 1_600, height: 900))
        try await write("object-overview-connection-lost", state, isConnectionLost: true)
        for (suffix, size) in [("", Self.size), ("-narrow", Self.narrowest)] {
            try await ViewSnapshot.write(
                "object-overview-findings\(suffix)", size: size, settle: .milliseconds(400),
                ObjectTabView(state: state, isConnectionLost: false, openFindings: 3) { _ in }
            )
        }
    }

    // MARK: Functions, procedures and triggers

    private func writePage(_ name: String, _ state: ObjectTabState, reading: RoutineReadingNotice = RoutineReadingNotice()) async throws {
        await state.readStored()
        for (suffix, size) in [("", Self.size), ("-narrow", Self.narrowest)] {
            try await ViewSnapshot.write(
                "object-\(name)\(suffix)", size: size, looks: ViewSnapshot.Look.allCases, settle: .milliseconds(400),
                ObjectTabView(state: state, isConnectionLost: false, hasHistory: true, routineReading: reading) { _ in }
            )
        }
    }

    @Test func routines() async throws {
        let object = ObjectSamples.object("close_month", .procedure, schema: "shop"), server = ObjectServer()
        server.change {
            $0.routines = [ListedRoutines.closeMonth]
            $0.recorded = .read(ListedRoutines.recorded)
        }
        try await writePage("routine-overview", await makeState(of: object, server))

        server.change {
            $0.routines = [ListedRoutines.routine(ListedRoutines.id("close_month"), unread: .notReadYet)]
            $0.recorded = .notRead(StoredSchemaStatus(connection: .production, state: nil))
        }
        try await writePage("routine-unread", await makeState(of: object, driver: .sqlserver, server))

        // One name on two tables.
        let triggers = ObjectServer()
        triggers.change {
            $0.routines = ["orders", "customers"].map { table in
                ListedRoutines.info(
                    ListedRoutines.id("log", .trigger, on: table),
                    [RoutineUse(target: .object(ListedRoutines.table("audit_log")), action: .writes, basis: .text)],
                    facts: RoutineFacts(settings: [], timing: "AFTER", events: [.insert, .update], isDisabled: table == "orders")
                )
            }
            $0.recorded = .read(RecordedRoutine())
        }
        try await writePage("routine-two-triggers", await makeState(of: ObjectSamples.object("log", .trigger, schema: "shop"), triggers))
    }

    /// Below the keys of a table, so without its columns.
    @Test func routinesOfATable() async throws {
        let object = ObjectSamples.object(schema: "shop"), table = ListedRoutines.table("orders"), server = ObjectServer()
        server.change {
            $0.detail = ObjectSamples.detail("orders", schema: "shop", [ObjectSamples.column("id", "bigint", isKey: true)])
            $0.keys = []
        }
        let shop = ListedRoutines.catalog(ListedRoutines.shop, listGaps: [.missingRight("TRIGGER")], views: ListedRoutines.views)
        let many = (0..<30).map { ListedRoutines.routine(ListedRoutines.id("import_orders_\($0)"), writes: ["orders"]) }
        func using(_ table: TableRef, _ catalog: RoutineCatalog) -> StoredRoutines<TableRoutines> {
            .read(TableRoutines(catalog.using(table), on: table))
        }
        let trigger = ListedRoutines.routine(ListedRoutines.id("log_change", .trigger, on: "orders"), writes: ["audit_log"])
        let states: [(name: String, stored: StoredRoutines<TableRoutines>, driver: DriverID)] = [
            ("found", using(table, shop), .postgres), ("many", using(table, ListedRoutines.catalog(many + [trigger])), .postgres),
            ("none", using(ListedRoutines.table("nothing"), shop), .sqlserver),
            ("empty", using(table, ListedRoutines.catalog([])), .postgres),
            ("production", .notRead(StoredSchemaStatus(connection: .production, state: nil)), .postgres),
            ("unsaved", .notRead(StoredSchemaStatus(connection: .unsaved, state: nil)), .postgres),
            ("not-read-yet", .notRead(StoredSchemaStatus(connection: .saved(hasSchemas: true), state: nil)), .postgres),
        ]
        for (name, stored, driver) in states {
            server.change { $0.routinesUsing = stored }
            try await writePage("table-routines-\(name)", await makeState(of: object, driver: driver, server))
        }
    }

    /// Letters larger than the ordinary ones, as chosen in System Settings.
    @Test func largeText() async throws {
        let state = await makeState()
        try await ViewSnapshot.write(
            "object-overview-large-text", size: Self.size, looks: [.light], settle: .milliseconds(400),
            ObjectTabView(state: state, isConnectionLost: false) { _ in }.dynamicTypeSize(.accessibility1)
        )
    }

    @Test func engines() async throws {
        let mysql = ObjectServer()
        mysql.change {
            $0.stats = TableStats(estimatedRowCount: 48_210, sizeBytes: 9_437_184, engine: "MyISAM", engineSupportsTransactions: false, comment: "")
        }
        try await write("object-mysql", await makeState(of: ObjectSamples.object(schema: "shop"), driver: .mysql, mysql))

        let sqlite = ObjectServer()
        let counted = Evidence(count: .exact, source: .query, rowsRead: 1_204)
        sqlite.change { $0.stats = TableStats(estimatedRowCount: 1_204, sizeBytes: nil, engine: nil, comment: nil, rowEvidence: counted) }
        try await write("object-sqlite", await makeState(of: ObjectSamples.object(schema: nil), driver: .sqlite, database: "shop.sqlite", sqlite))

        let libsql = ObjectServer()
        libsql.change { $0.stats = TableStats(estimatedRowCount: 1_204, sizeBytes: nil, engine: "libSQL", comment: nil, rowEvidence: counted) }
        try await write("object-libsql", await makeState(of: ObjectSamples.object(schema: nil), driver: .libsql, database: "shop", libsql))

        let dynamo = ObjectServer()
        dynamo.change {
            $0.detail = ObjectSamples.detail("orders", schema: nil, [ObjectSamples.column("customer", "S", isKey: true), ObjectSamples.column("placed_at", "N", isKey: true)])
            $0.stats = TableStats(estimatedRowCount: 91_000, sizeBytes: 73_400_320, engine: nil, comment: nil)
        }
        try await write("object-dynamodb", await makeState(of: ObjectSamples.object(schema: nil), driver: .dynamodb, database: "eu-west-1", dynamo))
    }

    /// How a table has changed and which index has no scan, or the one line
    /// that says why this is not known.
    @Test func changeOverTime() async throws {
        let first = SchemaStatsDay(day: 1, readAt: Date(), rows: 1_284_000, sizeBytes: 268_435_456)
        let scanned = ["orders_pkey", "orders_customer_id_placed_at_idx"].map { ($0, IndexUse(scans: 41)) }
        let histories: [(String, ObjectHistory)] = [
            ("changed", ObjectSamples.history()),
            ("first-reading", .recorded(TableHistory(days: [first], indexes: Dictionary(uniqueKeysWithValues: scanned)))),
            ("no-reading", .recorded(TableHistory(days: []))),
            ("production", .production),
        ]
        for (name, history) in histories {
            let server = ObjectServer()
            server.change { $0.history = history }
            let state = await makeState(server)
            try await write("object-history-\(name)", state, looks: ViewSnapshot.Look.allCases)
            try await write("object-history-\(name)-narrow", state, size: Self.narrowest, looks: ViewSnapshot.Look.allCases)
        }
        for (engine, name) in [(DriverID.sqlite, "SQLite"), (.libsql, "libSQL")] {
            let server = ObjectServer()
            server.change {
                $0.stats = ObjectSamples.counted
                $0.history = .notCovered(engine: name)
            }
            let state = await makeState(of: ObjectSamples.object(schema: nil), driver: engine, server)
            try await write("object-history-not-recorded-\(engine.rawValue)", state)
            try await write("object-history-not-recorded-\(engine.rawValue)-narrow", state, size: Self.narrowest)
        }
        let reason = try #require(ObjectText.change(in: .production, on: .postgres)?.reason)
        try await ViewSnapshot.write(
            "object-history-why-production", size: CGSize(width: 340, height: 180),
            MarkPanel(question: L("Why is this not recorded?"), answer: reason)
        )
    }

    /// The panel of the mark beside the rows and the size.
    @Test func howTheNumbersAreKnown() async throws {
        let day = ObjectSamples.day
        let panels: [(String, Evidence)] = [
            ("dated", Evidence(
                count: .estimate, source: .statistics(.refreshed(day.addingTimeInterval(-700 * 86_400))), readAt: day, refreshCommand: "ANALYZE"
            )),
            ("undated", Evidence(
                count: .estimate, source: .statistics(.notGiven), readAt: day, isKeptForADay: true, refreshCommand: "ANALYZE TABLE"
            )),
            ("approximate", Evidence(count: .estimate, source: .statistics(.approximate), readAt: day)),
            ("empty", Evidence(count: .exact, source: .emptyStorage, readAt: day)),
            ("counted", Evidence(count: .exact, source: .query, readAt: day, rowsRead: 1_204)),
            ("stopped", Evidence(count: .atLeast, source: .query, readAt: day, rowsRead: 41_000_000, reason: .stopped)),
            ("sample", Evidence(count: .sample, source: .query, readAt: day, rowsRead: 50_000, sampleKind: .spreadByKey)),
            ("sample-ended-early", Evidence(
                count: .sample, source: .query, readAt: day, rowsRead: 10_000, sampleKind: .spreadByKey, reason: .connectionLost
            )),
            ("in-parts", Evidence(
                count: .exact, source: .query, readAt: day, readFrom: day.addingTimeInterval(-28 * 60), rowsRead: 41_000_000
            )),
            ("size", Evidence(count: .exact, source: .storedSize(nil), readAt: day)),
            ("size-estimated", Evidence(
                count: .estimate, source: .storedSize(.notGiven), readAt: day, isKeptForADay: true, refreshCommand: "ANALYZE TABLE"
            )),
            ("definition-text", Evidence(count: .estimate, source: .definitionText, readAt: day)),
            ("failed", Evidence(count: .notCounted, reason: .failed("permission denied for schema crm"))),
        ]
        for (name, evidence) in panels {
            try await ViewSnapshot.write(
                "evidence-\(name)", size: CGSize(width: 340, height: 220), EvidencePanel(evidence: evidence, now: day.addingTimeInterval(600))
            )
        }
    }

    /// Just above the width from which the columns stand in a table. The words
    /// for a key that is both are the longest there.
    @Test func aKeyThatIsBothInAPaneJustWideEnough() async throws {
        let server = ObjectServer()
        server.change {
            $0.detail = ObjectSamples.detail("order_items", [
                ObjectSamples.column("order_id", "bigint", isKey: true), ObjectSamples.column("position", "integer", isKey: true),
                ObjectSamples.column("product_id", "bigint"), ObjectSamples.column("note", "text", isNullable: true),
            ])
            $0.keys = [
                ObjectSamples.key("order_items", ["order_id"], to: "orders"), ObjectSamples.key("order_items", ["product_id"], to: "products"),
            ]
        }
        let state = await makeState(of: ObjectSamples.object("order_items"), server)
        try await write("object-both-keys-narrowest-table", state, size: CGSize(width: 630, height: 720))
    }

    @Test func aPartitionedTable() async throws {
        let server = ObjectServer()
        server.change {
            $0.stats = TableStats(
                estimatedRowCount: 412_000_000, sizeBytes: 98_784_247_808, engine: nil, comment: "One row for each reading.", partitionCount: 24
            )
        }
        try await write("object-partitioned", await makeState(server))
        try await write("object-partitioned-narrow", await makeState(server), size: Self.narrowest)
    }

    /// Nothing may move between this one and `object-overview`.
    @Test func theNumbersAreStillRead() async throws {
        let server = ObjectServer()
        server.ignore([.stats])
        let state = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: .postgres, database: "shop", reader: server.reader,
            pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        try await write("object-overview-numbers-reading", state)
        state.close()
        server.answer()
    }

    @Test func aView() async throws {
        let server = ObjectServer()
        server.change {
            $0.detail = ObjectSamples.detail("daily_revenue", [
                ObjectSamples.column("day", "date", isNullable: true), ObjectSamples.column("total", "numeric", isNullable: true),
            ])
            $0.stats = TableStats(estimatedRowCount: nil, sizeBytes: 0, engine: nil, comment: nil)
            $0.sources = ObjectSamples.sources
            $0.listed = ObjectSamples.listed
        }
        try await write("object-view", await makeState(of: ObjectSamples.object("daily_revenue", .view), server))
        server.change { $0.sources = ["daily_revenue": ViewColumns(sources: ["day": nil, "total": nil], isFoundInText: true)] }
        try await write(
            "object-view-sqlite", await makeState(of: ObjectSamples.object("daily_revenue", .view, schema: nil), driver: .sqlite, database: "shop.sqlite", server)
        )
        server.change { $0.sources = ObjectSamples.sources }
        try await write("object-view-narrow", await makeState(of: ObjectSamples.object("daily_revenue", .view), server), size: Self.narrowest)
        server.change { $0.sources = ["daily_revenue": ViewColumns(gap: .missingRight(nil))] }
        try await write("object-view-sources-refused", await makeState(of: ObjectSamples.object("daily_revenue", .view), driver: .mysql, server))
        server.change { $0.sources = ObjectSamples.sources }
        let production = await makeState(of: ObjectSamples.object("daily_revenue", .view), isProduction: true, server)
        try await write("object-view-production", production)
        production.schemaWasListed(.listed)
        production.readIfNeeded()
        await production.waitUntilRead()
        try await write("object-view-production-not-read-again", production)
        try await write("object-view-production-not-read-again-narrow", production, size: Self.narrowest)
    }

    @Test func longNames() async throws {
        let server = ObjectServer(), name = "khach_hang_da_mua_hang_trong_chuong_trinh_khuyen_mai_cuoi_nam_2026"
        server.change {
            $0.detail = ObjectSamples.detail(name, [
                ObjectSamples.column("ma_dinh_danh_khach_hang_theo_he_thong_cu", "character varying(255)", isKey: true),
                ObjectSamples.column(
                    "trang_thai", "enum_trang_thai_don_hang_cua_khach", defaultValue: "'chưa xác nhận bởi bộ phận chăm sóc khách hàng'::text"
                ),
            ], indexes: [
                IndexInfo(name: name + "_ma_dinh_danh_trang_thai_idx", isUnique: true, columns: ["ma_dinh_danh_khach_hang_theo_he_thong_cu", "trang_thai"]),
            ])
            $0.keys = [
                ObjectSamples.key(
                    name, ["ma_dinh_danh_khach_hang_theo_he_thong_cu", "trang_thai"], to: "danh_muc_khach_hang_than_thiet",
                    ["ma_dinh_danh", "trang_thai"], schema: "danh_muc", onDelete: .setNull, isEnforced: false
                ),
                ObjectSamples.key(name, ["trang_thai"], to: nil, nil),
            ]
            $0.stats = TableStats(
                estimatedRowCount: 98_765_432_100, sizeBytes: 5_497_558_138_880, engine: nil,
                comment: "Khách hàng đã mua hàng trong chương trình khuyến mãi cuối năm, được nhập từ hệ thống cũ mỗi đêm và không sửa bằng tay."
            )
        }
        let state = await makeState(of: ObjectSamples.object(name), database: "co_so_du_lieu_ban_hang_toan_quoc", server)
        try await write("object-long-names", state)
        try await write("object-long-names-narrow", state, size: Self.narrowest)
    }

    @Test func anEmptyAndAVeryLargeTable() async throws {
        let empty = ObjectServer()
        empty.change {
            $0.detail = ObjectSamples.detail("orders", [])
            $0.keys = []
            $0.stats = TableStats(estimatedRowCount: 0, sizeBytes: 0, engine: nil, comment: nil)
        }
        try await write("object-empty", await makeState(empty))

        let large = ObjectServer()
        large.change {
            $0.detail = ObjectSamples.detail("orders", (1 ... 1_600).map { ObjectSamples.column("measure_\($0)", "double precision", isNullable: true) })
            $0.keys = (1 ... 400).map { ObjectSamples.key("shard_\($0)", ["order_id"], to: "orders") }
        }
        let state = await makeState(large)
        let clock = ContinuousClock(), start = clock.now
        try await write("object-1600-columns", state)
        let drawing = clock.now - start
        let folder = try #require(ViewSnapshot.folder)
        try Data("1,600 columns: drawn with the wait of the picture in \(drawing)\n".utf8)
            .write(to: folder.appendingPathComponent("object-timing.txt"))
    }

    // MARK: States

    @Test func waitingForTheServer() async throws {
        let server = ObjectServer()
        server.ignore([.detail, .definition])
        for section in ObjectTabState.Section.allCases {
            let state = ObjectTabState(ObjectSamples.object(), at: section, driver: .postgres, database: "shop", reader: server.reader)
            state.show(section)
            try await write("object-\(section.rawValue)-reading", state, looks: ViewSnapshot.Look.allCases, settle: .milliseconds(900))
            state.close()
        }
        server.answer()

        // The rows of a SQLite table are counted while the rest is shown.
        let counting = ObjectServer()
        counting.ignore([.stats])
        let state = ObjectTabState(
            ObjectSamples.object(schema: nil), at: .overview, driver: .sqlite, database: "shop.sqlite", reader: counting.reader,
            now: { ObjectSamples.day }
        )
        state.show(.overview)
        try await write("object-overview-counting", state, settle: .milliseconds(900))
        state.close()
        counting.answer()

        let passed = ObjectServer()
        passed.change { $0.countRefusal = .countTookTooLong; $0.passedRows = 41_000_000 }
        let atLeast = await makeState(of: ObjectSamples.object(schema: nil), driver: .sqlite, database: "shop.sqlite", passed)
        try await write("object-overview-count-at-least", atLeast)

        for (name, refusal) in [("slow", ObjectReader.Refusal.countTookTooLong), ("on-request", .countsOnlyWhenAsked)] {
            let server = ObjectServer()
            server.change { $0.countRefusal = refusal }
            let state = await makeState(of: ObjectSamples.object(schema: nil), driver: .sqlite, database: "shop.sqlite", server)
            try await write("object-overview-count-\(name)", state)
            try await write("object-overview-count-\(name)-narrow", state, size: Self.narrowest)
        }
    }

    @Test func failures() async throws {
        for section in ObjectTabState.Section.allCases {
            let server = ObjectServer(), question: ObjectServer.Question = section == .overview ? .detail : .definition
            server.fail(question, with: Self.error)
            let failed = await makeState(at: section, server)
            try await write("object-\(section.rawValue)-failed", failed)
            try await write("object-\(section.rawValue)-failed-narrow", failed, size: Self.narrowest)
            server.fail(question, with: nil)
            let state = await makeState(at: section, server)
            server.fail(question, with: Self.error)
            state.read()
            await state.waitUntilRead()
            try await write("object-\(section.rawValue)-not-read-again", state)
        }
        let partly = ObjectServer()
        partly.fail(.keys, with: Self.error)
        partly.fail(.stats, with: Self.error)
        try await write("object-overview-partly-read", await makeState(partly))
    }

    @Test func aDroppedTable() async throws {
        let server = ObjectServer(), state = await makeState(server)
        server.fail(.detail, with: Self.error)
        server.change { $0.isListed = false }
        state.read()
        await state.waitUntilRead()
        try await write("object-gone-with-content", state, looks: ViewSnapshot.Look.allCases)
        try await write("object-gone", await makeState(server), looks: ViewSnapshot.Look.allCases)
    }

    @Test func anOpenTransaction() async throws {
        let server = ObjectServer(), state = await makeState(server)
        server.change { $0.isTransactionOpen = true }
        try await write("object-transaction-open", state)
        try await write("object-transaction-open-narrow", state, size: Self.narrowest)
        state.schemaWasListed(.listed)
        try await write("object-transaction-changed", state, looks: ViewSnapshot.Look.allCases)
        try await write("object-transaction-changed-narrow", state, size: Self.narrowest)

        // Behind a lock of the transaction, with and without what was read.
        let locked = ObjectServer(), before = await makeState(locked)
        locked.fail(.detail, with: DriverError.queryFailed(message: "canceling statement due to statement timeout", code: nil))
        locked.change { $0.isTransactionOpen = true }
        before.read()
        await before.waitUntilRead()
        try await write("object-transaction-locked-with-content", before)
        let first = await makeState(locked)
        try await write("object-transaction-locked", first)
        // Read Now was answered with an error.
        first.read()
        await first.waitUntilRead()
        try await write("object-transaction-read-now-failed", first)

        let alone = ObjectServer()
        alone.change {
            $0.isTransactionOpen = true
            $0.hasOneConnection = true
        }
        try await write("object-transaction-one-connection", await makeState(alone))
    }

    // MARK: Definition

    @Test func definition() async throws {
        let server = ObjectServer()
        server.change {
            $0.definition = """
            CREATE TABLE public.orders (
                id bigint DEFAULT nextval('orders_id_seq'::regclass) NOT NULL,
                customer_id bigint NOT NULL,
                status character varying(20) DEFAULT 'open'::character varying NOT NULL,
                total numeric(12,2),
                CONSTRAINT orders_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers (id) ON DELETE CASCADE
            );

            -- The orders of a customer, the newest first.
            CREATE INDEX orders_customer_id_placed_at_idx ON public.orders (customer_id, placed_at DESC);
            """
        }
        let state = await makeState(at: .definition, server)
        try await write("object-definition", state, looks: ViewSnapshot.Look.allCases)
        try await write("object-definition-narrow", state, size: Self.narrowest)
        state.copyDefinition()
        try await write("object-definition-copied", state)
        try await ViewSnapshot.write(
            "object-definition-find", size: Self.size, looks: [.light], prepare: { root in
                let editor = try #require(root.window.flatMap(PaneKeyboard.editor))
                editor.lastFind = LastFind()
                editor.perform(.replace)
                let finder = try #require(editor.finder)
                finder.bar.set(FindQuery(text: "orders"), replacement: "")
                finder.queryChanged()
                for _ in 0..<400 where finder.isSearching { try await Task.sleep(nanoseconds: 5_000_000) }
            },
            ObjectTabView(state: state, isConnectionLost: false) { _ in }
        )

        let empty = ObjectServer()
        empty.change { $0.definition = "" }
        try await write("object-definition-empty", await makeState(at: .definition, empty))

        let routine = ObjectServer()
        routine.change {
            $0.definition = "CREATE OR REPLACE FUNCTION public.refresh_totals()\n RETURNS void\n LANGUAGE sql\nAS $function$\n  SELECT 1;\n$function$"
        }
        try await write("object-routine", await makeState(of: ObjectSamples.object("refresh_totals", .function), at: .definition, routine))

        let large = ObjectServer()
        large.change {
            let columns = (1 ... 6_000).map { "    measure_\($0) double precision DEFAULT 0 NOT NULL" }
            let checks = (1 ... 400).map { "'value \($0)'" }.joined(separator: ", ")
            $0.definition = "CREATE TABLE measures (\n    kind text CHECK (kind IN (\(checks))),\n" + columns.joined(separator: ",\n") + "\n);"
        }
        try await write("object-definition-6000-lines", await makeState(at: .definition, large))
    }
}
