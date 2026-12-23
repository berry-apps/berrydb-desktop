import BerryDriverKit

/// Reads the rows of `EXPLAIN QUERY PLAN`.
///
/// SQLite documents the text of a step as made for people and free to change
/// (https://www.sqlite.org/eqp.html), so only the few forms that decide what
/// is read are taken apart. Every other known form groups steps, and a form
/// that is not known at all is marked as such: a plan holding one is never
/// said to read no table in full. The forms were compared with SQLite 3.54.0.
enum SQLitePlanReader {
    static func read(_ plan: RawPlan, names: PlanNames) -> PlanReading {
        guard plan.rows.count <= PlanReader.stepLimit else { return .unreadable(.tooLarge) }
        // libSQL can leave out the columns of an answer without rows.
        if plan.rows.isEmpty { return .noSteps }
        do throws(PlanReadFailure) {
            let rows = try rows(of: plan)
            var steps: [PlanStep] = []
            steps.reserveCapacity(rows.count)
            for (row, parent) in try treeOrder(of: rows) {
                var step = step(from: rows[row].detail, names: names)
                step.id = steps.count
                step.parent = parent
                step.depth = parent.map { steps[$0].depth + 1 } ?? 0
                steps.append(step)
            }
            settleDerivedNames(in: &steps, names: names)
            settleEarlyStops(in: &steps, names: names)
            settleRepetitions(in: &steps)
            let graph = PlanGraph(kind: .estimated, steps: steps)
            return .plan(graph, .make(of: graph, names: names))
        } catch {
            return .unreadable(error)
        }
    }

    // MARK: Tree

    private struct Row {
        var id: Int64
        var parent: Int64
        var detail: String
    }

    private static func rows(of plan: RawPlan) throws(PlanReadFailure) -> [Row] {
        let names = plan.columns.map { $0.name.lowercased() }
        func column(_ name: String) throws(PlanReadFailure) -> Int {
            guard let index = names.firstIndex(of: name) else { throw .missing(name) }
            return index
        }
        let idColumn = try column("id"), parentColumn = try column("parent"), detailColumn = try column("detail")
        var rows: [Row] = []
        for values in plan.rows {
            guard values.count == names.count, case .int(let id) = values[idColumn] else { throw .missing("id") }
            guard case .int(let parent) = values[parentColumn] else { throw .missing("parent") }
            guard case .text(let detail) = values[detailColumn] else { throw .missing("detail") }
            rows.append(Row(id: id, parent: parent, detail: detail))
        }
        return rows
    }

    /// The rows in the order of the tree, each with the position its parent
    /// has in that order.
    private static func treeOrder(of rows: [Row]) throws(PlanReadFailure) -> [(row: Int, parent: Int?)] {
        var known: Set<Int64> = []
        for row in rows where !known.insert(row.id).inserted || row.id == 0 { throw .brokenTree }
        var children: [Int64: [Int]] = [:]
        for (index, row) in rows.enumerated() {
            guard row.parent == 0 || known.contains(row.parent) else { throw .brokenTree }
            children[row.parent, default: []].append(index)
        }
        var order: [(row: Int, parent: Int?)] = []
        var waiting = (children[0] ?? []).reversed().map { (row: $0, parent: Int?.none) }
        while let next = waiting.popLast() {
            let position = order.count
            order.append(next)
            for child in (children[rows[next.row].id] ?? []).reversed() { waiting.append((child, position)) }
        }
        // Rows in a circle hang from no root and are never reached.
        guard order.count == rows.count else { throw .brokenTree }
        return order
    }

    // MARK: One step

