/// How many documents and index keys a step looked at to give its rows.
public struct PlanExamined: Sendable, Equatable {
    /// Nil where the server does not count them for this step.
    public var documents: Double?
    public var keys: Double?

    public init(documents: Double? = nil, keys: Double? = nil) {
        self.documents = documents
        self.keys = keys
    }
}

extension PlanSummary {
    /// How a query of a document store finds its documents.
    public struct DocumentReads: Sendable, Equatable {
        /// The collections that are read without an index.
        public var whole: [String] = []
        /// Whether that can end before all of a collection was read.
        public var mayStopEarly = false
        /// An index that is gone through from start to end.
        public var wholeIndex: String?
        /// The other collections and their indexes, in the order of the plan.
        public var searched: [String] = []
        public var indexes: [String] = []
        /// The collections that `$lookup` and `$graphLookup` read in a way
        /// the server does not tell.
        public var unclear: [String] = []
        /// A stage this version of the app does not know. It may read as well.
        public var unknownStep: String?
        /// Nil for a query that was not measured.
        public var measured: Measured?

        public struct Measured: Sendable, Equatable {
            /// In milliseconds.
            public var time: Double?
            public var returned: Double?
            public var documents: Double
            public var keys: Double
        }

        init(_ graph: PlanGraph, returned: Double?) {
            for step in graph.steps {
                let name = step.object?.name
                switch step.operation {
                case .fullScan:
                    Self.add(name, to: &whole)
                    if step.mayStopEarly { mayStopEarly = true }
                case .indexSeek, .fullIndexScan:
                    Self.add(name, to: &searched)
                    guard case .named(let index, _)? = step.object?.index else { continue }
                    Self.add(index, to: &indexes)
                    if step.operation == .fullIndexScan, !step.mayStopEarly { wholeIndex = wholeIndex ?? index }
                case .nestedLoop: addLookup(step)
                case .unknown: unknownStep = unknownStep ?? step.nativeName
                default: break
                }
            }
            guard graph.kind == .actual else { return }
            var documents = 0.0, keys = 0.0
            for step in graph.steps {
                documents += step.examined?.documents ?? 0
                keys += step.examined?.keys ?? 0
            }
            measured = Measured(time: graph.executionTime, returned: returned, documents: documents, keys: keys)
        }

        /// A stage of a plan names its way. One of a pipeline tells how it read
        /// only once it was measured, and on a shard not even then (observed
        /// on 9.0.9).
        private mutating func addLookup(_ step: PlanStep) {
            guard let name = step.object?.name else { return }
            let used = step.attributes.first { $0.name == "indexesUsed" }?.values ?? step.value("indexName").map { [$0] } ?? []
            let scans = step.value("collectionScans").flatMap(Double.init) ?? 0
            let way = step.value("strategy")
            if scans > 0 || way == "HashJoin" || way == "NestedLoopJoin" {
                Self.add(name, to: &whole)
            } else if !used.isEmpty || way == "IndexedLoopJoin" {
                Self.add(name, to: &searched)
                for index in used { Self.add(index, to: &indexes) }
            } else if way == nil {
                Self.add(name, to: &unclear)
            }
        }

        private static func add(_ name: String?, to names: inout [String]) {
            if let name, !names.contains(name) { names.append(name) }
        }
    }
}
