import BerryDriverKit
import BerryGraph
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

/// The screen for functions, procedures and triggers in every state, for a
/// person to look at.
@MainActor
@Suite("Routines pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct RoutinesPictures {
    private struct Refused: Error {}

    private func work(_ catalog: RoutineCatalog?, hits: [RoutineSearch.Hit] = []) -> RoutinesModel.Work {
        var work = RoutinesModel.Work()
        work.load = { catalog }
        work.hits = { _ in
            AsyncThrowingStream { continuation in
                for hit in hits { continuation.yield(hit) }
                continuation.finish()
            }
        }
        return work
    }

    private func write(
        _ name: String, _ work: RoutinesModel.Work, schema: StoredSchemaPanel = .checked, driver: DriverID = .postgres,
        texts: RoutinesModel.Texts = .kept, production: ProductionRoutines? = nil, isReading: Bool = false,
        refresh: RoutineRefresh? = nil, notice: String? = nil,
        set: @MainActor (RoutinesModel) -> Void = { _ in }
    ) async throws {
        let model = RoutinesModel(work: work)
        set(model)
        let hasDetails = driver == .sqlserver
        for (suffix, width) in [("", 900.0), ("-narrow", 320)] {
            try await ViewSnapshot.write(
                "routines-\(name)\(suffix)", size: CGSize(width: width, height: 720), settle: .milliseconds(900),
                RoutinesView(
                    model: model, key: RoutinesModel.Key(texts: texts), schema: schema, driver: driver,
                    production: production.map { ProductionRoutinesOffer(routines: $0, driver: driver, hasDetails: hasDetails) },
                    hasDetails: hasDetails, isReading: isReading, refresh: refresh, notice: notice, onRead: {}, onOpen: { _ in }, onClose: {}
                )
            )
        }
    }

    private let shop = ListedRoutines.catalog(ListedRoutines.shop, listGaps: [.missingRight("TRIGGER")], views: ListedRoutines.views)
    private let many = ListedRoutines.catalog(ListedRoutines.many(5_000), listGaps: [.missingRight("VIEW DEFINITION")])

    @Test func fiveThousand() async throws {
        try await write("5000", work(many), driver: .sqlserver)
        let hits = ListedRoutines.many(400).map {
            RoutineSearch.Hit(id: $0.id, line: 12, excerpt: "UPDATE shop.orders SET total = total + NEW.amount WHERE id = NEW.order_id", count: 3)
        }
        try await write("5000-search", work(many, hits: hits), driver: .sqlserver) { $0.typed = "import_orders_1" }
    }

    @Test func aFew() async throws {
        try await write("few", work(shop))
        try await write("table", work(shop)) { $0.show(table: ListedRoutines.table("orders")) }
        try await write("table-none", work(shop)) { $0.show(table: ListedRoutines.table("nothing")) }
        try await write("search-none", work(shop)) { $0.typed = "zq" }
        let name = "recalculate_customer_order_line_item_allocation_history_of_all_regions_2019_to_2026"
        let long = ListedRoutines.routine(
            ListedRoutines.id(name, .trigger, on: name), writes: ["a", "b"], gaps: [.runTimeStatement], isDisabled: true, runsAs: .account("")
        )
        try await write("long-names", work(ListedRoutines.catalog([long])))
    }

    @Test func nothingToList() async throws {
        try await write("not-read", work(nil))
        try await write("schema-not-read", work(nil), schema: .showing())
        try await write("reading", work(nil), isReading: true)
        try await write("none", work(ListedRoutines.catalog([], listGaps: [.missingRight(nil)])), driver: .mysql)
        try await write("sqlite-none", work(ListedRoutines.catalog([])), driver: .sqlite)
        var failing = work(nil)
        failing.load = { throw Refused() }
        try await write("failed", failing)
    }

    @Test func textsThatAreNotKept() async throws {
        for (name, content) in [("deleted", BerryStore.DeletedContent.erased), ("waiting", .waiting), ("too-large", .fileTooLarge)] {
            var work = work(shop)
            work.deletedContent = { content }
            try await write("texts-\(name)", work, texts: .notKept) { $0.typed = "orders" }
        }
    }

    @Test func readings() async throws {
        try await write("notice", work(shop), notice: RoutineWords.notice(.noConnection))
        let refresh = RoutineRefresh(id: UUID(), step: .texts(done: 1_200, total: 5_000))
        try await write("refresh", work(many), isReading: true, refresh: refresh)
        try await write("refresh-first", work(nil), isReading: true, refresh: refresh)
        var reading = work(many)
        reading.readRest = { _, progress in
            await progress(.details(done: 1_240, total: 1_800))
            try? await Task.sleep(for: .seconds(60))
            return .cancelled
        }
        var model: RoutinesModel?
        try await write("rest", reading, driver: .sqlserver) { made in
            model = made
            Task { await made.readRest() }
        }
        model?.stop()
    }

    @Test func production() async throws {
        let schema = StoredSchemaPanel.showing(.production)
        try await write("production", work(nil), schema: schema, driver: .sqlserver, texts: .production, production: ProductionRoutines())
        let catalog = shop, once = ProductionRoutines { _, _ in (UUID(), catalog) }
        once.start(details: false)
        await once.check.task?.value
        try await write("production-read", work(catalog), schema: schema, driver: .sqlserver, texts: .production, production: once) {
            $0.typed = "orders"
        }
        let running = ProductionRoutines { _, progress in
            await progress(.texts(done: 1_500, total: 5_000))
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        running.start(details: false)
        try await write("production-reading", work(nil), schema: schema, driver: .sqlserver, texts: .production, production: running)
        running.stop()

        let lacking = ListedRoutines.catalog(ListedRoutines.many(300))
        let rest = ProductionRoutines { request, progress in
            if case .all = request { return (UUID(), lacking) }
            await progress(.details(done: 7, total: 23))
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        rest.start(details: false)
        await rest.check.task?.value
        try await write("production-rest", work(lacking), schema: schema, driver: .sqlserver, texts: .production, production: rest)
        rest.readRest()
        try await write("production-reading-rest", work(lacking), schema: schema, driver: .sqlserver, texts: .production, production: rest)
        rest.stop()
        try await write("production-mysql", work(nil), schema: schema, driver: .mysql, texts: .production, production: ProductionRoutines())
    }
}