    private static func step(from detail: String, names: PlanNames) -> PlanStep {
        var step = PlanStep(id: 0, parent: nil, depth: 0, operation: .unknown, nativeName: detail)
        if let rest = detail.dropping(prefix: "SCAN ") {
            read(rest, isSearch: false, into: &step, names: names)
        } else if let rest = detail.dropping(prefix: "SEARCH ") {
            read(rest, isSearch: true, into: &step, names: names)
        } else if let rest = detail.dropping(prefix: "BLOOM FILTER ON ") {
            // The filter is filled by a loop over the whole table (SQLite
            // 3.54.0 emits Rewind and Next on it).
            let name = String(rest).beforeCondition()
            step.operation = .filterBuild
            step.object = object(named: name.text, names: names)
        } else if let rest = detail.dropping(prefix: "USING ROWID SEARCH ON TABLE "),
                  let name = rest.dropping(suffix: " FOR IN-OPERATOR") {
            step.operation = .indexSeek
            step.object = object(named: String(name), names: names, index: .primaryKey)
        } else if detail.hasPrefix("USING INDEX "), detail.hasSuffix(" FOR IN-OPERATOR") {
            step.operation = .indexSeek
        } else if detail.hasPrefix("USE TEMP B-TREE FOR ") {
            step.operation = .sort
        } else if builtName(in: detail) != nil {
            step.operation = .subquery
        } else if isGroup(detail) {
            step.operation = .group
        }
        return step
    }

    private static let groups: Set<String> = [
        "LEFT", "RIGHT", "SETUP", "RECURSIVE STEP", "COMPOUND QUERY", "LEFT-MOST SUBQUERY", "UNION ALL",
        "MULTI-INDEX OR", "CREATE BLOOM FILTER", "UNION USING TEMP B-TREE", "INTERSECT USING TEMP B-TREE",
        "EXCEPT USING TEMP B-TREE",
    ]
    private static let groupPrefixes = [
        "MERGE (", "LIST SUBQUERY ", "REUSE LIST SUBQUERY ", "REUSE SUBQUERY ", "CORRELATED LIST SUBQUERY ", "SCALAR SUBQUERY ",
        "CORRELATED SCALAR SUBQUERY ", "INDEX ", "RIGHT-JOIN ",
    ]

    private static func isGroup(_ detail: String) -> Bool {
        groups.contains(detail) || groupPrefixes.contains { detail.hasPrefix($0) }
    }

    /// The name of the result that a step builds.
    private static func builtName(in detail: String) -> String? {
        (detail.dropping(prefix: "CO-ROUTINE ") ?? detail.dropping(prefix: "MATERIALIZE ")).map { $0.lowercased() }
    }

    /// Takes apart what follows SCAN or SEARCH: a name, then how it is read.
    /// Names can hold spaces, so a name of the statement or the database that
    /// is followed by a known form is looked for first.
    private static func read(_ text: Substring, isSearch: Bool, into step: inout PlanStep, names: PlanNames) {
        // The longest first, since one name can start another: `order` and
        // `order items`.
        var end = text.endIndex
        while true {
            let name = String(text[..<end])
            if names.isKnown(name), let access = Access(text[end...]) {
                apply(access, name: name, isSearch: isSearch, to: &step, names: names)
                return
            }
            guard let space = text[..<end].lastIndex(of: " ") else { break }
            end = space
        }
        if !isSearch, isConstant(text) {
            step.operation = .constant
            return
        }
        end = [" USING ", " VIRTUAL TABLE INDEX ", " LEFT-JOIN", " EXISTS"]
            .compactMap { text.firstRange(of: $0)?.lowerBound }.min() ?? text.endIndex
        guard let access = Access(text[end...]) else { return }
        apply(access, name: String(text[..<end]), isSearch: isSearch, to: &step, names: names)
    }

    /// `CONSTANT ROW`, `2 CONSTANT ROWS`, `3-ROW VALUES CLAUSE`.
    private static func isConstant(_ text: Substring) -> Bool {
        if text == "CONSTANT ROW" { return true }
        let form = text.drop { $0.isNumber }
        guard form.count < text.count else { return false }
        return form == " CONSTANT ROWS" || form == "-ROW VALUES CLAUSE"
    }

    private static func apply(
        _ access: Access, name: String, isSearch: Bool, to step: inout PlanStep, names: PlanNames
    ) {
        step.object = object(named: name, names: names, index: access.index)
        step.condition = access.condition
        step.mayStopEarly = access.stopsAtFirstMatch
        if access.isVirtual {
            step.operation = .virtualTable
        } else if access.index == .temporary {
            step.operation = .temporaryIndexSeek
        } else if isSearch {
            // `SELECT max(name)` prints SEARCH for a table it reads from
            // start to end when no index orders `name`.
            step.operation = access.condition == nil ? .searchWithoutCondition : .indexSeek
        } else if case .named = access.index {
            step.operation = .fullIndexScan
        } else {
            step.operation = .fullScan
        }
    }

