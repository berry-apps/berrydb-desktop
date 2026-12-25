import BerryDriverKit
import Foundation

/// Reads what `EXPLAIN FORMAT=JSON` of MySQL and MariaDB answers.
///
/// There are two shapes, told apart by the document itself:
/// - The access paths, which MySQL gives from 9.5 on: a tree of steps, each
///   with the text of `FORMAT=TREE`
///   (https://dev.mysql.com/doc/refman/9.7/en/explain.html).
/// - The query blocks of earlier versions and of MariaDB: nested objects in
///   which only some names are a step
///   (https://dev.mysql.com/doc/refman/8.4/en/explain-output.html). MariaDB
///   calls its form not defined and free to grow, so a name that is not known
///   is passed through to the tables inside it.
///
/// Both also as a statement that ran is answered: MySQL's
/// `EXPLAIN ANALYZE FORMAT=JSON` with the access paths, and MariaDB's
/// `ANALYZE FORMAT=JSON` (https://mariadb.com/kb/en/analyze-format-json/).
///
/// Compared with MySQL 8.4.13, 9.7.4 and 26.10.0 and MariaDB 11.8.10 and
/// 13.1.2. No share of the cost is worked out: a step that groups through a
/// temporary table has no cost, sorting is often left out of it, and MariaDB
/// can count a sort that the plan does not do.
enum MySQLPlanReader {
    /// Whether the server says that it has no plan in this form, which MySQL
    /// does from 9.5 on for an UPDATE or DELETE of one table.
    static func holdsNoPlan(_ plan: RawPlan) -> Bool {
        plan.rows.first?.first?.displayString?.contains("<not executable by iterator executor>") == true
    }

    static func read(
        _ plan: RawPlan, statement: String, objects: [SchemaObject], schema: PlanSchema, driver: DriverID
    ) -> PlanReading {
        let names = PlanNames(statement: statement, objects: objects, schema: schema, driver: driver)
        var tree = MySQLPlanTree(names: names)
        tree.givesOrder = statement.range(of: #"\border\s+by\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        do throws(PlanReadFailure) {
            if plan.columns.count == 1 {
                try tree.read(OrderedJSON(plan))
            } else {
                try tree.read(plan)
            }
        } catch {
            return .unreadable(error)
        }
        if tree.steps.isEmpty { return .noSteps }
        tree.markWholeReads(of: statement, tables: schema.tables, driver: driver)
        let graph = tree.graph()
        let conditions = PlainSelect.conditionsForAnIndex(of: statement, driver: driver)
        var summary = PlanSummary.make(of: graph, names: names, tables: schema.tables, candidates: conditions)
        if graph.kind == .actual {
            summary.finding = .standsOut(PlanStandout.make(of: graph))
            summary.advice = nil
        }
        return .plan(graph, summary)
    }
}

private struct MySQLPlanTree {
    /// Where the next step belongs.
    private struct Place {
        var parent: Int?
        var role = PlanStepRole.child
        /// How often the step runs by the server's estimates; nil when that
        /// is not known.
        var runs: Double? = 1
        /// What the server told about the parts around the step that are no
        /// steps themselves.
        var attributes: [PlanAttribute] = []
        /// Whether its time is not part of the one of `parent`.
        var isApart = false

        /// For what is built once and then read.
        var forBuilding: Double? { runs == 1 ? 1 : nil }
    }

    private(set) var steps: [PlanStep] = []
    /// The subqueries whose time is not part of the step they stand below.
    private var apart: Set<Int> = []
    private var executionTime: Double?
    private var planningTime: Double?
    /// Whether the rows of a subquery can come from an earlier run of it.
    private var remembersSubqueries = false
    /// Whether a read that leaves out partitions says so. 26.10.0 names them
    /// with version 2.1 of the access paths and 9.7.4 does not with 2.0.
    private var showsPartitions = true
    private let names: PlanNames
    /// Whether the statement asks for an order somewhere.
    var givesOrder = false

    init(names: PlanNames) { self.names = names }

    mutating func read(_ json: OrderedJSON) throws(PlanReadFailure) {
        guard json.parts[0].kind == .object else { throw .notWellFormed }
        if let root = json.member("query_plan", of: 0) ?? json.member("operation", of: 0).map({ _ in 0 }) {
            let version = json.member("json_schema_version", of: 0).flatMap { Double(json.text(of: $0)) }
            showsPartitions = (version ?? 0) >= 2.1
            try readAccessPaths(from: root, of: json)
        } else {
            guard json.member("query_block", of: 0) != nil else { throw .missing("query_block") }
            try readQueryBlocks(of: json)
        }
    }

