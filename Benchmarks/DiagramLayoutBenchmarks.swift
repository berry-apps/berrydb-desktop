import BerryDiagram
import BerryDriverKit
import CoreGraphics
import Foundation
import Testing

// Layout benchmark for entity relationship diagrams: complete layouts of 50,
// 200 and 1,000 tables, and the least work that still gives a layout, which
// runs even when the time limit has passed. Also two schemas whose time would
// grow with the cube of the keys if each key were compared with every pair of
// others: many keys that share a column, and many that no server enforces.
// Opt-in like the rest of this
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

/// Two tables with keys of two columns between them. The first column is the
/// same in every key, like that of a tenant.
private func modelWithSharedColumn(keys: Int) -> DiagramModel {
    let refs = ["parent", "child"].map { TableRef(name: $0) }
    let names = ["tenant_id"] + (0..<keys).map { "column_\($0)" }
    return DiagramModel(
        details: refs.map { ref in
            TableDetail(
                ref: ref,
                columns: names.map {
                    ColumnInfo(name: $0, declaredType: "INTEGER", isNullable: false, defaultValue: nil, isPrimaryKey: false)
                },
                indexes: [], foreignKeys: []
            )
        },
        constraints: names.dropFirst().enumerated().map { ordinal, name in
            ForeignKeyConstraint(
                source: refs[1], target: refs[0], ordinal: ordinal,
                pairs: ["tenant_id", name].map { .init(column: $0, referencedColumn: $0) },
                isEnforced: true, isValidated: true
            )
        }
    )
}

/// Tables that all refer to one, by keys that the server does not enforce.
private func modelOfWarehouse(tables: Int) -> DiagramModel {
    let id = ColumnInfo(name: "id", declaredType: "INTEGER", isNullable: false, defaultValue: nil, isPrimaryKey: true)
    let key = ColumnInfo(name: "hub_id", declaredType: "INTEGER", isNullable: false, defaultValue: nil, isPrimaryKey: false)
    let hub = TableRef(name: "hub")
    let children = (0..<tables).map { TableRef(name: "child_\($0)") }
    return DiagramModel(
        details: [TableDetail(ref: hub, columns: [id], indexes: [], foreignKeys: [])]
            + children.map { TableDetail(ref: $0, columns: [id, key], indexes: [], foreignKeys: []) },
        constraints: children.map { child in
            ForeignKeyConstraint(
                source: child, target: hub, ordinal: 0, pairs: [.init(column: "hub_id", referencedColumn: "id")],
                isEnforced: false, isValidated: false
            )
        }
    )
}

/// The median of ten runs.
private func medianTime(of work: () throws -> Void) rethrows -> Duration {
    let clock = ContinuousClock()
    let times = try (0..<10).map { _ in try clock.measure(work) }
    return times.sorted()[times.count / 2]
}

private func medianTime(of model: DiagramModel, options: DiagramLayout.Options = .init()) throws -> Duration {
    try medianTime { _ = try DiagramLayout.arrange(model, options: options, measuring: FixedWidthText()) }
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

    @Test func keysThatShareAColumn() throws {
        report("keys=1200 sharing a column", try medianTime(of: modelWithSharedColumn(keys: 1200)), budget: .milliseconds(200))
    }

    @Test func sceneOfKeysThatAreNotEnforced() throws {
        let model = modelOfWarehouse(tables: 400)
        let layout = try DiagramLayout.arrange(model, measuring: FixedWidthText())
        let time = medianTime { _ = DiagramScene(layout, of: model, measuring: FixedWidthText()) }
        report("scene of 400 keys not enforced", time, budget: .milliseconds(200))
    }

    /// Every key is one that the names tell, and none is declared.
    @Test func likelyRelationships() throws {
        var schema = model(tables: 500, keys: 750)
        schema.relationships = []
        #expect(try LikelyRelationships.find(in: schema).count > 600)
        report("likely relationships n=500", try medianTime { _ = try LikelyRelationships.find(in: schema) }, budget: .milliseconds(100))
    }

    /// What is done when one table was moved, up to the drawing.
    @Test func aMovedTable() throws {
        let schema = model(tables: 500, keys: 750)
        var board = DiagramBoard(try DiagramLayout.arrange(schema, measuring: FixedWidthText()))
        let table = try #require(schema.tables.first?.id)
        let time = try medianTime {
            board.places[table]?.x += 10
            let placed = try board.placed(schema, content: CardContent(), measuring: FixedWidthText())
            _ = DiagramScene(placed, of: schema, measuring: FixedWidthText())
            board = placed.board
        }
        report("moved table n=500", time, budget: .milliseconds(150))
    }
}
