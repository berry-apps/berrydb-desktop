import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import Synchronization
import Testing

@testable import BerryGraph

private let profile = UUID()
private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let started: Int64 = 1_700_000_000
private let readAt: Int64 = 1_790_000_000

@Suite("Statistics of SQL Server")
struct SQLServerStatisticsTests {
    private static let denied: DriverError = {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        return .queryFailed(message: "The user does not have permission to perform this action.", code: 297, fields: fields)
    }()

    private func facts(
        version: String = "16", edition: Int64 = 3, updateability: String = "READ_WRITE", autoClose: Bool = false, clock: Int64 = readAt
    ) -> RecordedConnection.Reply {
        .rows(
            "'ProductVersion'", columns: ["version", "edition", "read_at", "updateability", "auto_close"],
            rows: [[.text(version), .int(edition), .int(clock), .text(updateability), .int(autoClose ? 1 : 0)]]
        )
    }

    /// `dbo.orders`, the memory-optimized `dbo.fast` and the heap
    /// `archive.orders`, by their object IDs.
    private static let ids: [(id: Int64, schema: String, name: String)] = [(1, "dbo", "orders"), (2, "dbo", "fast"), (3, "archive", "orders")]

    /// - Parameter changing: tables whose rows another session has locked.
    private func tables(changing: Set<Int64> = [], outOfScope: Set<Int64> = []) -> RecordedConnection.Reply {
        .rows(
            "FROM sys.tables t WITH", columns: ["object_id", "schemaname", "relname", "in_memory", "in_scope", "in_change"],
            rows: Self.ids.map { table in
                [
                    .int(table.id), .text(table.schema), changing.contains(table.id) ? .null : .text(table.name), .int(table.id == 2 ? 1 : 0),
                    .int(outOfScope.contains(table.id) ? 0 : 1), .int(changing.contains(table.id) ? 1 : 0),
                ]
            }
        )
    }

    /// `orders` has a clustered index and another one.
    private func sizes(changing: Set<Int64> = []) -> RecordedConnection.Reply {
        let parts: [(table: Int64, index: Int64, partition: Int64, rows: Int64, bytes: BerryValue)] = [
            (1, 1, 71, 100, .int(12_288)), (1, 2, 72, 100, .int(4_096)), (2, 2, 74, 5, .null), (2, 0, 75, 5, .null), (3, 0, 73, 0, .int(0)),
        ]
        return .rows(
            "sys.allocation_units", columns: ["object_id", "index_id", "partition_id", "n_rows", "size_bytes", "in_change"],
            rows: parts.map {
                [.int($0.table), .int($0.index), .int($0.partition), .int($0.rows), $0.bytes, .int(changing.contains($0.table) ? 1 : 0)]
            }
        )
    }

    private func keys(_ rows: [[BerryValue]]? = nil) -> RecordedConnection.Reply {
        .rows(
            "sys.identity_columns",
            columns: ["object_id", "column_name", "column_type", "digits", "first_value", "step", "last_value", "in_change"],
            rows: rows ?? [identity("int", digits: 10, last: "2000")]
        )
    }

    private func identity(
        _ type: String, digits: Int64, first: String = "1", step: String = "1", last: String?
    ) -> [BerryValue] {
        [
            .int(1), .text("id"), .text(type), .int(digits), .text(first), .text(step), last.map(BerryValue.text) ?? .null, .int(0),
        ]
    }

    private let start = RecordedConnection.Reply.rows("sys.dm_os_sys_info", columns: ["started_at"], rows: [[.int(started)]])

    private let indexes = RecordedConnection.Reply.rows(
        "FROM sys.indexes", columns: ["object_id", "index_id", "indexrelname", "in_change"],
        rows: [
            [.int(1), .int(1), .text("pk"), .int(0)], [.int(1), .int(2), .text("by_day"), .int(0)], [.int(3), .int(0), .null, .int(0)],
            [.int(2), .int(2), .text("fast_pk"), .int(0)],
        ]
    )

    /// None for `by_day`.
    private let uses = RecordedConnection.Reply.rows(
        "sys.dm_db_index_usage_stats", columns: ["object_id", "index_id", "seeks", "scans", "lookups", "last_use"],
        rows: [
            [.int(1), .int(1), .int(4), .int(2), .int(3), .int(1_780_000_000)],
            [.int(3), .int(0), .int(0), .int(1), .int(0), .int(1_770_000_000)],
        ]
    )

    /// What a statement gets that waited for a lock.
    private static let lockTimeout: DriverError = {
        var fields = ServerErrorFields()
        fields.isStop = true
        return .queryFailed(message: "Lock request time out period exceeded.", code: 1222, fields: fields)
    }()

    /// The first of `replies` that fits answers. What they do not hold is
    /// answered as by a server without a fault.
    private func harvest(
        _ replies: RecordedConnection.Reply..., scope: SchemaScope = .allUserSchemas
    ) async -> (reading: StatsReading, statements: [String]) {
        let all = replies + [facts(), tables(), keys(), sizes(), indexes, start, uses]
        let connection = SizingConnection(RecordedConnection(matching: .contains, replies: all))
        let reading = await StatsHarvester.harvest(profileID: profile, connection: connection, driver: .sqlserver, scope: scope, now: now)
        return (reading, connection.recorded.statements)
    }

    private func counters(_ record: SchemaStatsRecord?) throws -> [String: SchemaIndexCounters] {
        let text = try #require(record?.indexStats)
        return try JSONDecoder().decode([String: SchemaIndexCounters].self, from: Data(text.utf8))
    }

    private func table(_ schema: String, _ name: String, in reading: StatsReading) throws -> SchemaStatsRecord {
        try #require(reading.rows.first { $0.database == schema && $0.name == name })
    }