    /// The rows of `FORMAT=TRADITIONAL`, one for each table.
    mutating func read(_ plan: RawPlan) throws(PlanReadFailure) {
        guard plan.columns.contains(where: { $0.name == "select_type" }) else { throw .missing("select_type") }
        for (index, row) in plan.rows.enumerated() {
            try PlanReadFailure.checkCancellation()
            let attributes = zip(plan.columns, row).compactMap { column, value in
                value.displayString.map { PlanAttribute(name: column.name, values: [$0]) }
            }
            // The rows do not tell how often the server comes back to a table
            // after the first.
            try addTable(PlanStepValues(attributes), attributes, isBuilt: false, at: Place(runs: index == 0 ? 1 : nil))
        }
    }

    /// The steps with what was measured of the statement as a whole.
    ///
    /// MySQL gives each step the time of the steps below it as well, except
    /// for a subquery in the list of columns (observed on 8.4.13, 9.7.4 and
    /// 26.10.0). MariaDB gives the time of its tables alone, in which sorting
    /// and grouping are counted a second time or not at all, so nothing is
    /// shared out.
    func graph() -> PlanGraph {
        // MariaDB measures an INSERT of values as a whole.
        let ran = executionTime != nil || planningTime != nil || steps.contains { $0.measured != nil }
        guard ran else { return PlanGraph(kind: .estimated, steps: steps) }
        var graph = PlanGraph(kind: .actual, steps: steps, executionTime: executionTime)
        graph.planningTime = planningTime
        if executionTime == nil {
            graph.weights = PlanGraph.weigh(timesOf: steps, apart: apart)
            graph.executionTime = graph.weights.weights?.total
        }
        return graph
    }

    private mutating func add(
        _ operation: PlanOperation, _ native: String, at place: Place, object: PlanObject? = nil,
        estimate: PlanEstimate? = nil, measured: PlanMeasurement? = nil, attributes: [PlanAttribute]
    ) throws(PlanReadFailure) {
        guard steps.count < PlanReader.stepLimit else { throw .tooLarge }
        steps.append(PlanStep(
            id: steps.count, parent: place.parent, depth: place.parent.map { steps[$0].depth + 1 } ?? 0,
            operation: operation, nativeName: native, object: object,
            // Nothing in a plan tells that a read goes to the end, and only
            // the access paths show a LIMIT.
            mayStopEarly: true, role: place.role, estimate: estimate, measured: measured, attributes: attributes
        ))
    }

    // MARK: Access paths

    private mutating func readAccessPaths(from root: Int, of json: OrderedJSON) throws(PlanReadFailure) {
        var waiting = [(part: root, place: Place())]
        while let (part, place) = waiting.popLast() {
            try PlanReadFailure.checkCancellation()
            var attributes: [PlanAttribute] = [], below: [Int] = [], besides: [Int] = []
            for member in json.children(of: part) {
                switch json.parts[member].name {
                case "inputs": below += json.children(of: member)
                case "inputs_from_select_list": besides += json.children(of: member)
                // The whole statement, which stands beside the plan as well.
                case "query": break
                default: attributes.append(json.attribute(member))
                }
            }
            let values = PlanStepValues(attributes)
            guard let native = values["operation"] else { throw .missing("operation") }
            var operation = operation(ofPath: values, native)
            // Those of VALUES stand in the statement.
            if operation == .settled, let parent = place.parent, steps[parent].value("access_type")?.hasSuffix("_values") == true {
                operation = .constant
            }
            let estimate = values.number("estimated_rows").map {
                PlanEstimate(
                    rows: $0, cost: values.number("estimated_total_cost"),
                    startupCost: values.number("estimated_first_row_cost") ?? 0, runs: place.runs
                )
            }
            try add(
                operation, native, at: place, object: object(ofPath: values, operation), estimate: estimate,
                measured: Self.measurement(ofPath: values), attributes: attributes
            )
            let id = steps.count - 1
            if place.isApart { apart.insert(id) }
            for (index, input) in (below + besides).enumerated().reversed() {
                let isBuilt = values["access_type"] == "materialize"
                var next = Place(parent: id, runs: isBuilt ? place.forBuilding : place.runs, isApart: index >= below.count)
                // The first one gives the rows to start with, the others run
                // until no new rows come.
                if index > 0, values["recursive"] == "true" { next.runs = nil }
                if json.member("subquery", of: input) != nil {
                    next.role = .expression(name: "")
                    next.runs = nil
                } else if values["access_type"] == "join" {
                    next.role = index == 0 ? .outer : .inner
                    if index > 0, operation == .nestedLoop {
                        let rows = json.member("estimated_rows", of: below[0]).flatMap { Double(json.text(of: $0)) }
                        next.runs = place.runs.flatMap { runs in rows.map { runs * $0 } }
                    }
                }
                waiting.append((input, next))
            }
        }
        // Counted apart from the walk, so that a step in a place this reader
        // does not look at is noticed instead of missing without a word.
        guard json.parts.count(where: { $0.name == "operation" }) == steps.count else { throw .stepsLost }
    }

