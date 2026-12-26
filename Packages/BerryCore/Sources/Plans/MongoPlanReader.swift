import BerryDriverKit

/// Reads what `explain` of MongoDB answers for a find or an aggregation. Its
/// format is not stable from one version to another
/// (https://www.mongodb.com/docs/manual/reference/explain-results/), so a
/// stage is found by where it stands, and one with an unknown name is kept as
/// it is. Compared with the answers of 7.0.50 and 9.0.9, and of a sharded
/// cluster of 9.0.9.
enum MongoPlanReader {
    static func read(_ plan: RawPlan) -> PlanReading {
        do throws(PlanReadFailure) {
            let tree = try MongoPlanTree(OrderedJSON(plan))
            guard !tree.steps.isEmpty else { return .noSteps }
            let isMeasured = tree.steps.contains { $0.measured != nil }
            // The server takes the time of a stage only now and then. Where it
            // missed most of it, the times say nothing about the shares.
            let known: Double = tree.steps.filter { $0.parent == nil }.compactMap { $0.measured?.time }.max() ?? 0
            let isTimed = known >= (tree.executionTime ?? 0) / 2
            let weights: PlanWeighing = isTimed ? PlanGraph.weigh(timesOf: tree.steps) : .noNumbers
            let graph = PlanGraph(
                kind: isMeasured ? .actual : .estimated, steps: tree.steps, weights: weights, attributes: tree.attributes,
                executionTime: tree.executionTime
            )
            let reads = PlanSummary.DocumentReads(graph, returned: tree.returned)
            return .plan(graph, PlanSummary(finding: .readsDocuments(reads)))
        } catch {
            return .unreadable(error)
        }
    }
}

private struct MongoPlanTree {
    private(set) var steps: [PlanStep] = []
    private(set) var attributes: [PlanAttribute] = []
    /// Of the whole statement. Nil for an aggregation of several shards,
    /// which are only measured one by one.
    private(set) var executionTime: Double?
    private(set) var returned: Double?
    /// What the plan that begins a pipeline took.
    private var cursorTime: Double?
    private let json: OrderedJSON

    /// The attributes of the answer that say nothing about the plan.
    private static let ignored: Set<String> = [
        "ok", "$clusterTime", "operationTime", "serverInfo", "serverParameters", "command", "stages", "shards", "splitPipeline",
        "queryPlanner", "executionStats",
    ]

    init(_ json: OrderedJSON) throws(PlanReadFailure) {
        self.json = json
        guard json.parts[0].kind == .object else { throw .notWellFormed }
        try readPart(0, below: nil)
        if let planner = json.member("queryPlanner", of: 0) {
            attributes = told(by: planner, without: ["winningPlan", "rejectedPlans"])
        }
        attributes += told(by: 0, without: Self.ignored)
        if let stats = json.member("executionStats", of: 0) {
            executionTime = number("executionTimeMillis", of: stats)
            returned = number("nReturned", of: stats)
        } else if json.member("stages", of: 0) != nil, let root = steps.first?.measured {
            // The last stage has the time of those before it.
            executionTime = max(root.time ?? 0, cursorTime ?? 0)
            returned = root.rows
        }
    }

    private func told(by part: Int, without left: Set<String>) -> [PlanAttribute] {
        json.children(of: part).filter { !left.contains(json.parts[$0].name ?? "") }.map { attribute($0) }
    }

    // MARK: The parts of an answer

    /// What one server, or one shard, answered: a plan, a pipeline that begins
    /// with one, or the parts of other shards.
    private mutating func readPart(_ part: Int, below parent: Int?) throws(PlanReadFailure) {
        if let shards = json.member("shards", of: part), json.parts[shards].kind == .object {
            var parent = parent
            if let split = json.member("splitPipeline", of: part), let merger = json.member("mergerPart", of: split) {
                parent = try readPipeline(Array(json.children(of: merger)), below: parent) ?? parent
            }
            for shard in json.children(of: shards) {
                let id = try addShard(json.parts[shard].name ?? "", shard, below: parent)
                try readPart(shard, below: id)
            }
        } else if let stages = json.member("stages", of: part), json.parts[stages].kind == .array {
            _ = try readPipeline(Array(json.children(of: stages)), below: parent)
        } else {
            try readCursor(part, below: parent)
        }
    }

