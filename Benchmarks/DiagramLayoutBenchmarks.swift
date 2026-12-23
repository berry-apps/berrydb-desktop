import BerryDiagram
import BerryDriverKit
import CoreGraphics
import Foundation
import Testing

// Layout benchmark for entity relationship diagrams: complete layouts of 50,
// 200 and 1,000 tables, and the least work that still gives a layout, which
// runs even when the time limit has passed. Opt-in like the rest of this
// target. The budgets are for a release build; a debug build only reports.

private let benchEnabled = ProcessInfo.processInfo.environment["BERRYDB_BENCH"] != nil

#if DEBUG
private let buildMode = "debug"
#else
private let buildMode = "release"
#endif

private struct FixedWidthText: DiagramTextMeasuring {
    func width(of text: String, as role: DiagramTextRole) -> CGFloat { CGFloat(7 * text.count) }
}

/// Tables that mostly refer to a few much used ones, with a key in twenty
/// the other way round, as real schemas have.
private func model(tables: Int, keys: Int) -> DiagramModel {
    // SplitMix64, for the same schema in every run.
    var state: UInt64 = 11
    func number(below limit: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((value ^ (value >> 31)) % UInt64(limit))
    }
    var parents = [[Int]](repeating: [], count: tables)
    for index in 0..<keys {
        let child = index < tables - 1 ? index + 1 : 1 + number(below: tables - 1)
        let parent = number(below: number(below: 2) == 0 ? child : max(1, child / 6))
        let (from, to) = index % 20 == 19 ? (parent, child) : (child, parent)
        if !parents[from].contains(to) { parents[from].append(to) }
    }
    func column(_ name: String, isPrimaryKey: Bool = false) -> ColumnInfo {
        ColumnInfo(name: name, declaredType: "INTEGER", isNullable: false, defaultValue: nil, isPrimaryKey: isPrimaryKey)
    }
    let refs = (0..<tables).map { TableRef(name: "table_\($0)") }
    return DiagramModel(
        details: refs.indices.map { index in
            TableDetail(
                ref: refs[index],
                columns: [column("id", isPrimaryKey: true)] + parents[index].map { column("table_\($0)_id") } + [column("name")],
                indexes: [], foreignKeys: []
            )
        },
        constraints: refs.indices.flatMap { index in
            parents[index].enumerated().map { ordinal, parent in
                ForeignKeyConstraint(
                    source: refs[index], target: refs[parent], ordinal: ordinal,
                    pairs: [.init(column: "table_\(parent)_id", referencedColumn: "id")], isEnforced: true, isValidated: true
                )
            }
        }
    )
}

/// The median of ten layouts.
private func medianTime(of model: DiagramModel, options: DiagramLayout.Options = .init()) throws -> Duration {
    let clock = ContinuousClock()
    let times = try (0..<10).map { _ in
        try clock.measure { _ = try DiagramLayout.arrange(model, options: options, measuring: FixedWidthText()) }
    }
    return times.sorted()[times.count / 2]
}

private func report(_ what: String, _ time: Duration, budget: Duration) {
    let milliseconds = String(format: "%.1f", time / .milliseconds(1))
    print("BENCH diagram layout \(what) \(buildMode): \(milliseconds) ms (budget \(budget))")
    if buildMode == "release" { #expect(time <= budget, "\(what)") }
}

@Suite("Diagram layout benchmarks", .serialized, .enabled(if: benchEnabled))
struct DiagramLayoutBenchmarks {
    @Test(arguments: [
        (tables: 50, keys: 75, budget: Duration.milliseconds(30)),
        (200, 300, .milliseconds(300)),
        (1000, 1500, .seconds(2)),
    ])
    func completeLayout(tables: Int, keys: Int, budget: Duration) throws {
        report("n=\(tables)", try medianTime(of: model(tables: tables, keys: keys)), budget: budget)
    }

    @Test func leastWork() throws {
        let time = try medianTime(of: model(tables: 200, keys: 300), options: .init(timeLimit: .zero))
        report("n=200 without time left", time, budget: .milliseconds(100))
    }
}