    private static func collapsed(_ sql: String) -> String { sql.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    // MARK: Numbers

    @Test func theNumbersOfATableAreTogether() async throws {
        let (reading, _) = await harvest()
        #expect(reading.countedAt == Date(timeIntervalSince1970: TimeInterval(readAt)) && reading.gaps.isEmpty)
        #expect(reading.rows.map(\.name) == ["orders", "fast", "orders"])
        // The counters can have begun later than the server.
        #expect(reading.rows.allSatisfy { $0.updatedAt == now && $0.countsSince == nil })

        let orders = try table("dbo", "orders", in: reading)
        #expect(orders.rows == 100 && orders.sizeBytes == 16_384)
        // The scans of all indexes, and their seeks with their lookups.
        #expect(orders.seqScan == 2 && orders.idxScan == 7)
        #expect(orders.health == SchemaTableHealth(
            keys: [SchemaKeyUse(column: "id", type: "int", last: 2_000, first: 1, limit: 2_147_483_647, isCycling: false)],
            lastRead: 1_780_000_000
        ))
        #expect(try counters(orders)["pk"] == SchemaIndexCounters(
            idxScan: 9, countsSince: started, oid: 71, lastScan: 1_780_000_000, isStartLoose: true
        ))
    }

    @Test func indexWithoutARowHasZeroUses() async throws {
        let indexes = try counters(try table("dbo", "orders", in: await harvest().reading))
        #expect(indexes["by_day"] == SchemaIndexCounters(idxScan: 0, countsSince: started, oid: 72, isStartLoose: true))
    }

    /// A heap has no name to keep its counters under.
    @Test func aHeapCountsForItsTableAlone() async throws {
        let heap = try table("archive", "orders", in: await harvest().reading)
        #expect(heap.rows == 0 && heap.sizeBytes == 0)
        #expect(heap.indexStats == nil && heap.seqScan == 1 && heap.idxScan == 0)
        // It has no identity column, which is not the same as one unread.
        #expect(heap.health == SchemaTableHealth(keys: [], lastRead: 1_770_000_000))
    }

    @Test func memoryOptimizedIndexIsUnknown() async throws {
        let (reading, statements) = await harvest()
        let fast = try table("dbo", "fast", in: reading)
        #expect(fast.indexStats == nil && fast.seqScan == nil && fast.idxScan == nil && fast.health?.lastRead == nil)
        #expect(fast.rows == 5 && fast.sizeBytes == nil)
        // Nor are spatial and XML indexes in the view, of the types 4 and 3.
        #expect(statements.filter { $0.contains("e.type IN (0, 1, 2, 5, 6)") }.count == 1)
    }

    /// They are in columns of their own.
    @Test func systemScansAreNotUse() async throws {
        let (_, statements) = await harvest()
        #expect(statements.count == 7 && !statements.contains { $0.contains("system_scans") || $0.contains("system_seeks") })
    }

    // MARK: Identity columns

    @Test func identityOfDecimal38() async throws {
        let most = String(repeating: "9", count: 38), last = String(repeating: "9", count: 37) + "0"
        let (reading, _) = await harvest(keys([identity("decimal", digits: 38, last: last)]))
        let key = try #require(try table("dbo", "orders", in: reading).health?.keys?.first)
        #expect(key.last == Decimal(string: last) && key.limit == Decimal(string: most) && key.type == "decimal(38, 0)")
        #expect(key.last?.description == last && key.limit.description == most)
    }

    @Test(arguments: [
        ("tinyint", 3, "0", "1", "254", "255"), ("smallint", 5, "1", "1", "7", "32767"), ("bigint", 19, "10", "10", "20", "9223372036854775807"),
        ("numeric", 5, "1", "1", "7", "99999"), ("smallint", 5, "-1", "-1", "-100", "-32768"), ("tinyint", 3, "200", "-1", "150", "0"),
    ] as [(String, Int64, String, String, String, String)])
    func anIdentityEndsWithItsType(type: String, digits: Int64, first: String, step: String, last: String, limit: String) async throws {
        let (reading, _) = await harvest(keys([identity(type, digits: digits, first: first, step: step, last: last)]))
        let key = try #require(try table("dbo", "orders", in: reading).health?.keys?.first)
        #expect(key.first == Decimal(string: first) && key.last == Decimal(string: last) && key.limit == Decimal(string: limit))
        #expect(key.unknown == nil && !key.isCycling)
    }

    @Test func anIdentityWithoutANumberWasNeverUsed() async throws {
        let (reading, _) = await harvest(keys([identity("int", digits: 10, last: nil)]))
        let key = try #require(try table("dbo", "orders", in: reading).health?.keys?.first)
        #expect(key.last == nil && key.unknown == .neverUsed && reading.gaps.isEmpty)
    }

    @Test func anIdentityOfAnUnknownTypeIsAGap() async throws {
        let (reading, _) = await harvest(keys([identity("decfloat", digits: 34, last: "1")]))
        #expect(try table("dbo", "orders", in: reading).health?.keys == nil)
        #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: .notGiven, tables: 1)])
    }

    // MARK: What is refused or not counted

    @Test(arguments: [
        ("16", 3, "VIEW SERVER PERFORMANCE STATE"), ("15", 3, "VIEW SERVER STATE"),
        ("12", 5, "VIEW DATABASE STATE / ##MS_ServerStateReader##"), ("12", 8, "VIEW SERVER STATE"),
    ] as [(String, Int64, String)])
    func loginWithoutServerStateKeepsSizesAndKeys(version: String, edition: Int64, right: String) async throws {
        let (reading, statements) = await harvest(
            facts(version: version, edition: edition), .fails("sys.dm_os_sys_info", with: Self.denied),
            .fails("sys.dm_db_index_usage_stats", with: Self.denied)
        )
        #expect(statements.count == 7)
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .missingRight(right))])
        let orders = try table("dbo", "orders", in: reading)
        #expect(orders.rows == 100 && orders.sizeBytes == 16_384 && orders.health?.keys?.first?.last == 2_000)
        #expect(reading.rows.allSatisfy { $0.indexStats == nil && $0.seqScan == nil && $0.idxScan == nil && $0.countsSince == nil })
        #expect(reading.rows.allSatisfy { $0.health != nil && $0.health?.lastRead == nil })
    }

    @Test func aRefusedStatementCostsOnlyItsNumbers() async throws {
        let failed = Evidence.Reason.failed("permission denied")
        let (withoutKeys, _) = await harvest(.fails("sys.identity_columns"))
        #expect(withoutKeys.gaps == [FindingGap(check: .keyNearLimit, reason: failed)])
        #expect(withoutKeys.rows.allSatisfy { $0.health != nil && $0.health?.keys == nil })
        #expect(try table("dbo", "orders", in: withoutKeys).health?.lastRead == 1_780_000_000)

        for part in ["FROM sys.indexes", "sys.dm_db_index_usage_stats"] {
            let (withoutUses, _) = await harvest(.fails(part))
            #expect(withoutUses.gaps == [FindingGap(check: .indexIdle, reason: failed)], "\(part)")
            let orders = try table("dbo", "orders", in: withoutUses)
            #expect(orders.rows == 100 && orders.health == SchemaTableHealth(keys: orders.health?.keys) && orders.indexStats == nil)
            #expect(orders.seqScan == nil && orders.idxScan == nil)
        }
    }

    /// Nobody knows then how long nothing used an index. With a time of the
    /// clock the store would end the watch of each.
    @Test func withoutTheStartEachWatchStaysAsItIs() async throws {
        let (reading, _) = await harvest(.fails("sys.dm_os_sys_info"))
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .failed("permission denied"))] && reading.countedAt == nil)
        let indexes = try counters(try table("dbo", "orders", in: reading))
        #expect(indexes["pk"]?.idxScan == 9 && indexes.values.allSatisfy { $0.countsSince == nil })
    }

    /// The numbers of partitions come with the sizes, and without one an index
    /// that is made anew looks like the one of before.
    @Test func withoutSizesTheKeysAreThere() async throws {
        let (reading, statements) = await harvest(.fails("sys.allocation_units"))
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .failed("permission denied"))] && statements.count == 4)
        let orders = try table("dbo", "orders", in: reading)
        #expect(orders.rows == nil && orders.sizeBytes == nil && orders.idxScan == nil && orders.indexStats == nil)
        #expect(orders.health?.keys?.count == 1)
        // So that the store keeps those of before.
        let whole = await harvest().reading
        #expect(reading.areSizesRefused && !whole.areSizesRefused)
    }

    private static let connection = ConnectionProfile(
        id: profile, driverID: "sqlserver", name: "Shop", host: "db.example.com", database: "shop"
    )

    private func savedConnection() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(Self.connection)
        try store.updateSchemaGraphState(profileID: profile) { $0.objectCount = 1 }
        return store
    }

    /// A refresh as the app makes it, from the server to the store.
    private func refresh(_ store: BerryStore, _ replies: RecordedConnection.Reply..., at time: Date) async {
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in ScriptedIntrospector() }, now: { time })
        let answers = RecordedConnection(matching: .contains, replies: replies + [facts(), tables(), keys(), sizes(), indexes, start, uses])
        await coordinator.requestStatistics(
            for: profile, place: Self.connection.placeFingerprint(database: "shop"), connection: SizingConnection(answers), driver: .sqlserver,
            scope: .allUserSchemas
        )
    }

    /// Another session holds `orders` during the second of three refreshes.
    @Test func aLockedTableKeepsTheTimeItsIndexesWereWatched() async throws {
        let store = try savedConnection(), first = Date(timeIntervalSince1970: TimeInterval(readAt))
        func readings() throws -> [String: Int] {
            let watches = try store.schemaIndexWatches(profileID: profile, objects: [(database: "dbo", name: "orders")])
            return Dictionary(uniqueKeysWithValues: watches.map { ($0.index, $0.readings) })
        }
        await refresh(store, facts(), at: first)
        #expect(try readings() == ["pk": 1, "by_day": 1])
        await refresh(store, facts(clock: readAt + 600), tables(changing: [1]), at: first + 600)
        #expect(try store.schemaStats(profileID: profile, database: "dbo", name: "orders") == nil)
        #expect(try readings() == ["pk": 1, "by_day": 1])
        await refresh(store, facts(clock: readAt + 1_200), at: first + 1_200)
        #expect(try readings() == ["pk": 2, "by_day": 2])
    }

    @Test func refusedSizesLeaveThoseOfBefore() async throws {
        let store = try savedConnection(), later = now + 3 * 86_400
        await refresh(store, at: now)
        await refresh(store, .fails("sys.allocation_units"), at: later)
        let orders = try #require(try store.schemaStats(profileID: profile, database: "dbo", name: "orders"))
        #expect(orders.rows == 100 && orders.sizeBytes == 16_384 && orders.idxScan == nil)
        #expect(orders.health?.sizeReadAt == Int64(now.timeIntervalSince1970) && orders.updatedAt == later)
        // One without a size on any day has none.
        let fast = try #require(try store.schemaStats(profileID: profile, database: "dbo", name: "fast"))
        #expect(fast.sizeBytes == nil && fast.health?.sizeReadAt == nil)

        await refresh(store, at: later + 3_600)
        let whole = try #require(try store.schemaStats(profileID: profile, database: "dbo", name: "orders"))
        #expect(whole.sizeBytes == 16_384 && whole.idxScan == 7 && whole.health?.sizeReadAt == nil)
    }

    /// No row, so that the stored numbers stay.
    @Test func withoutTheTablesNothingIsRead() async {
        let (reading, statements) = await harvest(.fails("FROM sys.tables t WITH"))
        let reason = Evidence.Reason.failed("permission denied")
        #expect(reading.rows.isEmpty && reading.countedAt == nil && statements.count == 2)
        #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: reason), FindingGap(check: .indexIdle, reason: reason)])
    }

    /// A database that closes by itself would pass for one that counts.
    @Test func withoutTheSettingsNoCounterIsTaken() async throws {
        let halfTold = RecordedConnection.Reply.rows(
            "'ProductVersion'", columns: ["version", "edition", "read_at", "updateability", "auto_close"],
            rows: [[.text("16"), .int(3), .int(readAt), .text("READ_WRITE"), .null]]
        )
        for (reply, reason) in [(.fails("'ProductVersion'"), .failed("permission denied")), (halfTold, .notGiven)]
            as [(RecordedConnection.Reply, Evidence.Reason)] {
            let (reading, statements) = await harvest(reply)
            #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: reason)] && reading.countedAt == nil)
            let orders = try table("dbo", "orders", in: reading)
            #expect(orders.rows == 100 && orders.sizeBytes == 16_384 && orders.health == SchemaTableHealth(keys: orders.health?.keys))
            #expect(orders.seqScan == nil && orders.idxScan == nil && orders.indexStats == nil && orders.health?.keys?.count == 1)
            #expect(!statements.contains { $0.contains("sys.dm_") })
        }
    }

    @Test func autoCloseIsNotCounting() async throws {
        let (reading, _) = await harvest(facts(autoClose: true))
        #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .serverDoesNotCount("AUTO_CLOSE = ON"))])
        // The watches end: what was used meanwhile is not known.
        #expect(reading.countedAt != nil)
        let orders = try table("dbo", "orders", in: reading)
        #expect(orders.seqScan == nil && orders.idxScan == nil && orders.countsSince == nil && orders.health?.lastRead == nil)
        #expect(try counters(orders)["pk"] == SchemaIndexCounters(idxScan: 9, oid: 71, isCounted: false, isStartLoose: true))
    }

    /// The heap has no index that would say where it was read.
    @Test func aReadOnlyDatabaseIsLikeAStandby() async throws {
        let (reading, _) = await harvest(facts(updateability: "READ_ONLY"))
        #expect(try counters(try table("dbo", "orders", in: reading)).values.allSatisfy { $0.isOnStandby == true })
        #expect(reading.rows.allSatisfy { $0.health != nil && $0.health?.lastRead == nil })
    }

    /// The start of the server is only the earliest time that the counters can
    /// have begun.
    @Test func everyStartIsLoose() async throws {
        let servers = [
            facts(), facts(version: "13"), facts(version: "12", edition: 5), facts(updateability: "READ_ONLY"), facts(autoClose: true),
        ]
        for server in servers {
            let (reading, _) = await harvest(server)
            #expect(try counters(try table("dbo", "orders", in: reading)).values.map(\.isStartLoose) == [true, true])
        }
    }

    // MARK: Schema changes and slow servers

    /// Each statement leaves out what one before it found in change.
    @Test func aTableInChangeIsLeftOut() async throws {
        let (reading, statements) = await harvest(tables(changing: [1]), sizes(changing: [3]))
        #expect(reading.rows.map(\.name) == ["fast"])
        #expect(reading.gaps == [
            FindingGap(check: .keyNearLimit, reason: .tookTooLong, tables: 2), FindingGap(check: .indexIdle, reason: .tookTooLong, tables: 2),
        ])
        // The store leaves the indexes of the two watched as they are.
        #expect(reading.leavesOutTables && reading.countedAt == Date(timeIntervalSince1970: TimeInterval(readAt)))
        let texts = statements.map(Self.collapsed)
        #expect(texts.filter { $0.contains("NOT IN (1)") }.count == 2 && texts.filter { $0.contains("NOT IN (1, 3)") }.count == 2)
        #expect(texts[2].hasSuffix("WHERE e.object_id NOT IN (1)") && texts[4].hasSuffix("AND e.object_id NOT IN (1, 3)"))
        // The server would wait for the table before it tries a plain condition.
        #expect(texts[6].hasSuffix("WHERE u.database_id = DB_ID() AND CASE WHEN u.object_id NOT IN (1, 3) THEN 1 ELSE 0 END = 1"))
    }

    @Test func aTableInChangeOutsideOfTheScopeIsNoGap() async {
        let (reading, statements) = await harvest(tables(changing: [2], outOfScope: [2, 3]))
        #expect(reading.rows.map(\.name) == ["orders"] && reading.gaps.isEmpty && reading.countedAt != nil && !reading.leavesOutTables)
        #expect(statements.last?.contains("NOT IN (2)") == true)
    }

    @Test func withEveryTableInChangeNothingIsRead() async {
        let (reading, _) = await harvest(tables(changing: [1, 2, 3]))
        #expect(reading.rows.isEmpty && reading.gaps == [
            FindingGap(check: .keyNearLimit, reason: .tookTooLong), FindingGap(check: .indexIdle, reason: .tookTooLong),
        ])
    }

    /// As for an account whose rights the server looks up first.
    @Test func aWaitForALockTookTooLong() async {
        let (reading, statements) = await harvest(.fails("FROM sys.tables t WITH", with: Self.lockTimeout))
        #expect(reading.rows.isEmpty && statements.count == 2 && reading.gaps == [
            FindingGap(check: .keyNearLimit, reason: .tookTooLong), FindingGap(check: .indexIdle, reason: .tookTooLong),
        ])
        let (withoutKeys, _) = await harvest(.fails("sys.identity_columns", with: Self.lockTimeout))
        #expect(withoutKeys.rows.count == 3 && withoutKeys.gaps == [FindingGap(check: .keyNearLimit, reason: .tookTooLong)])
    }

    @Test func aReadingThatRowsMovedUnderIsTriedAgain() async {
        let moved = DriverError.queryFailed(message: "Could not continue scan with NOLOCK due to data movement.", code: 601)
        let (reading, statements) = await harvest(.fails("sys.identity_columns", with: moved))
        #expect(statements.filter { $0.contains("sys.identity_columns") }.count == 2)
        #expect(reading.rows.count == 3 && reading.gaps.map(\.check) == [.keyNearLimit])
        let (_, once) = await harvest(.fails("sys.identity_columns"))
        #expect(once.filter { $0.contains("sys.identity_columns") }.count == 1)
    }

    @Test func aMigrationOfManyTablesMakesNoLongList() async {
        let columns = ["object_id", "schemaname", "relname", "in_memory", "in_scope", "in_change"]
        let one: [BerryValue] = [.int(1), .text("dbo"), .text("orders"), .int(0), .int(1), .int(0)]
        let changing = (Int64(10)...1_010).map { [.int($0), .text("dbo"), .null, .int(0), .int(1), .int(1)] as [BerryValue] }
        let (reading, statements) = await harvest(.rows("FROM sys.tables t WITH", columns: columns, rows: [one] + changing))
        #expect(statements.count == 2 && reading.rows.map(\.name) == ["orders"] && reading.areSizesRefused)
        #expect(reading.gaps == [
            FindingGap(check: .keyNearLimit, reason: .tookTooLong), FindingGap(check: .indexIdle, reason: .tookTooLong),
        ])
    }

    /// The driver ends no statement by itself. Only the one that is held has a
    /// short limit, since the others can wait long for their turn on a busy
    /// machine.
    @Test(.timeLimit(.minutes(10))) func aStatementHasALimitOfTime() async {
        let isHeld: @Sendable (String) -> Bool = { $0.contains("sys.identity_columns") }
        let recorded = RecordedConnection(
            matching: .contains, replies: [facts(), tables(), keys(), sizes(), indexes, start, uses],
            hold: { sql in if isHeld(sql) { try? await Task.sleep(for: .seconds(3_600)) } }
        )
        let reading = await SQLServerStatistics.harvest(
            profileID: profile, connection: SizingConnection(recorded), scope: .allUserSchemas, now: now,
            within: { isHeld($0) ? .milliseconds(10) : .seconds(3_600) }
        )
        #expect(reading.gaps == [FindingGap(check: .keyNearLimit, reason: .tookTooLong)] && reading.rows.count == 3)
    }

    // MARK: Statements

    @Test func everyStatementIsASelect() async {
        let (_, statements) = await harvest(scope: .schemas(["dbo", "it's"]))
        let parts = { (hint: String) in
            "(SELECT object_id, index_id, partition_id, hobt_id FROM sys.partitions WITH (\(hint)) UNION ALL "
                + "SELECT object_id, index_id, partition_id, hobt_id FROM sys.internal_partitions WITH (\(hint)))"
        }
        let most = "9223372036854775807"
        #expect(statements.map(Self.collapsed) == [
            """
            SELECT PARSENAME(CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')), 4) AS version, \
            CONVERT(int, SERVERPROPERTY('EngineEdition')) AS edition, \
            CONVERT(bigint, DATEDIFF(MINUTE, '19700101', SYSUTCDATETIME())) * 60 + DATEPART(SECOND, SYSUTCDATETIME()) AS read_at, \
            CONVERT(nvarchar(60), DATABASEPROPERTYEX(DB_NAME(), 'Updateability')) AS updateability, \
            (SELECT CONVERT(int, is_auto_close_on) FROM sys.databases WHERE database_id = DB_ID()) AS auto_close
            """,
            """
            SELECT t.object_id, s.name AS schemaname, c.name AS relname, CONVERT(int, t.is_memory_optimized) AS in_memory, \
            CASE WHEN s.name IN (N'dbo', N'it''s') THEN 1 ELSE 0 END AS in_scope, \
            CASE WHEN c.object_id IS NULL THEN 1 ELSE 0 END AS in_change \
            FROM sys.tables t WITH (NOLOCK) JOIN sys.schemas s WITH (NOLOCK) ON s.schema_id = t.schema_id \
            LEFT JOIN sys.tables c WITH (READPAST) ON c.object_id = t.object_id \
            WHERE s.name IN (N'dbo', N'it''s') OR c.object_id IS NULL
            """,
            """
            SELECT e.object_id, c.name AS column_name, TYPE_NAME(c.system_type_id) AS column_type, CONVERT(int, c.precision) AS digits, \
            CONVERT(varchar(40), CONVERT(decimal(38, 0), c.seed_value)) AS first_value, \
            CONVERT(varchar(40), CONVERT(decimal(38, 0), c.increment_value)) AS step, \
            CONVERT(varchar(40), CONVERT(decimal(38, 0), c.last_value)) AS last_value, \
            CASE WHEN c.object_id IS NULL THEN 1 ELSE 0 END AS in_change \
            FROM sys.identity_columns e WITH (NOLOCK) \
            LEFT JOIN sys.identity_columns c WITH (READPAST) ON c.object_id = e.object_id
            """,
            """
            SELECT x.object_id, x.index_id, MIN(x.first_id) AS partition_id, SUM(x.n_rows) AS n_rows, \
            CASE WHEN m.object_id IS NULL THEN SUM(x.pages) * 8192 END AS size_bytes, \
            CASE WHEN SUM(x.seen) = 0 THEN 0 ELSE 1 END AS in_change FROM ( \
            SELECT object_id, index_id, partition_id AS first_id, rows AS n_rows, 0 AS pages, 1 AS seen FROM sys.partitions WITH (READPAST) \
            UNION ALL SELECT p.object_id, p.index_id, \(most), 0, au.total_pages, 1 FROM \(parts("READPAST")) p \
            JOIN sys.allocation_units au WITH (READPAST) ON au.container_id = p.partition_id AND au.type = 2 \
            UNION ALL SELECT p.object_id, p.index_id, \(most), 0, au.total_pages, 1 FROM \(parts("READPAST")) p \
            JOIN sys.allocation_units au WITH (READPAST) ON au.container_id = p.hobt_id AND au.type <> 2 \
            UNION ALL SELECT object_id, index_id, \(most), 0, 0, -1 FROM sys.partitions WITH (NOLOCK) \
            UNION ALL SELECT p.object_id, p.index_id, \(most), 0, 0, -1 FROM \(parts("NOLOCK")) p \
            JOIN sys.allocation_units au WITH (NOLOCK) ON au.container_id = p.partition_id AND au.type = 2 \
            UNION ALL SELECT p.object_id, p.index_id, \(most), 0, 0, -1 FROM \(parts("NOLOCK")) p \
            JOIN sys.allocation_units au WITH (NOLOCK) ON au.container_id = p.hobt_id AND au.type <> 2 \
            ) x LEFT JOIN (SELECT object_id FROM sys.tables WITH (NOLOCK) WHERE is_memory_optimized = 1) m ON m.object_id = x.object_id \
            GROUP BY x.object_id, x.index_id, m.object_id
            """,
            """
            SELECT e.object_id, e.index_id, c.name AS indexrelname, CASE WHEN c.object_id IS NULL THEN 1 ELSE 0 END AS in_change \
            FROM sys.indexes e WITH (NOLOCK) LEFT JOIN sys.indexes c WITH (READPAST) \
            ON c.object_id = e.object_id AND c.index_id = e.index_id \
            WHERE e.type IN (0, 1, 2, 5, 6) AND e.is_disabled = 0 AND e.is_hypothetical = 0
            """,
            """
            SELECT (CONVERT(bigint, DATEDIFF(MINUTE, '19700101', sqlserver_start_time)) \
            - DATEPART(TZOFFSET, sqlserver_start_time AT TIME ZONE CURRENT_TIMEZONE_ID())) * 60 \
            + DATEPART(SECOND, sqlserver_start_time) AS started_at FROM sys.dm_os_sys_info
            """,
            """
            SELECT u.object_id, u.index_id, u.user_seeks AS seeks, u.user_scans AS scans, u.user_lookups AS lookups, \
            (CONVERT(bigint, DATEDIFF(MINUTE, '19700101', l.at)) - DATEPART(TZOFFSET, l.at AT TIME ZONE CURRENT_TIMEZONE_ID())) * 60 \
            + DATEPART(SECOND, l.at) AS last_use \
            FROM sys.dm_db_index_usage_stats u \
            OUTER APPLY ( SELECT MAX(v.at) AS at FROM (VALUES (u.last_user_seek), (u.last_user_scan), (u.last_user_lookup)) v(at) \
            WHERE v.at IS NOT NULL ) l \
            WHERE u.database_id = DB_ID()
            """,
        ])
    }

    /// An older server does not name its time zone, and has no
    /// memory-optimized tables before version 12. A cloud service says 12 and
    /// has all of it.
    @Test func whatAnOlderServerLacksIsNotAsked() async {
        func asked(_ server: RecordedConnection.Reply) async -> [String] {
            let text = await harvest(server).statements.filter { !$0.contains("allocation_units") }.joined(separator: "\n")
            return ["CURRENT_TIMEZONE_ID", "is_memory_optimized"].filter { text.contains($0) }
        }
        #expect(await asked(facts(version: "16")) == ["CURRENT_TIMEZONE_ID", "is_memory_optimized"])
        #expect(await asked(facts(version: "15")) == ["is_memory_optimized"])
        #expect(await asked(facts(version: "11")) == [])
        #expect(await asked(facts(version: "12", edition: 5)) == ["CURRENT_TIMEZONE_ID", "is_memory_optimized"])
    }

    /// Without the version a size could come out too small.
    @Test func whatTheSizesAskDependsOnTheVersion() {
        func asked(_ version: Int64?) -> [String] {
            let text = SQLServerTableSizes(version: version).ofAll(leavingOut: [])
            return ["internal_partitions", "is_memory_optimized", "allocation_units", "NULL AS size_bytes"].filter { text.contains($0) }
        }
        #expect(asked(13) == ["internal_partitions", "is_memory_optimized", "allocation_units"])
        #expect(asked(12) == ["is_memory_optimized", "allocation_units"])
        #expect(asked(11) == ["allocation_units"])
        #expect(asked(nil) == ["NULL AS size_bytes"])
    }

    @Test func anEmptyListOfSchemasNamesNoTable() async {
        let (_, statements) = await harvest(scope: .schemas([]))
        #expect(statements.filter { $0.contains("WHERE 1 = 0 OR") }.count == 1)
    }
}