    /// The stages of a pipeline, the last one on top, since each takes its
    /// documents from the one before it. Returns the first one.
    private mutating func readPipeline(_ stages: [Int], below parent: Int?) throws(PlanReadFailure) -> Int? {
        var parent = parent, first: Int?
        for stage in stages.reversed() {
            guard let member = json.children(of: stage).first(where: { json.parts[$0].name?.hasPrefix("$") == true }),
                  let name = json.parts[member].name else { throw .missing("stages") }
            if name == "$cursor" {
                try readCursor(member, below: parent)
                continue
            }
            let id = try addStep(name, stage, below: parent)
            if name == "$facet" {
                // Each of its parts is a pipeline of its own.
                for part in json.children(of: member) where json.parts[part].kind == .array {
                    let branch = try addGroup(json.parts[part].name ?? "", as: PlanStep.branchAttribute, below: id)
                    _ = try readPipeline(Array(json.children(of: part)), below: branch)
                }
            } else if name == "$unionWith", let other = json.member("pipeline", of: member) {
                // The plan of the other collection, which the steps below have.
                let described = told(by: member, without: ["pipeline"])
                steps[id].attributes = described + steps[id].attributes.filter { $0.name != name }
                if json.parts[other].kind == .array {
                    _ = try readPipeline(Array(json.children(of: other)), below: id)
                } else {
                    try readPart(other, below: id)
                }
            }
            (parent, first) = (id, id)
        }
        return first
    }

    private mutating func readCursor(_ part: Int, below parent: Int?) throws(PlanReadFailure) {
        guard let planner = json.member("queryPlanner", of: part), let plan = json.member("winningPlan", of: planner) else {
            throw .missing("winningPlan")
        }
        let stats = json.member("executionStats", of: part)
        cursorTime = stats.flatMap { number("executionTimeMillis", of: $0) }
        let namespace = json.member("namespace", of: planner).map { json.text(of: $0) }
        try readStage(plan, measured: stats.flatMap { json.member("executionStages", of: $0) }, of: namespace, below: parent)
    }

    // MARK: Stages

    /// `measured` is the same stage after it ran, or what ran in its place.
    private mutating func readStage(
        _ stage: Int, measured: Int?, of namespace: String?, below parent: Int?
    ) throws(PlanReadFailure) {
        if let plan = json.member("queryPlan", of: stage) {
            let ran = measured.map { runs(below: $0) } ?? [:]
            return try readStage(plan, ran: ran, of: namespace, below: parent)
        }
        // With a time the stages say the same as without, and more.
        guard let shards = json.member("shards", of: stage), json.parts[shards].kind == .array else {
            return try readStage(measured ?? stage, ran: [:], of: namespace, below: parent)
        }
        let id = try addStep(text("stage", of: stage) ?? "", measured ?? stage, below: parent)
        let ran = measured.flatMap { json.member("shards", of: $0) }.map { Array(json.children(of: $0)) } ?? []
        for shard in json.children(of: shards) {
            let name = text("shardName", of: shard) ?? ""
            guard let plan = json.member("winningPlan", of: shard) else { throw .missing("winningPlan") }
            let stats = ran.first { text("shardName", of: $0) == name }
            let below = try addShard(name, stats ?? shard, below: id)
            try readStage(
                plan, measured: stats.flatMap { json.member("executionStages", of: $0) }, of: text("namespace", of: shard) ?? namespace,
                below: below
            )
        }
    }

    /// `ran` has what the server measured for the stages of a slot-based plan,
    /// by the number that both plans share.
    private mutating func readStage(
        _ root: Int, ran: [String: MongoRun], of namespace: String?, below parent: Int?
    ) throws(PlanReadFailure) {
        var waiting: [(part: Int, parent: Int?)] = [(root, parent)]
        while let (part, parent) = waiting.popLast() {
            guard let name = text("stage", of: part) else { throw .missing("stage") }
            try PlanReadFailure.checkCancellation()
            let id = try addStep(name, part, below: parent, run: text("planNodeId", of: part).flatMap { ran[$0] }, of: namespace)
            for member in json.children(of: part).reversed() where Self.holdsStages(json.parts[member].name) {
                let below = json.parts[member].kind == .array ? Array(json.children(of: member)) : [member]
                for stage in below.reversed() { waiting.append((stage, id)) }
            }
        }
    }

    /// `inputStage`, `inputStages`, `outerStage`, `thenStage` and the like.
    private static func holdsStages(_ name: String?) -> Bool {
        name.map { $0.hasSuffix("Stage") || $0.hasSuffix("Stages") } ?? false
    }