    private static func object(named name: String, names: PlanNames, index: PlanIndex? = nil) -> PlanObject {
        // A subquery without an alias is numbered: `(subquery-2)`.
        if name.hasPrefix("("), name.hasSuffix(")") {
            return PlanObject(kind: .derived, name: name, planName: name, index: index)
        }
        switch names.meaning(of: name) {
        case .table(let table): return PlanObject(kind: .table, name: table, planName: name, index: index)
        case .derived: return PlanObject(kind: .derived, name: name, planName: name, index: index)
        case .unmatched: return PlanObject(kind: .unmatched, name: name, planName: name, index: index)
        }
    }

    /// How a step reads what it names.
    private struct Access {
        var index: PlanIndex?
        var condition: String?
        var isVirtual = false
        var stopsAtFirstMatch = false

        /// Nil for a form that is not known.
        init?(_ text: Substring) {
            if text.hasPrefix(" VIRTUAL TABLE INDEX ") {
                isVirtual = true
                return
            }
            var text = text
            while true {
                if let rest = text.dropping(suffix: " LEFT-JOIN") {
                    text = rest
                } else if let rest = text.dropping(suffix: " EXISTS") {
                    text = rest
                    stopsAtFirstMatch = true
                } else {
                    break
                }
            }
            // Behind the name when an index is used, at the end when not.
            if let rest = text.dropping(prefix: " EXISTS") {
                text = rest
                stopsAtFirstMatch = true
            }
            if text.isEmpty { return }
            guard let using = text.dropping(prefix: " USING ") else { return nil }
            let parts = String(using).beforeCondition()
            condition = parts.condition
            switch parts.text {
            case "INTEGER PRIMARY KEY", "PRIMARY KEY": index = .primaryKey
            case "AUTOMATIC COVERING INDEX", "AUTOMATIC PARTIAL COVERING INDEX": index = .temporary
            case let form:
                if let name = form.dropping(prefix: "COVERING INDEX ") {
                    index = .named(String(name), coversTheRead: true)
                } else if let name = form.dropping(prefix: "INDEX ") {
                    index = .named(String(name), coversTheRead: false)
                } else {
                    return nil
                }
            }
        }
    }

    // MARK: What the whole plan tells

    /// Keeps a step as the read of a built result only when the plan shows
    /// that result being built, since a name of the statement can also be the
    /// alias of a table: `WITH x AS (SELECT * FROM customers x) SELECT * FROM
    /// x` prints one `SCAN x`, which reads customers.
    private static func settleDerivedNames(in steps: inout [PlanStep], names: PlanNames) {
        var builds: [String: Int] = [:]
        /// The results being built around each step.
        var around: [[String]] = []
        var isRecursive: [Bool] = []
        for step in steps {
            let parent = step.parent
            var building = parent.map { around[$0] } ?? []
            if let name = builtName(in: step.nativeName) {
                builds[name, default: 0] += 1
                building.append(name)
            }
            around.append(building)
            isRecursive.append((parent.map { isRecursive[$0] } ?? false) || step.nativeName == "RECURSIVE STEP")
        }

        // A view can use the name of a built result inside, which shows as one
        // read more than the statement and the plan account for.
        var reads: [String: Int] = [:]
        for step in steps where step.object?.kind == .derived && step.operation != .filterBuild {
            reads[step.object?.planName.lowercased() ?? "", default: 0] += 1
        }
        for index in steps.indices {
            guard let object = steps[index].object, object.kind == .derived,
                  case .derived(let builtAs, let uses) = names.meaning(of: object.planName) else { continue }
            let name = object.planName.lowercased()
            let sources = builtAs.union([name])
            let built = sources.reduce(0) { $0 + (builds[$1] ?? 0) }
            let isInsideItself = !isRecursive[index] && around[index].contains { sources.contains($0) }
            let isReadTooOften = names.hidesNames && !isRecursive[index] && (reads[name] ?? 0) > min(uses, built)
            if built == 0 || isInsideItself || isReadTooOften {
                steps[index].object?.kind = .unmatched
            }
        }
    }

