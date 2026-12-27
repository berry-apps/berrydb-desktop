import AppKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the rules found in a plan, above its steps.
@MainActor
@Suite("Findings above a plan", .serialized)
struct PlanFindingsViewTests {
    private struct Shown {
        var statement: String
        var document: String
        var plan: PlanResult
        var summary: PlanSummary
        var outline: PlanOutline
    }

    private static func postgres(_ name: String, measured: Bool = true) throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../BerryCore/Tests/Plans/Fixtures/postgres16/\(name).txt").standardized
        let parts = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n== measured ==\n")
        if measured { return try #require(parts.last) }
        return try #require(parts.first?.components(separatedBy: "\n== estimated ==\n").last)
    }

    private func read(
        _ document: String, of statement: String, driver: DriverID = .postgres, engine: String = "PostgreSQL"
    ) async throws -> Shown {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "Shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true),
            dialect: TestSQLDialect(), driverDisplayName: engine, tunnel: nil, recordHistory: false
        )
        let format = try #require(PlanReader.format(of: driver))
        let raw = RawPlan(format: format, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "")], rows: [[.text(document)]])
        var plan = PlanResult(statement: statement, session: session)
        let reading = await PlanResult.read(raw, statement: statement, objects: [], driver: driver) { graph in
            var orders = PlanSchema.Table(columns: ["id", "customer_id", "product_id", "status", "total", "note"])
            orders.rows = 100_000
            let steps = graph.steps.filter { $0.object?.name == "orders" }
            return Dictionary(uniqueKeysWithValues: steps.map { ($0.id, orders) })
        }
        guard case .plan(let summary, let outline) = reading else { throw CocoaError(.fileReadCorruptFile) }
        plan.reading = reading
        return Shown(statement: statement, document: document, plan: plan, summary: summary, outline: outline)
    }

    private func view(_ shown: Shown) async -> PlanResultView {
        PlanResultView(plan: shown.plan, buffer: await PlanPicture.buffer(shown.document), showsOriginal: false)
    }

    private func texts(_ outline: PlanOutline, engine: String = "PostgreSQL") -> [PlanFindingText] {
        outline.findings.list.map { PlanFindingText($0, in: outline, engine: engine) }
    }

    private static let filter = "SELECT * FROM orders WHERE product_id = 7"

    // MARK: Words

    @Test func aFindingNamesItsStepAndItsNumbers() async throws {
        let shown = try await read(Self.postgres("nested-loop-full-reads"), of: "SELECT 1")
        let text = try #require(texts(shown.outline).first)
        #expect(text.subject?.hasSuffix(" · orders") == true)
        let numbers = [2_000_000, 4_000].map { PlanNumberText.count($0) }
        #expect(text.observation == "Read \(numbers[0]) rows in 20 runs to keep \(numbers[1]).")

        let estimated = try await read(Self.postgres("one-step", measured: false), of: Self.filter)
        let hint = try #require(texts(estimated.outline).first)
        #expect(hint.observation.hasPrefix("Expected to read about \(PlanNumberText.count(100_000)) rows to keep about "))
        #expect(hint.direction == "An index on orders (product_id) can avoid it.")
    }

    @Test func whatAnEmptyListSays() async throws {
        let measured = try await read(Self.postgres("join-of-three-tables"), of: "SELECT 1").outline
        #expect(PlanFindingsView.note(measured, canBeMeasured: true) == "No problems found by these checks.")
        let estimated = try await read(Self.postgres("small-table", measured: false), of: "SELECT 1").outline
        #expect(PlanFindingsView.note(estimated, canBeMeasured: true)
            == "No problems found by these checks. These are estimates. Measuring the statement would show more.")
        // Such as in the window of saved plans, or for an INSERT on MySQL.
        #expect(PlanFindingsView.note(estimated, canBeMeasured: false) == "No problems found by these checks. These are estimates.")
        let found = try await read(Self.postgres("large-sort"), of: "SELECT 1").outline
        #expect(!found.findings.list.isEmpty && PlanFindingsView.note(found, canBeMeasured: true) == nil)
    }

    /// Every kind of finding in both languages, with nothing left in English.
    @Test func theFindingsInBothLanguages() async throws {
        let outline = try await self.read(Self.postgres("one-step"), of: Self.filter).outline
        let en = try PlanPicture.bundle("en"), vi = try PlanPicture.bundle("vi")
        func read(_ change: (inout PlanFinding.FullRead) -> Void) -> PlanFinding.Observation {
            var read = PlanFinding.FullRead(table: "orders", read: 20_000, kept: 5, isMeasured: true)
            change(&read)
            return .fullRead(read)
        }
        let index = PlanSuggestedIndex(impact: 99, table: "orders", columns: ["status"])
        var wide = index
        wide.included = ["note"]
        let observations: [PlanFinding.Observation] = [
            .misestimate(expected: 12, actual: 480_000, isRepeated: false), .misestimate(expected: 12, actual: 480, isRepeated: true),
            read { _ in }, read { $0.runs = 20 }, read { $0.isMeasured = false }, read { ($0.isMeasured, $0.isAtMost) = (false, true) },
            read { ($0.isMeasured, $0.runs) = (false, 20) }, read { $0.columns = ["status"] },
            read { ($0.columns, $0.indexes) = (["status"], ["by_status"]) },
            .spill(.sort(kilobytes: 12_856)), .spill(.sort(kilobytes: nil)), .spill(.hash(parts: 16)), .spill(.hash(parts: nil)),
            .spill(.grouping(kilobytes: 400)), .spill(.grouping(kilobytes: nil)),
            .repeats(runs: 2_000, time: 28, total: 38, isLookup: true), .repeats(runs: 2_000, time: 28, total: 38, isLookup: false),
            .slowPlanning(planning: 200, running: 3, isKept: true), .slowPlanning(planning: 200, running: 3, isKept: false), .slowCompiling(compiling: 67, total: 101), .serverSuggests(index),
            .serverSuggests(wide),
        ]
        for observation in observations {
            let finding = PlanFinding(observation: observation, step: nil, weight: 1)
            let english = PlanFindingText(finding, in: outline, engine: "SQL Server", bundle: en)
            let vietnamese = PlanFindingText(finding, in: outline, engine: "SQL Server", bundle: vi)
            #expect(english.observation != vietnamese.observation, "\(observation)")
            #expect(english.direction != vietnamese.direction, "\(observation)")
            #expect(!english.observation.contains("%") || english.observation.contains("99%"), "\(observation)")
        }
        let error = PlanFinding(observation: observations[0], step: 0, weight: 1)
        #expect(PlanFindingText(error, in: outline, engine: "", bundle: en).observation
            == "Expected 12 rows, got \(PlanNumberText.count(480_000)).")
    }

    @Test func aSizeAndATimeOutOfRangeAreStillShown() async throws {
        let outline = try await read(Self.postgres("one-step"), of: Self.filter).outline
        let spill = PlanFinding(observation: .spill(.sort(kilobytes: 1e300)), step: nil, weight: 1)
        let size = ByteCountFormatter.string(fromByteCount: .max, countStyle: .memory)
        #expect(PlanFindingText(spill, in: outline, engine: "PostgreSQL").observation.contains(size))
        #expect(PlanNumberText.time(1e300, locale: Locale(identifier: "en_US")) == "1E300 ms")
        #expect(PlanNumberText.time(90_000, locale: Locale(identifier: "en_US")) == "1m 30s")
    }

    @Test func theFindingsAreCopiedWithThePlan() async throws {
        let shown = try await read(Self.postgres("large-sort"), of: "SELECT 1")
        let text = shown.plan.markdown(shown.summary, shown.outline)
        let sort = try #require(texts(shown.outline).first)
        let line = "- \(sort.subject ?? ""): \(sort.observation) \(sort.direction)"
        #expect(sort.subject != nil && text.contains("\n\n" + line), "\(text)")
    }

    // MARK: Going to the step

    /// Also into a branch that is closed.
    @Test func aFindingSelectsItsStep() async throws {
        let outline = try await read(Self.postgres("nested-loop-full-reads"), of: "SELECT 1").outline
        let step = try #require(outline.findings.list.first?.step)
        let view = NSOutlineView()
        let column = NSTableColumn(identifier: PlanOutlineView.Column.action.identifier)
        view.addTableColumn(column)
        view.outlineTableColumn = column
        let coordinator = PlanOutlineView.Coordinator()
        view.dataSource = coordinator
        view.delegate = coordinator
        coordinator.show(outline, in: view)
        view.collapseItem(outline.roots[0], collapseChildren: true)
        #expect(view.numberOfRows == 1)

        coordinator.go(to: .init(step: step, request: 1), in: view)
        #expect((view.item(atRow: view.selectedRow) as? PlanOutline.Item) === outline.items[step])
        // SwiftUI updates the view again without a new request.
        view.selectRowIndexes([0], byExtendingSelection: false)
        coordinator.go(to: .init(step: step, request: 1), in: view)
        #expect(view.selectedRow == 0)
        coordinator.go(to: .init(step: step, request: 2), in: view)
        #expect((view.item(atRow: view.selectedRow) as? PlanOutline.Item) === outline.items[step])
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        for (name, isMeasured, width, height) in [
            ("nested-loop-full-reads", true, 1_100.0, 420.0), ("nested-loop-full-reads", true, 560, 420), ("wrong-count", true, 1_100, 420),
            ("wrong-count", true, 560, 260), ("join-of-three-tables", true, 1_100, 360), ("one-step", false, 700, 360),
            ("many-joins", true, 900, 420), ("hash-in-parts", true, 900, 420),
        ] {
            let shown = try await read(Self.postgres(name, measured: isMeasured), of: Self.filter)
            try await ViewSnapshot.write(
                "findings-\(name)-\(Int(width))", size: NSSize(width: width, height: height), view(shown)
            )
        }
        let document = try PlanPicture.document("scan-filter", in: "mssql2022")
        let shown = try await read(document, of: Self.filter, driver: .sqlserver, engine: "SQL Server")
        try await ViewSnapshot.write("findings-sqlserver", size: NSSize(width: 800, height: 420), view(shown))
    }
}