    /// Several stages of a slot-based plan do the work of one stage. The first
    /// one of them gives what the stage returns, and has the time of all.
    private func runs(below root: Int) -> [String: MongoRun] {
        var runs: [String: MongoRun] = [:]
        var waiting = [root]
        while let part = waiting.popLast() {
            if let id = text("planNodeId", of: part) {
                var run = runs[id] ?? MongoRun(rows: number("nReturned", of: part), time: time(of: part))
                run.keys = sum(run.keys, number("keysExamined", of: part))
                if ["scan", "fetch", "seek"].contains(text("stage", of: part)) {
                    run.documents = sum(run.documents, number("numReads", of: part))
                }
                if text("usedDisk", of: part) == "true" { run.usedDisk = true }
                runs[id] = run
            }
            for member in json.children(of: part) where Self.holdsStages(json.parts[member].name) {
                waiting += json.parts[member].kind == .array ? Array(json.children(of: member)) : [member]
            }
        }
        return runs
    }

    private func sum(_ first: Double?, _ second: Double?) -> Double? {
        first == nil && second == nil ? nil : (first ?? 0) + (second ?? 0)
    }

    private func text(_ name: String, of part: Int) -> String? { json.member(name, of: part).map { json.text(of: plain($0)) } }

    private func attribute(_ part: Int) -> PlanAttribute {
        PlanAttribute(name: json.parts[part].name ?? "", values: json.attribute(plain(part)).values)
    }

    /// Extended JSON writes a small number of 64 bits as an object with its
    /// type
    /// (https://www.mongodb.com/docs/manual/reference/mongodb-extended-json/).
    private func plain(_ part: Int) -> Int { json.member("$numberLong", of: part) ?? part }