    private static func settleEarlyStops(in steps: inout [PlanStep], names: PlanNames) {
        // A view can hold a LIMIT as well.
        let anywhere = names.limitsRows || names.hidesNames
        // Rows are sorted once all of them are there, so whatever stands
        // beside the sort is read to the end. A subquery with a LIMIT of its
        // own is kept apart and stands below another step.
        let sorts: Set = ["USE TEMP B-TREE FOR ORDER BY", "USE TEMP B-TREE FOR GROUP BY"]
        let sorted = Set(steps.filter { sorts.contains($0.nativeName) }.map(\.parent))
        /// Whether each step is part of a subquery that gives one value, for
        /// which SQLite stops at the first row.
        var isScalar: [Bool] = []
        for index in steps.indices {
            let isInside = steps[index].parent.map { isScalar[$0] } ?? false
            isScalar.append(isInside || steps[index].nativeName.contains("SCALAR SUBQUERY "))
            guard steps[index].object != nil, !sorted.contains(steps[index].parent) else { continue }
            if anywhere || isScalar[index] { steps[index].mayStopEarly = true }
        }
    }

    /// Marks the full reads that start over.
    ///
    /// The loops of one query stand beside each other, the outermost first
    /// (https://www.sqlite.org/eqp.html), and a CORRELATED subquery depends on
    /// one of the loops beside it. Only when the outermost goes through a
    /// whole table does everything that depends on it run many times: a
    /// search by a key can find one row.
    private static func settleRepetitions(in steps: inout [PlanStep]) {
        var outermost: [Int?: Int] = [:]
        for step in steps where isLoop(step) && outermost[step.parent] == nil { outermost[step.parent] = step.id }
        /// Why the steps below each step start over.
        var below: [PlanRepetition?] = []
        for index in steps.indices {
            let step = steps[index]
            let around = step.parent.flatMap { below[$0] }
            var here = around
            if let first = outermost[step.parent].map({ steps[$0] }), first.id != index, isFullRead(first),
               !first.nativeName.contains(" EXISTS") {
                here = around == nil ? .forEachRow(of: first.object?.name ?? "") : .manyTimes
            }
            if isLoop(step) {
                if isFullRead(step) { steps[index].repetition = here }
                below.append(around)
            } else if step.nativeName.hasPrefix("CORRELATED ") {
                below.append(here)
            } else if runsOnce(step) {
                below.append(nil)
            } else {
                below.append(around)
            }
        }
    }

    private static func isLoop(_ step: PlanStep) -> Bool {
        ["SCAN ", "SEARCH "].contains { step.nativeName.hasPrefix($0) } || step.nativeName == "MULTI-INDEX OR"
    }

    /// Whether the step goes through a table or one of its indexes, and not
    /// through a result that was built before.
    private static func isFullRead(_ step: PlanStep) -> Bool {
        switch step.operation {
        case .fullScan, .fullIndexScan: step.object?.kind != .derived
        default: false
        }
    }

    /// Whether the result of the steps below is kept for all rows.
    private static func runsOnce(_ step: PlanStep) -> Bool {
        ["MATERIALIZE ", "SCALAR SUBQUERY ", "LIST SUBQUERY ", "REUSE ", "RIGHT-JOIN "]
            .contains { step.nativeName.hasPrefix($0) }
    }
}

extension StringProtocol where SubSequence == Substring {
    fileprivate func dropping(prefix: String) -> Substring? {
        hasPrefix(prefix) ? dropFirst(prefix.count) : nil
    }

    fileprivate func dropping(suffix: String) -> Substring? {
        hasSuffix(suffix) ? dropLast(suffix.count) : nil
    }
}

extension String {
    /// Splits `ix_city (city=?)`. The condition starts at the first ` (` and
    /// ends the text.
    fileprivate func beforeCondition() -> (text: String, condition: String?) {
        guard hasSuffix(")"), let open = firstRange(of: " (") else { return (self, nil) }
        return (String(self[..<open.lowerBound]), String(self[open.upperBound...].dropLast()))
    }
}
