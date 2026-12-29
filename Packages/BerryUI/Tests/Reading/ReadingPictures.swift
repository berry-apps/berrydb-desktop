import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// Every state of the panel of a reading, for a person to look at.
@MainActor
@Suite("Reading pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ReadingPictures {
    private static let wide = CGSize(width: 900, height: 420)
    /// The narrowest pane a window can have.
    private static let narrowest = CGSize(width: 320, height: 560)
    private static let longName = "customer_order_fulfilment_exception_reconciliation_snapshots_2019_archive_do_not_use"

    private func write(_ name: String, _ model: ReadingModel, looks: [ViewSnapshot.Look] = [.light]) async throws {
        for (suffix, size) in [("", Self.wide), ("-narrow", Self.narrowest)] {
            let panel = ReadingPanel(model, onClose: {}) { result in
                if result.isOver, let number = result.number(.rows), let value = number.value {
                    EvidenceButton(evidence: number.evidence, text: ReadingText.value(of: number.evidence, value))
                }
            }
            try await ViewSnapshot.write(
                "reading-\(name)\(suffix)", size: size, looks: looks, settle: .milliseconds(400),
                VStack { panel.bentoCard(); Spacer(minLength: 0) }.padding(BerryTheme.Space.md)
            )
        }
    }

    private func loaded(
        _ stand: ReadingStand, table: String = "orders", _ measures: [ReadingMeasure] = [.rows], way: ReadingWay? = nil
    ) async -> ReadingModel {
        let model = stand.model(of: TableRef(database: "public", name: table), measures)
        model.load()
        await model.settle()
        if let way { model.way = way }
        return model
    }

    /// The panel after `results`, of which the last can be its end.
    private func after(
        _ results: [ReadingResult], _ stand: ReadingStand, way: ReadingWay? = nil, table: String = "orders"
    ) async throws -> ReadingModel {
        let model = await loaded(stand, table: table, way: way)
        model.start()
        for result in results { stand.give(result) }
        if results.last?.end != nil {
            await model.settle()
        } else if let rows = results.last?.rowsRead {
            try await until { await model.result?.rowsRead == rows }
        }
        return model
    }

    @Test func beforeTheStart() async throws {
        try await write("before", await loaded(ReadingStand()), looks: ViewSnapshot.Look.allCases)

        let production = ReadingStand()
        (production.isProduction, production.isTransactionOpen) = (true, true)
        try await write("before-production", await loaded(production))
        try await write("before-production-chosen", await loaded(production, way: .parts))

        let unknown = ReadingStand()
        unknown.cost = .success(ReadingStand.cost(rows: nil, bytes: nil))
        try await write("before-unknown-size", await loaded(unknown))

        let large = ReadingStand()
        large.cost = .success(ReadingStand.cost(rows: 98_000_000, bytes: 21_474_836_480))
        try await write("before-large", await loaded(large))

        let whole = ReadingStand()
        whole.cost = .success(ReadingStand.onlyWhole())
        try await write("before-only-whole", await loaded(whole))

        let view = ReadingStand(), sample = ReadingWay.sample(rows: 50_000)
        view.cost = .success(ReadingStand.cost(
            rows: nil, bytes: nil, offers: [.init(way: .whole, notes: [.runsView])], notOffered: [sample: .runsView, .parts: .runsView], usual: nil
        ))
        try await write("before-view", await loaded(view))

        let file = ReadingStand()
        file.driver = .sqlite
        try await write("before-sqlite-whole", await loaded(file, way: .whole))

        let check = ReadingStand(), parent = TableRef(database: "public", name: "customers")
        check.cost = .success(ReadingStand.cost(usual: .sample(rows: 50_000), otherTables: [parent]))
        let key = ParentKey(columns: ["customer_id"], parent: parent, key: ["id"])
        try await write("before-other-reading", await loaded(check, [.rows, .withoutParent(key)]))

        try await write("before-long-name", await loaded(ReadingStand(), table: Self.longName))
    }

    @Test func meanwhile() async throws {
        let first = ReadingStand.result(rows: 480_000, timeLeft: .seconds(95))
        try await write("running", try await after([first], ReadingStand()), looks: ViewSnapshot.Look.allCases)
        try await write("running-above-estimate", try await after([ReadingStand.result(rows: 1_500_000)], ReadingStand()))
        try await write("running-waiting", try await after([ReadingStand.result(rows: 480_000, isWaiting: true)], ReadingStand()))
        try await write("running-whole", try await after([], ReadingStand(), way: .whole))
        let ending = try await after([first], ReadingStand())
        ending.pause()
        try await write("running-ending", ending)
        try await write("running-long-name", try await after([first], ReadingStand(), table: Self.longName))
    }

    @Test func afterTheEnd() async throws {
        let whole = ReadingStand.result(rows: 1_290_412, .finished)
        try await write("whole", try await after([whole], ReadingStand()), looks: ViewSnapshot.Look.allCases)
        let ends: [(String, ReadingResult)] = [
            ("paused", ReadingStand.result(rows: 480_000, .early(.stopped), canGoOn: true)),
            ("stopped", ReadingStand.result(rows: 480_000, .early(.stopped))),
            ("limit", ReadingStand.result(rows: 10_000_000, .rowLimit, canGoOn: true)),
            ("time", ReadingStand.result(rows: 480_000, .early(.tookTooLong), canGoOn: true)),
            ("connection-lost", ReadingStand.result(rows: 480_000, .early(.connectionLost), canGoOn: true)),
            ("no-right", ReadingStand.result(rows: 0, .early(.missingRight("SELECT")))),
            ("not-in-parts", ReadingStand.result(rows: 10_000, .notInParts(ReadingStand.onlyWhole(.planReadsAll)))),
            ("table-changed", ReadingStand.result(rows: 0, .tableChanged)),
            ("plan-not-shown", ReadingStand.result(rows: 1_290_412, .finished, notes: [.planNotShown])),
        ]
        for (name, result) in ends { try await write(name, try await after([result], ReadingStand())) }
        let unsaved = ReadingStand()
        unsaved.isSaved = false
        try await write("paused-not-kept", try await after([ReadingStand.result(rows: 480_000, .early(.stopped), canGoOn: true)], unsaved))
    }

    @Test func refused() async throws {
        for (name, error) in [
            ("in-use", SideConnectionInUse()), ("no-answer", SideReadTimedOut()), ("no-connection", SidePlanRefused.noConnection),
            ("error", DriverError.queryFailed(message: "permission denied for table orders", code: nil)),
        ] as [(String, any Error)] {
            let stand = ReadingStand()
            stand.isPrivate = name == "no-connection"
            stand.cost = .failure(error)
            try await write("refused-\(name)", await loaded(stand))
        }
    }

    @Test func questions() async throws {
        for (name, isProduction) in [("production", true), ("costs-money", false)] {
            let stand = ReadingStand()
            stand.isProduction = isProduction
            stand.cost = .success(ReadingStand.cost(
                offers: [.init(way: .parts, rows: 1_284_000, notes: isProduction ? [] : [.costsMoney])], asksFirst: true
            ))
            let model = await loaded(stand, way: .parts)
            model.start()
            try await until { await !stand.questions.isEmpty }
            try ViewSnapshot.write("reading-question-\(name)", try #require(stand.questions.first).makeAlert())
        }
    }

    /// The button beside the estimate, the panel under the facts, and the
    /// number that takes the place of the estimate.
    @Test func onThePageOfATable() async throws {
        let stand = ReadingStand(), server = ObjectServer()
        stand.columns = ObjectSamples.orders.columns
        let state = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: .postgres, database: "shop", reader: server.reader,
            newRowCount: { stand.model(of: $0.object.ref) }, pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        await state.waitUntilRead()
        state.wantsFocus = false
        func write(_ name: String) async throws {
            for (suffix, width) in [("", CGFloat(900)), ("-narrow", 320)] {
                try await ViewSnapshot.write(
                    "reading-page-\(name)\(suffix)", size: CGSize(width: width, height: 900), settle: .milliseconds(400),
                    ObjectTabView(state: state, isConnectionLost: false) { _ in }
                )
            }
        }
        try await write("button")
        state.countRows()
        try await write("panel")
        let model = try #require(state.rowCount)
        model.start()
        stand.give(ReadingStand.result(rows: 1_290_412, .finished))
        await model.settle()
        try await write("counted")
        state.closeRowCount()
        try await write("closed")
    }
}