    private func number(_ name: String, of part: Int) -> Double? {
        text(name, of: part).flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    private func time(of part: Int) -> Double? {
        number("executionTimeMillisEstimate", of: part) ?? number("executionTimeMillis", of: part)
    }

    // MARK: Steps

    /// A shard is not a stage. Its name is shown above what it does.
    private mutating func addShard(_ name: String, _ part: Int, below parent: Int?) throws(PlanReadFailure) -> Int {
        let stats = json.member("executionStats", of: part) ?? part
        let id = try addGroup(name, as: PlanStep.shardAttribute, below: parent)
        if let rows = number("nReturned", of: stats) {
            steps[id].measured = PlanMeasurement(rows: rows, runs: 1, time: time(of: stats))
            steps[id].examined = PlanExamined()
        }
        return id
    }

    /// What is no stage and holds some, under the name the server gives it.
    private mutating func addGroup(_ name: String, as attribute: String, below parent: Int?) throws(PlanReadFailure) -> Int {
        try append(PlanStep(
            id: steps.count, parent: parent, depth: depth(below: parent), operation: .group, nativeName: name,
            attributes: [PlanAttribute(name: attribute, values: [name])]
        ))
    }

    private mutating func addStep(
        _ name: String, _ part: Int, below parent: Int?, run: MongoRun? = nil, of namespace: String? = nil
    ) throws(PlanReadFailure) -> Int {
        var step = PlanStep(
            id: steps.count, parent: parent, depth: depth(below: parent), operation: MongoStage.operation(name), nativeName: name,
            attributes: json.children(of: part).filter { member in
                let name = json.parts[member].name
                return !Self.holdsStages(name) && name != "shards"
            }.map { attribute($0) }
        )
        let run = run ?? MongoRun(
            rows: number("nReturned", of: part), time: time(of: part),
            documents: number("docsExamined", of: part) ?? number("totalDocsExamined", of: part),
            keys: number("keysExamined", of: part) ?? number("totalKeysExamined", of: part)
        )
        if let rows = run.rows {
            step.measured = PlanMeasurement(rows: rows, runs: 1, time: run.time)
            // The stage that puts the shards together has their sums.
            let isSum = json.member("shards", of: part) != nil
            step.examined = isSum ? PlanExamined() : PlanExamined(documents: run.documents, keys: run.keys)
            if run.usedDisk { step.attributes.append(PlanAttribute(name: "usedDisk", values: ["true"])) }
        }
        describe(&step, part, namespace)
        return try append(step)
    }

    private func depth(below parent: Int?) -> Int { parent.map { steps[$0].depth + 1 } ?? 0 }

    private mutating func append(_ step: PlanStep) throws(PlanReadFailure) -> Int {
        guard steps.count < PlanReader.stepLimit else { throw .tooLarge }
        steps.append(step)
        return step.id
    }

    private func describe(_ step: inout PlanStep, _ part: Int, _ namespace: String?) {
        // 9.0.9 names the collection in most stages, 7.0.50 only once.
        let collection = (text("nss", of: part) ?? namespace).map { Self.collection(in: $0) }
        let index = text("indexName", of: part) ?? (step.nativeName == "IDHACK" ? "_id_" : nil)
        switch step.operation {
        case .fullScan, .notedRows:
            step.object = collection.map { PlanObject(kind: .table, name: $0, planName: $0) }
        case .indexSeek:
            step.object = collection.map { name in
                // Only the stage that fetches the documents reads them.
                PlanObject(kind: .table, name: name, planName: name, index: index.map { .named($0, coversTheRead: false) })
            }
            if goesThroughIndex(part) { step.operation = .fullIndexScan }
        case .nestedLoop:
            let stated = json.member(step.nativeName, of: part).flatMap { text("from", of: $0) }
            let other = stated ?? text("foreignCollection", of: part).map { Self.collection(in: $0) }
            step.object = other.map { PlanObject(kind: .table, name: $0, planName: $0) }
        case .append:
            let other = json.member(step.nativeName, of: part).flatMap { text("coll", of: $0) }
            step.object = other.map { PlanObject(kind: .table, name: $0, planName: $0) }
        default: break
        }
        step.mayStopEarly = endsEarly(step)
    }

    /// `namespace` begins with the database, whose name has no dot.
    private static func collection(in namespace: String) -> String {
        let parts = namespace.split(separator: ".", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : namespace
    }

    private static let everyValue: Set<String> = ["[MinKey, MaxKey]", "[MaxKey, MinKey]"]

    /// Whether the bounds of every field hold all of its values.
    private func goesThroughIndex(_ part: Int) -> Bool {
        guard let bounds = json.member("indexBounds", of: part), json.parts[bounds].kind == .object else { return false }
        let ranges: [[String]] = json.children(of: bounds).map { json.attribute($0).values }
        return !ranges.isEmpty && ranges.allSatisfy { range in range.count == 1 && Self.everyValue.contains(range[0]) }
    }

    /// Whether a stage above takes only the first documents, and none between
    /// needs all of them first.
    private func endsEarly(_ step: PlanStep) -> Bool {
        var above = step.parent
        while let id = above {
            switch steps[id].operation {
            case .limit: return true
            case .sort, .aggregate, .window: return false
            default: above = steps[id].parent
            }
        }
        return false
    }
}

private struct MongoRun {
    var rows: Double?
    /// In milliseconds, with the stages below.
    var time: Double?
    var documents: Double?
    var keys: Double?
    var usedDisk = false
}

/// The stages of `explain` and of a pipeline that are known. The names of the
/// former are in `stage_types.cpp` of the server
/// (https://github.com/mongodb/mongo/blob/master/src/mongo/db/query/stage_types.cpp).
private enum MongoStage {
    static func operation(_ name: String) -> PlanOperation {
        switch name {
        case "COLLSCAN": .fullScan
        case "IXSCAN", "IDHACK", "EXPRESS_IXSCAN", "EXPRESS_CLUSTERED_IXSCAN", "CLUSTERED_IXSCAN", "DISTINCT_SCAN", "COUNT_SCAN",
            "GEO_NEAR_2D", "GEO_NEAR_2DSPHERE":
            .indexSeek
        case "FETCH": .notedRows
        case "SORT", "SORT_MERGE", "$sort": .sort
        case "GROUP", "COUNT", "$group", "$groupByDistinctScan", "$bucketAuto": .aggregate
        case "LIMIT", "$limit": .limit
        case "WINDOW", "$setWindowFields", "$_internalSetWindowFields": .window
        case "EQ_LOOKUP", "EQ_LOOKUP_UNWIND", "$lookup", "$graphLookup": .nestedLoop
        case "SHARD_MERGE", "SHARD_MERGE_SORT", "SINGLE_SHARD", "$mergeCursors": .gather
        case "EOF", "RECORD_STORE_FAST_COUNT": .settled
        case "$out", "$merge": .modify
        case "$unionWith": .append
        case "OR", "AND_HASH", "AND_SORTED", "SUBPLAN", "CACHED_PLAN", "MULTI_PLAN", "SHARDING_FILTER", "SKIP", "$skip", "$match", "MATCH",
            "PROJECTION_SIMPLE", "PROJECTION_DEFAULT", "PROJECTION_COVERED", "SORT_KEY_GENERATOR", "$project", "$addFields", "$set",
            "$unset", "$replaceRoot", "$unwind", "UNWIND", "UNPACK_TS_BUCKET", "$_internalUnpackBucket", "$facet", "TEXT_MATCH", "TEXT_OR",
            "$internalFacetTeeConsumer":
            .group
        default: .unknown
        }
    }
}

extension PlanStep {
    static let shardAttribute = "shardName"
    static let branchAttribute = "$facet"

    /// The shard that did the steps below.
    public var shardName: String? { attributes.first?.name == Self.shardAttribute ? nativeName : nil }
    /// The list of a `$facet` that the steps below make.
    public var facetName: String? { nativeName != "$facet" && attributes.first?.name == Self.branchAttribute ? nativeName : nil }
}