    /// The server gives averages of one run. A step that never ran has none.
    private static func measurement(ofPath values: PlanStepValues) -> PlanMeasurement? {
        guard let runs = values.number("actual_loops") else { return nil }
        return PlanMeasurement(
            rows: (values.number("actual_rows") ?? 0) * runs, runs: runs,
            time: runs > 0 ? values.number("actual_last_row_ms").map { $0 * runs } : 0
        )
    }

    private func operation(ofPath values: PlanStepValues, _ native: String) -> PlanOperation {
        switch values["access_type"] {
        case "table", "count_rows", "scan_new_records", "materialized_table_function": .fullScan
        case "index":
            switch values["index_access_type"] {
            // The skip scan jumps from value to value.
            case "index_scan", "index_skip_scan", "group_index_skip_scan": .fullIndexScan
            default: values["schema_name"] == nil ? .temporaryIndexSeek : .indexSeek
            }
        case "join": values["join_algorithm"] == "hash" ? .hashJoin : .nestedLoop
        case "filter", "stream", "index_merge", "rowid_union", "rowid_intersection", "weedout",
            "remove_duplicates_from_groups", "remove_duplicates_on_index", "invalidate_materialized_tables",
            "alternative_plans_for_in_subquery": .group
        case "sort": .sort
        case "aggregate", "temp_table_aggregate": .aggregate
        case "window": .window
        case "limit": .limit
        case "append": .append
        case "materialize" where native.hasPrefix("Union "): .append
        case "materialize" where ["Except ", "Intersect "].contains { native.hasPrefix($0) }: .aggregate
        case "materialize", "materialize_information_schema": .subquery
        case "constant_row": .constant
        case "rows_fetched_before_execution", "zero_rows", "zero_rows_aggregated": .settled
        // Not every step that writes has an access type.
        default: ["Insert ", "Replace ", "Update ", "Delete "].contains { native.hasPrefix($0) } ? .modify : .unknown
        }
    }

    private func object(ofPath values: PlanStepValues, _ operation: PlanOperation) -> PlanObject? {
        guard operation != .group, let table = values["table_name"] else { return nil }
        let planName = values["alias"] ?? table
        // Only a table of the database has a schema.
        guard let schema = values["schema_name"] else {
            return PlanObject(kind: .derived, name: planName, planName: planName, index: nil)
        }
        let index = values["index_name"].map {
            Self.index($0, isSearched: operation == .indexSeek, covers: values["covering"] == "true")
        }
        return PlanObject(kind: .table, schema: schema, name: table, planName: planName, index: index)
    }