/// A recorded connection that writes the statement about sizes as the one of
/// SQL Server does.
private actor SizingConnection: AllTableSizesExpressing {
    nonisolated let recorded: RecordedConnection

    init(_ recorded: RecordedConnection) { self.recorded = recorded }

    nonisolated var id: UUID { recorded.id }
    nonisolated var introspector: any Introspector { recorded.introspector }
    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { recorded.execute(sql) }
    nonisolated func cancelCurrentQuery() { recorded.cancelCurrentQuery() }
    func setDatabase(_ name: String) async throws { try await recorded.setDatabase(name) }
    func ping() async -> Bool { await recorded.ping() }
    func close() async { await recorded.close() }

    nonisolated func tableSizeSQL(of objectID: String, in catalog: String) -> (rows: String, bytes: String) { ("NULL", "NULL") }
    nonisolated func tableSizesSQL(leavingOut objectIDs: [Int64]) -> String {
        SQLServerTableSizes(version: 16).ofAll(leavingOut: objectIDs)
    }
}

/// On SQL Server 2022 and 2025. `.serialized`: the handlers of DB-Library for
/// errors and messages are global C functions of the process.
@Suite("Statistics on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty), .timeLimit(.minutes(5)))
struct SQLServerStatisticsServerTests {
    private static let password = "Berry_stats_2026!"

    private struct Scene {
        let database: String
        let owner: any DriverConnection
        /// May sign in and read `dbo.used` alone.
        let guest: any DriverConnection
    }

    private static let tables = [
        "CREATE TABLE dbo.used (id int IDENTITY PRIMARY KEY, a int, b int, note nvarchar(max))",
        "CREATE INDEX by_a ON dbo.used (a)", "CREATE INDEX by_b ON dbo.used (b)",
        "INSERT INTO dbo.used (a, b, note) SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT 1)), 1, 'x' FROM sys.all_columns",
        "CREATE TABLE dbo.heap (id decimal(38, 0) IDENTITY(5, 1), a int)",
        "CREATE TABLE dbo.columnar (a int, INDEX stored CLUSTERED COLUMNSTORE)", "INSERT INTO dbo.columnar (a) VALUES (1)",
        "CREATE TABLE dbo.down (id smallint IDENTITY(-1, -1) PRIMARY KEY, a int)", "INSERT INTO dbo.down (a) VALUES (1), (2)",
        "CREATE TABLE dbo.fast (id int IDENTITY PRIMARY KEY NONCLUSTERED, a int) WITH (MEMORY_OPTIMIZED = ON)",
        "INSERT INTO dbo.fast (a) VALUES (1)",
        "SELECT note FROM dbo.used WITH (INDEX (by_a)) WHERE a = 7", "SELECT COUNT(*) FROM dbo.used WITH (INDEX (1))",
        "SELECT COUNT(*) FROM dbo.heap", "SELECT COUNT(*) FROM dbo.columnar",
        "UPDATE STATISTICS dbo.used WITH FULLSCAN",
    ]

    /// - Parameter hasMemoryTables: a database with a place for them refuses
    ///   AUTO_CLOSE.
    private func withScene(on server: TestServer, hasMemoryTables: Bool = true, _ body: (Scene) async throws -> Void) async throws {
        let name = "berry_stats_\(UUID().uuidString.prefix(8).lowercased())"
        func connect(_ database: String?, as login: (name: String, password: String)? = nil) async throws -> any DriverConnection {
            try await SQLServerDriver().connect(ConnectionConfig(
                driver: .sqlserver, name: "statistics", host: server.host, port: server.port,
                username: login?.name ?? server.username, password: login?.password ?? server.password, database: database
            ))
        }
        let maker = try await connect(server.database)
        var failure: (any Error)?
        do {
            let memory = [
                "ALTER DATABASE \(name) ADD FILEGROUP mem CONTAINS MEMORY_OPTIMIZED_DATA",
                "ALTER DATABASE \(name) ADD FILE (NAME = 'mem', FILENAME = '/var/opt/mssql/data/\(name)') TO FILEGROUP mem",
            ]
            for sql in ["CREATE DATABASE \(name)", "CREATE LOGIN \(name) WITH PASSWORD = '\(Self.password)'"] + (hasMemoryTables ? memory : []) {
                try await rows(sql, on: maker)
            }
            let owner = try await connect(name)
            do {
                let rights = ["CREATE USER \(name) FOR LOGIN \(name)", "GRANT SELECT ON dbo.used TO \(name)"]
                let tables = Self.tables.filter { hasMemoryTables || !$0.contains("dbo.fast") }
                for sql in tables + rights { try await rows(sql, on: owner) }
                let guest = try await connect(name, as: (name, Self.password))
                do { try await body(Scene(database: name, owner: owner, guest: guest)) } catch { failure = error }
                await guest.close()
            } catch { failure = failure ?? error }
            await owner.close()
        } catch { failure = failure ?? error }
        for sql in ["ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(name)", "DROP LOGIN \(name)"] {
            _ = try? await rows(sql, on: maker)
        }
        await maker.close()
        if let failure { throw failure }
    }

    private func harvest(_ connection: any DriverConnection) async -> StatsReading {
        await StatsHarvester.harvest(profileID: profile, connection: connection, driver: .sqlserver, scope: .allUserSchemas, now: now)
    }

    private func counters(_ name: String, in reading: StatsReading) throws -> [String: SchemaIndexCounters] {
        let text = try #require(reading.rows.first { $0.name == name }?.indexStats)
        return try JSONDecoder().decode([String: SchemaIndexCounters].self, from: Data(text.utf8))
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theNumbersAreThoseOfTheServer(server: TestServer) async throws {
        try await withScene(on: server) { scene in
            let heard = Mutex<[String]>([])
            let reading = await StatementText.$listener.withValue({ sql in heard.withLock { $0.append(sql) } }) { await harvest(scene.owner) }
            let statements = heard.withLock { $0 }
            #expect(statements.count == 7 && statements.allSatisfy { $0.hasPrefix("SELECT ") })
            #expect(reading.gaps.isEmpty, "\(reading.gaps)")
            #expect(reading.rows.map(\.name).sorted() == ["columnar", "down", "fast", "heap", "used"])

            // What the page of one table says.
            let size = try #require(scene.owner as? any TableSizeExpressing).tableSizeSQL(of: "t.object_id", in: "sys")
            for row in try await rows("SELECT t.name, \(size.rows), \(size.bytes) FROM sys.tables t", on: scene.owner) {
                let name = try #require(row[0].displayString), record = try #require(reading.rows.first { $0.name == name })
                #expect(record.rows.map { "\($0)" } == row[1].displayString, "\(name)")
                #expect(record.sizeBytes.map { "\($0)" } == row[2].displayString, "\(name)")
                #expect((record.sizeBytes == nil) == (name == "fast"), "\(name)")
            }

            func key(_ name: String) -> SchemaKeyUse? { reading.rows.first { $0.name == name }?.health?.keys?.first }
            #expect(key("used") == SchemaKeyUse(column: "id", type: "int", last: 2_000, first: 1, limit: 2_147_483_647, isCycling: false))
            #expect(key("down") == SchemaKeyUse(column: "id", type: "smallint", last: -2, first: -1, limit: -32_768, isCycling: false))
            #expect(key("fast")?.last == 1)
            #expect(key("heap")?.unknown == .neverUsed && key("heap")?.limit == Decimal(string: String(repeating: "9", count: 38)))
            #expect(reading.rows.first { $0.name == "columnar" }?.health?.keys == [])

            // `by_b` was read for its statistics alone.
            let used = try counters("used", in: reading)
            #expect(used["by_a"]?.idxScan == 1 && used["by_b"]?.idxScan == 0 && used["by_b"]?.lastScan == nil)
            let columnar = try counters("columnar", in: reading), heap = try #require(reading.rows.first { $0.name == "heap" })
            #expect(columnar["stored"]?.idxScan == 1 && heap.seqScan == 1 && heap.indexStats == nil)
            let fast = try #require(reading.rows.first { $0.name == "fast" })
            #expect(fast.rows == 1 && fast.seqScan == nil && fast.indexStats == nil)

            // All three are of one clock, whatever the zone of the server is.
            let readAt = try #require(reading.countedAt).timeIntervalSince1970
            let start = try #require(used["by_a"]?.countsSince), last = try #require(used["by_a"]?.lastScan)
            #expect(start <= last && TimeInterval(last) <= readAt + 1 && readAt - TimeInterval(last) < 600)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aLoginOfFewRightsGetsSizesAndKeys(server: TestServer) async throws {
        try await withScene(on: server) { scene in
            let reading = await harvest(scene.guest)
            #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .missingRight("VIEW SERVER PERFORMANCE STATE"))])
            #expect(reading.rows.map(\.name) == ["used"] && reading.countedAt == nil)
            let used = try #require(reading.rows.first)
            #expect(used.rows == 2_000 && (used.sizeBytes ?? 0) > 0 && used.health?.keys?.first?.last == 2_000)
            #expect(used.idxScan == nil && used.indexStats == nil)
        }
    }

    /// An account that sees all metadata reads the other tables. For the guest
    /// the server waits for the rights on the table, until its own limit.
    @Test(arguments: TestServer.sqlServerFamily, [
        "ALTER TABLE dbo.down ADD z int", "TRUNCATE TABLE dbo.down", "ALTER INDEX ALL ON dbo.down REBUILD",
        "CREATE TABLE dbo.new (id int IDENTITY PRIMARY KEY)",
    ])
    func anOpenSchemaChangeCostsItsTableAlone(server: TestServer, change: String) async throws {
        try await withScene(on: server) { scene in
            let reader = try await SQLServerDriver().connect(ConnectionConfig(
                driver: .sqlserver, name: "statistics", host: server.host, port: server.port, username: server.username,
                password: server.password, database: scene.database
            ))
            for connection in [reader, scene.guest] { try await rows("SET LOCK_TIMEOUT 1000", on: connection) }
            try await rows("BEGIN TRANSACTION", on: scene.owner)
            try await rows(change, on: scene.owner)
            let whole = await harvest(reader), refused = await harvest(scene.guest)
            try await rows("ROLLBACK", on: scene.owner)
            await reader.close()

            #expect(whole.gaps == [
                FindingGap(check: .keyNearLimit, reason: .tookTooLong, tables: 1), FindingGap(check: .indexIdle, reason: .tookTooLong, tables: 1),
            ])
            let isNew = change.hasPrefix("CREATE")
            #expect(whole.rows.map(\.name).sorted() == ["columnar"] + (isNew ? ["down"] : []) + ["fast", "heap", "used"])
            let used = try #require(whole.rows.first { $0.name == "used" })
            #expect(used.rows == 2_000 && (used.sizeBytes ?? 0) > 0 && used.health?.keys?.first?.last == 2_000)
            #expect(try counters("used", in: whole)["by_a"]?.idxScan == 1)
            // It is either read or not, and nothing of it is 0 for that reason.
            #expect(refused.rows.allSatisfy { $0.name == "used" && $0.rows == 2_000 })
            #expect(refused.gaps.allSatisfy { $0.reason == .tookTooLong || $0.check == .indexIdle })
        }
    }

    /// `index_id` is the same for the two.
    @Test(arguments: TestServer.sqlServerFamily)
    func anIndexInThePlaceOfAnotherIsNotTakenForIt(server: TestServer) async throws {
        try await withScene(on: server) { scene in
            let before = try counters("used", in: await harvest(scene.owner))["by_b"]?.oid
            for sql in ["DROP INDEX by_b ON dbo.used", "CREATE INDEX by_b ON dbo.used (b, a)"] { try await rows(sql, on: scene.owner) }
            let after = try counters("used", in: await harvest(scene.owner))["by_b"]?.oid
            #expect(before != nil && after != nil && before != after)
        }
    }

    /// The use is there until the last connection closes, and gone after it.
    @Test(arguments: TestServer.sqlServerFamily)
    func aDatabaseThatClosesByItselfKeepsNoCount(server: TestServer) async throws {
        try await withScene(on: server, hasMemoryTables: false) { scene in
            try await rows("ALTER DATABASE \(scene.database) SET AUTO_CLOSE ON", on: scene.owner)
            let reading = await harvest(scene.owner)
            #expect(reading.gaps == [FindingGap(check: .indexIdle, reason: .serverDoesNotCount("AUTO_CLOSE = ON"))])
            let used = try #require(reading.rows.first { $0.name == "used" })
            #expect(used.rows == 2_000 && used.health?.keys?.first?.last == 2_000)
            #expect(used.seqScan == nil && used.idxScan == nil && used.countsSince == nil && used.health?.lastRead == nil)
            let indexes = try counters("used", in: reading)
            #expect(indexes.count == 3 && indexes.values.allSatisfy { $0.isCounted == false && $0.countsSince == nil && $0.lastScan == nil })
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theSettingsOfTheDatabaseAreSeen(server: TestServer) async throws {
        try await withScene(on: server) { scene in
            try await rows("ALTER DATABASE \(scene.database) SET READ_ONLY WITH ROLLBACK IMMEDIATE", on: scene.owner)
            #expect(try counters("used", in: await harvest(scene.owner)).values.allSatisfy { $0.isOnStandby == true && $0.isCounted == nil })
        }
    }
}
