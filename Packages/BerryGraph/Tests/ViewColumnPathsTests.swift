import BerryDriverKit
import Foundation
import Testing

@testable import BerryGraph

@Suite("Paths of view columns")
struct ViewColumnPathsTests {
    private static func table(_ name: String) -> TableRef { TableRef(database: "app", name: name) }
    private static func step(_ table: String, _ column: String) -> ViewColumnStep { ViewColumnStep(table: self.table(table), column: column) }
    /// A view with the one column `x`.
    private static func view(from table: String, _ column: String = "x") -> ViewColumns {
        ViewColumns(placed: [("x", .column(step(table, column)))])
    }

    /// The names of the views that were asked for, `v` first, and what is
    /// known after the last answer.
    private static func follow(
        _ views: [String: ViewColumns], tables: [String] = ["orders"], unlisted: Set<String> = []
    ) throws -> (asked: [String], paths: ViewColumnPaths) {
        var kinds: [TableRef: SchemaObjectKind] = [:]
        for name in tables { kinds[table(name)] = .table }
        for name in views.keys where !unlisted.contains(name) { kinds[table(name)] = .view }
        let first = try #require(views["v"])
        var paths = ViewColumnPaths(of: table("v"), first, kinds: kinds), asked = ["v"]
        while let next = paths.next {
            asked.append(next.name)
            let answer = try #require(views[next.name])
            paths.add(answer)
        }
        return (asked, paths)
    }

    private static func path(_ views: [String: ViewColumns], _ column: String = "x") throws -> ViewColumnPath? {
        try follow(views).paths.path(of: column)
    }

    @Test func aPathGoesThroughViews() throws {
        #expect(try Self.path(["v": Self.view(from: "orders", "total")]) == ViewColumnPath(steps: [Self.step("orders", "total")]))
        let through = try Self.path(["v": Self.view(from: "open_orders"), "open_orders": Self.view(from: "orders", "total")])
        #expect(through == ViewColumnPath(steps: [Self.step("open_orders", "x"), Self.step("orders", "total")]))
    }

    /// The column of the view between is all that there is to name, as for a
    /// view that is a UNION.
    @Test func aPathEndsAtAnExpression() throws {
        let known = ["v": Self.view(from: "totals"), "totals": ViewColumns(placed: [("x", .noSingleColumn)])]
        #expect(try Self.path(known) == ViewColumnPath(steps: [Self.step("totals", "x")]))
        #expect(try Self.path(["v": ViewColumns(placed: [("x", .noSingleColumn)])]) == nil)
    }

    /// The view was asked and has a reason of its own, which is not the one
    /// of a view that nobody asked.
    @Test func aPathThatEndsEarlySaysWhy() throws {
        let answers: [(ViewColumns, RoutineGap)] = [
            (ViewColumns(gap: .missingRight("SHOW VIEW")), .missingRight("SHOW VIEW")), (ViewColumns(gap: .locked), .locked),
            (ViewColumns(placed: [("x", .notKnown(.columnsNotResolved))]), .columnsNotResolved), (ViewColumns(), .notGiven),
        ]
        for (answer, gap) in answers {
            let path = try Self.path(["v": Self.view(from: "w"), "w": answer])
            #expect(path == ViewColumnPath(steps: [Self.step("w", "x")], gap: gap), "\(gap)")
        }
        #expect(try Self.path(["v": ViewColumns(gap: .locked)]) == nil)
        #expect(try Self.path(["v": Self.view(from: "orders")], "y") == nil)
    }

    /// Before the other view has answered, its column is named.
    @Test func eachAnswerMakesThePathLonger() {
        let kinds = [Self.table("v"): SchemaObjectKind.view, Self.table("w"): .view, Self.table("orders"): .table]
        var paths = ViewColumnPaths(of: Self.table("v"), Self.view(from: "w"), kinds: kinds)
        #expect(paths.next == Self.table("w"))
        #expect(paths.path(of: "x") == ViewColumnPath(steps: [Self.step("w", "x")], gap: .notReadYet))
        paths.add(Self.view(from: "orders", "total"))
        #expect(paths.next == nil && paths.columns == Self.view(from: "w"))
        #expect(paths.path(of: "x") == ViewColumnPath(steps: [Self.step("w", "x"), Self.step("orders", "total")]))
    }

    @Test func aPathHasTenStepsAtMostAndNoCircle() throws {
        var chain: [String: ViewColumns] = ["v": Self.view(from: "w1")]
        for place in 1...20 { chain["w\(place)"] = Self.view(from: "w\(place + 1)") }
        let long = try Self.follow(chain), path = long.paths.path(of: "x")
        #expect(long.asked.count == 10 && path?.steps.count == 10)
        #expect(path?.gap == .notReadYet && path?.steps.last == Self.step("w10", "x"))
        let circle = try Self.follow(["v": Self.view(from: "w"), "w": Self.view(from: "v")])
        #expect(circle.asked == ["v", "w"])
        #expect(circle.paths.path(of: "x") == ViewColumnPath(steps: [Self.step("w", "x")], gap: .notReadYet))
    }

    @Test func eachViewIsAskedOnce() throws {
        let found = try Self.follow([
            "v": ViewColumns(placed: [("a", .column(Self.step("w", "x"))), ("b", .column(Self.step("w", "x"))), ("c", .column(Self.step("u", "x")))]),
            "w": Self.view(from: "u"), "u": Self.view(from: "orders"),
        ])
        #expect(found.asked == ["v", "u", "w"])
        #expect(found.paths.path(of: "a") == ViewColumnPath(steps: ["w", "u", "orders"].map { Self.step($0, "x") }))
    }

    @Test func aReadingHasAnEnd() throws {
        let names = (1...60).map { "w\($0)" }
        var many = Dictionary(uniqueKeysWithValues: names.map { ($0, Self.view(from: "orders")) })
        many["v"] = ViewColumns(placed: names.map { ($0, .column(Self.step($0, "x"))) })
        let found = try Self.follow(many), ends = names.map { found.paths.path(of: $0)?.gap }
        #expect(found.asked.count == ViewColumnPaths.mostViews && ends.filter { $0 == .notReadYet }.count == 31)
    }

    /// It can be a view of a schema that was not listed. A foreign table is
    /// not listed either, and is known to be none.
    @Test func aSourceThatIsNotListedIsNotTakenForATable() throws {
        let found = try Self.follow(["v": Self.view(from: "far"), "far": ViewColumns()], unlisted: ["far"])
        #expect(found.asked == ["v"] && found.paths.path(of: "x")?.gap == .notReadYet)
        let foreign = ViewColumns(placed: [("x", .column(Self.step("far", "x")))], foreignTables: [Self.table("far")])
        #expect(try Self.path(["v": foreign]) == ViewColumnPath(steps: [Self.step("far", "x")]))
    }
}