    /// The primary key holds the rows themselves, so reading along it reads
    /// the table
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-index-types.html).
    private static func index(_ name: String, isSearched: Bool, covers: Bool) -> PlanIndex {
        let isPrimary = name == "PRIMARY"
        return isPrimary && isSearched ? .primaryKey : .named(name, coversTheRead: covers && !isPrimary)
    }

    // MARK: Query blocks

    private mutating func readQueryBlocks(of json: OrderedJSON) throws(PlanReadFailure) {
        if let block = json.member("query_block", of: 0) {
            func time(in part: Int?) -> Double? {
                part.flatMap { json.member("r_total_time_ms", of: $0) }.flatMap { Double(json.text(of: $0)) }
            }
            executionTime = time(in: block)
            planningTime = time(in: json.member("query_optimization", of: 0))
        }
        // Everything that holds no table is told about the part around it.
        let holdsSteps = Self.partsWithSteps(of: json)
        var waiting: [(part: Int, name: String, place: Place)] = [(0, "", Place())]
        while let (part, name, place) = waiting.popLast() {
            try PlanReadFailure.checkCancellation()
            var place = place, below: [(part: Int, name: String)] = []
            if json.parts[part].kind == .array {
                below = json.children(of: part).map { ($0, name) }
                if name == "nested_loop", below.count > 1 {
                    try addJoin(of: below.map(\.part), of: json, at: place)
                    let id = steps.count - 1
                    var runs = place.runs
                    var loops: [(part: Int, name: String, place: Place)] = []
                    for (index, loop) in below.enumerated() {
                        loops.append((loop.part, "", Place(parent: id, role: index == 0 ? .outer : .inner, runs: runs)))
                        // MariaDB states at each table how often it is read.
                        if Self.number("rows_examined_per_scan", ofTableIn: loop.part, of: json) == nil { continue }
                        let rows = Self.number("rows_produced_per_join", ofTableIn: loop.part, of: json)
                        runs = place.runs.flatMap { outer in rows.map { outer * $0 } }
                    }
                    waiting += loops.reversed()
                    continue
                }
            } else {
                var attributes = place.attributes
                for member in json.children(of: part) {
                    let memberName = json.parts[member].name ?? ""
                    if holdsSteps[member] {
                        below.append((member, memberName))
                    } else if memberName == "cost_info" {
                        attributes += json.children(of: member).map(json.attribute)
                    } else {
                        attributes.append(json.attribute(member))
                    }
                }
                place.attributes = attributes
                // The second part of a recursive query runs until no new rows
                // come.
                if name == "query_block", attributes.contains(where: { $0.name == "recursive" }) { place.runs = nil }
                if try addStep(name, attributes, below: below.map(\.name), at: place) {
                    place = Place(parent: steps.count - 1, runs: place.runs)
                }
                if name.hasPrefix("materializ") { place.runs = place.forBuilding }
                if name == "subquery_cache" || name == "expression_cache" { remembersSubqueries = true }
            }
            for (index, next) in below.enumerated().reversed() {
                var nextPlace = place
                if index > 0 { nextPlace.attributes = [] }
                if name == "query_specifications", index > 0, place.parent.map({ steps[$0].nativeName }) == "recursive_union" {
                    nextPlace.runs = nil
                }
                if next.name.hasSuffix("subqueries") {
                    nextPlace.role = .expression(name: "")
                    nextPlace.runs = nil
                } else if name == "block-nl-join" {
                    // Read once for each filling of the buffer.
                    nextPlace.runs = nil
                } else if name == "range-checked-for-each-record" {
                    nextPlace.attributes.append(PlanAttribute(name: name, values: ["true"]))
                }
                waiting.append((next.part, next.name, nextPlace))
            }
        }
    }

    /// By part, whether it is or holds a table, or a block that needs none.
    private static func partsWithSteps(of json: OrderedJSON) -> [Bool] {
        var holds = json.parts.map { part in
            part.kind == .object && part.name == "table" || part.name == "message"
        }
        // What is in a part comes after it.
        for part in json.parts.indices.reversed() where json.parts[part].kind == .object || json.parts[part].kind == .array {
            if !holds[part] { holds[part] = json.children(of: part).contains { holds[$0] } }
        }
        for part in json.parts.indices where json.parts[part].name == "message" { holds[part] = false }
        return holds
    }

    private static func number(_ name: String, ofTableIn part: Int, of json: OrderedJSON) -> Double? {
        let table = (part..<json.parts[part].next).first { json.parts[$0].name == "table" }
        guard let table else { return nil }
        let value = json.member(name, of: table)
            ?? json.member("cost_info", of: table).flatMap { json.member(name, of: $0) }
        return value.flatMap { Double(json.text(of: $0)) }
    }

    /// MySQL states at each table what the join costs up to there.
    private mutating func addJoin(of loops: [Int], of json: OrderedJSON, at place: Place) throws(PlanReadFailure) {
        let estimate = Self.number("rows_produced_per_join", ofTableIn: loops[loops.count - 1], of: json).map { rows in
            PlanEstimate(
                rows: rows, cost: Self.number("prefix_cost", ofTableIn: loops[loops.count - 1], of: json),
                startupCost: 0, runs: place.runs
            )
        }
        try add(.nestedLoop, "nested_loop", at: place, estimate: estimate, attributes: place.attributes)
    }

    /// False for a part that is no step.
    private mutating func addStep(
        _ name: String, _ attributes: [PlanAttribute], below: [String], at place: Place
    ) throws(PlanReadFailure) -> Bool {
        let values = PlanStepValues(attributes)
        let operation: PlanOperation
        switch name {
        case "table":
            return try addTable(values, attributes, isBuilt: below.contains { $0.hasPrefix("materializ") }, at: place)
        case "query_block":
            guard below.isEmpty, let message = values["message"] else { return false }
            try add(Self.operation(ofMessage: message), message, at: place, attributes: attributes)
            return true
        case "ordering_operation":
            guard values["using_filesort"] == "true" else { return false }
            operation = .sort
        case "filesort": operation = .sort
        case "grouping_operation": operation = .aggregate
        case "duplicates_removal", "duplicate_removal", "temporary_table": operation = .group
        case "windowing", "window_functions_computation": operation = .window
        case "union_result", "intersect_result", "except_result", "recursive_union": operation = .append
        case "materialized_from_subquery", "materialized", "materialization": operation = .subquery
        default: return false
        }
        try add(operation, name, at: place, measured: Self.measurement(ofSort: values, name), attributes: attributes)
        return true
    }

    /// The rows that MariaDB sorted. Its time overlaps with the one of the
    /// table that is read for it.
    private static func measurement(ofSort values: PlanStepValues, _ name: String) -> PlanMeasurement? {
        guard name == "filesort", values.number("r_loops") == 1, let rows = values.number("r_output_rows") else { return nil }
        return PlanMeasurement(rows: rows, runs: 1)
    }

    /// The rows are those of one run before the condition, as `rows` is, and
    /// the times those of all runs. A table that the server read while it
    /// planned has none.
    private static func measurement(ofTable values: PlanStepValues) -> PlanMeasurement? {
        guard let runs = values.number("r_loops") ?? values.number("r_rows").map({ _ in 1 }) else { return nil }
        guard let rows = values.number("r_rows") else { return nil }
        let time = values.number("r_table_time_ms").map { $0 + (values.number("r_other_time_ms") ?? 0) }
        return PlanMeasurement(rows: rows * runs, runs: runs, time: time)
    }

    /// A table of a query block, or a row of the table form, which gives some
    /// of the same things other names. False when there is nothing to show.
    @discardableResult
    private mutating func addTable(
        _ values: PlanStepValues, _ attributes: [PlanAttribute], isBuilt: Bool, at place: Place
    ) throws(PlanReadFailure) -> Bool {
        let extra = values["Extra"] ?? ""
        guard let name = values["table_name"] ?? values["table"] else {
            let message = values["message"] ?? extra
            // Emptying the table is no read that the server tells about.
            guard message != "Deleting all rows" else { return false }
            try add(Self.operation(ofMessage: message), message, at: place, attributes: attributes)
            return true
        }
        let access = values["access_type"] ?? values["type"]
        let writes = ["insert": "Insert", "replace": "Replace"].first { values[$0.key] == "true" }?.value
        guard let access, writes == nil else {
            try add(.modify, writes ?? "Insert", at: place, object: object(name, isBuilt: false), attributes: attributes)
            return true
        }
        var object = object(name, isBuilt: isBuilt)
        var operation = Self.operation(access)
        // An UPDATE goes through a table that no index helps with along its
        // primary key, which is the table itself.
        if access == "index", values["key"] == "PRIMARY", !givesOrder,
           values["update"] != nil || values["select_type"] == "UPDATE" { operation = .fullScan }
        // Which index is used, if any, is settled for each row.
        if values["range_checked_for_each_record"] != nil || values["range-checked-for-each-record"] != nil
            || extra.contains("Range checked for each record") { operation = .searchWithoutCondition }
        if object.kind == .derived {
            if operation == .indexSeek { operation = .temporaryIndexSeek }
        } else if let key = values["key"], access != "index_merge" {
            let covers = values["using_index"] == "true" || extra.components(separatedBy: "; ").contains("Using index")
            object.index = Self.index(key, isSearched: operation == .indexSeek, covers: covers)
        }
        let isFirst = place.role != .inner
        var runs = place.runs
        if let loops = values.number("loops"), runs != nil { runs = loops }
        // MariaDB before 11 leaves out how often, for a table further in too.
        if !isFirst, values["rows"] != nil, values["loops"] == nil { runs = nil }
        if values["using_join_buffer"] != nil { runs = nil }
        let estimate = (values.number("rows_examined_per_scan") ?? values.number("rows")).map { rows in
            PlanEstimate(
                // For a table further in, MySQL states what the join costs up to
                // there and MariaDB the cost of all runs.
                rows: rows, cost: isFirst ? values.number("prefix_cost") ?? values.number("cost") : nil,
                startupCost: 0, runs: runs
            )
        }
        try add(
            operation, access, at: place, object: object, estimate: estimate, measured: Self.measurement(ofTable: values),
            attributes: attributes
        )
        return true
    }

    /// What the server says in place of a table.
    private static func operation(ofMessage message: String) -> PlanOperation {
        message == "No tables used" ? .constant : .settled
    }

    /// The join types (https://dev.mysql.com/doc/refman/8.4/en/explain-output.html#explain-join-types).
    private static func operation(_ access: String) -> PlanOperation {
        switch access {
        case "ALL", "system", "hash_ALL": .fullScan
        case "index", "hash_index": .fullIndexScan
        case "const", "eq_ref", "ref", "ref_or_null", "range", "index_merge", "fulltext", "unique_subquery",
            "index_subquery", "hash_range": .indexSeek
        default: .unknown
        }
    }

    /// The query blocks name a table by its alias alone.
    private func object(_ name: String, isBuilt: Bool) -> PlanObject {
        if isBuilt || name.hasPrefix("<") { return PlanObject(kind: .derived, name: name, planName: name) }
        return switch names.meaning(of: name) {
        case .table(let table): PlanObject(kind: .table, name: table, planName: name)
        case .derived where !names.hidesNames: PlanObject(kind: .derived, name: name, planName: name)
        case .derived, .unmatched: PlanObject(kind: .unmatched, name: name, planName: name)
        }
    }

    // MARK: Whole reads

    /// Marks the reads that go through a whole table, as `SQLitePlanProof`
    /// does: for a statement of one table that nothing can end early, and a
    /// subquery in its list of columns that adds up the rows of another one.
    ///
    /// The query blocks of `SELECT * FROM t` and of the same with LIMIT are
    /// equal, so the statement has to tell. A table whose partitions are all
    /// left out is still shown as read, with one row.
    mutating func markWholeReads(of statement: String, tables: [String: PlanSchema.Table], driver: DriverID) {
        // Counted to the end, but perhaps in the partitions the statement or
        // a view names.
        let namesPartitions = !names.viewsRead.isEmpty || statement.range(of: "partition", options: .caseInsensitive) != nil
        for id in steps.indices where steps[id].value("access_type") == "count_rows" {
            steps[id].mayStopEarly = steps[id].value("partitions") != nil || namesPartitions
        }
        guard let select = PlainSelect(statement, driver: driver), select.isCertain(in: tables) else { return }
        let sources = select.sources + select.total.flatMap(\.sources), reads = steps.filter { $0.object != nil }
        guard select.sources.count == 1, sources.count <= 2, sources.count == select.total.count + 1,
              reads.map({ $0.object?.planName.lowercased() }) == sources.map(\.planName),
              !steps.contains(where: { [.limit, .settled, .unknown].contains($0.operation) }) else { return }
        func isWhole(_ step: PlanStep, for select: PlainSelect) -> Bool {
            guard [.fullScan, .fullIndexScan].contains(step.operation), step.object?.kind == .table,
                  (step.estimate?.rows ?? 0) > 1, step.value("partitions") == nil else { return false }
            // Partitions are left out by what is compared with a constant.
            return showsPartitions || select.conditions.allSatisfy { $0.other != nil }
        }
        if isWhole(reads[0], for: select) { steps[reads[0].id].mayStopEarly = false }
        guard reads.count == 2, isWhole(reads[1], for: select.total[0]), !remembersSubqueries,
              steps.contains(where: { $0.value("dependent") == "true" }) else { return }
        steps[reads[1].id].mayStopEarly = false
        steps[reads[1].id].repetition = .forEachRow(of: reads[0].object?.name ?? "")
    }
}
