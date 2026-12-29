import BerryDriverKit
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BerryGraph
@testable import BerryStore

@Suite("Searching the texts of routines")
struct RoutineSearchTests {
    private let profile = UUID()

    private func makeStore(_ texts: [(name: String, text: String)]) throws -> BerryStore {
        let store = try BerryStore(path: ":memory:"), now = Date(timeIntervalSince1970: 86_400)
        try store.save(
            ConnectionProfile(id: profile, driverID: "sqlserver", name: "Shop", host: "db.example"), key: SymmetricKey(size: .bits256)
        )
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = now }
        let facts = #"{"events":[],"settings":[]}"#
        let keys = texts.map { RoutineStorage.key(RoutineMergeTests.routine($0.name)) }
        _ = try store.applyRoutineListing(
            profileID: profile, entries: keys.map { (key: $0, mark: String?("1"), maskedFacts: facts, isRebuilt: false) }, isWhole: true,
            listGaps: nil, place: "db.example", scope: nil, now: now
        )
        var change: Int64?
        try store.applyRoutineTexts(
            profileID: profile, zip(keys, texts).map { RoutineTextWrite(key: $0, mark: "1", maskedFacts: facts, maskedText: $1.text, maskVersion: 1) },
            scope: nil, now: now, changeID: &change
        )
        return store
    }

    private func hits(for needle: String, in store: BerryStore) async throws -> [RoutineSearch.Hit] {
        var hits: [RoutineSearch.Hit] = []
        for try await hit in RoutineSearch.hits(for: needle, in: store, profileID: profile) { hits.append(hit) }
        return hits
    }

    @Test func aRoutineIsFoundOnceWithItsFirstLine() async throws {
        let store = try makeStore([
            ("one", "CREATE PROC one AS\r\n  SELECT Total FROM orders;\r\n  UPDATE orders SET total = 1"), ("two", "CREATE PROC two AS SELECT 1"),
        ])
        let found = try await hits(for: "TOTAL", in: store)
        #expect(found.map(\.id) == [RoutineMergeTests.routine("one")])
        #expect(found.first?.line == 2 && found.first?.count == 2)
        #expect(found.first?.excerpt == "SELECT Total FROM orders;")
        #expect(try await hits(for: "", in: store).isEmpty)
        #expect(try await hits(for: "tot%l", in: store).isEmpty)
    }

    @Test func anExcerptIsShortAndHoldsWhatWasFound() async throws {
        let filler = String(repeating: "abcdefghi ", count: 40)
        let store = try makeStore([("one", "CREATE PROC one AS SELECT '\(filler)needle\(filler)'")])
        let excerpt = try #require(try await hits(for: "needle", in: store).first?.excerpt)
        #expect(excerpt.count <= RoutineSearch.longestExcerpt && excerpt.contains("needle"))
        #expect(excerpt.hasPrefix("…") && excerpt.hasSuffix("…"))
        let long = String(repeating: "x", count: 300)
        let other = try makeStore([("one", "SELECT \(long)")])
        #expect(try await hits(for: long, in: other).first?.excerpt.count == RoutineSearch.longestExcerpt)
    }

    @Test func everyPartOfTheStoreIsSearched() async throws {
        let store = try makeStore((0..<450).map { ("p\($0)", "CREATE PROC p\($0) AS SELECT 1 FROM orders") })
        #expect(try await hits(for: "orders", in: store).count == 450)
    }

    /// A production database is read into memory alone.
    @Test func textsInMemoryAreSearchedLikeStoredOnes() async throws {
        // More than one part, and not in the order of the names.
        let texts = (0..<450).reversed().map { number in
            (name: "p\(number)", text: "CREATE PROC p AS\n  SELECT \(number % 3 == 0 ? "Total, total" : "id") FROM orders")
        }
        func routine(_ name: String, _ text: RoutineText?) -> RoutineInfo {
            RoutineInfo(
                entry: RoutineEntry(id: RoutineMergeTests.routine(name), facts: RoutineFacts(settings: [], events: []), isRebuilt: false),
                text: text, uses: RoutineUses(uses: [], gaps: []), callers: [], hasFormerNameInText: false
            )
        }
        let catalog = RoutineCatalog(
            routines: texts.map { routine($0.name, RoutineText(text: $0.text, form: .statement)) } + [routine("unread", nil)], listGaps: [], readAt: Date()
        )
        let store = try makeStore(texts)
        for needle in ["TOTAL", "orders", "p", "", "missing"] {
            var found: [RoutineSearch.Hit] = []
            for try await hit in RoutineSearch.hits(for: needle, in: catalog) { found.append(hit) }
            let stored = try await hits(for: needle, in: store)
            #expect(found.map(\.id) == stored.map(\.id))
            #expect(found.map(\.excerpt) == stored.map(\.excerpt) && found.map(\.line) == stored.map(\.line))
            #expect(found.map(\.count) == stored.map(\.count))
        }
    }

    /// The caller that stops listening ends the reading of the store.
    @Test func aSearchEndsWhenItIsCancelled() async throws {
        // Each part of 200 texts holds one hit, so the next one needs the
        // store.
        let store = try makeStore((1_000..<1_450).map { number in
            ("p\(number)", number % 200 == 0 ? "CREATE PROC p AS SELECT 1 FROM orders" : "CREATE PROC p AS SELECT 1")
        })
        #expect(try await hits(for: "orders", in: store).count == 3)
        let profile = profile, log = StatementLog(), queue = try #require(store.dbQueue)
        queue.inDatabase { db in
            db.trace { event in
                if case let .statement(statement) = event { log.append(statement.sql) }
            }
        }
        let search = Task {
            var count = 0
            for try await _ in RoutineSearch.hits(for: "orders", in: store, profileID: profile) {
                count += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return count
        }
        // It ends without another hit, or with the error of a cancelled task.
        if case .success(let count) = await search.result { #expect(count == 1) }
        queue.inDatabase { $0.trace(options: .statement, nil) }
        #expect(log.statements.filter { $0.contains("SELECT text FROM schema_routine") }.count == 200)
    }
}
