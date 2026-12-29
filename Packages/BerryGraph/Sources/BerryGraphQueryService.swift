import BerryDriverKit
import BerryStore
import Foundation

/// Headless, metadata-only queries over a persisted schema graph.
///
/// The service deliberately contains no UI or AI concerns. Each graph
/// operation loads one table-level graph and delegates traversal to
/// `SchemaGraph`; a schema listing reads only the page it returns.
public struct BerryGraphQueryService: Sendable {
    /// Edge kinds that count as a dependency for neighbors, paths, blast
    /// radius, cycles and centrality; workload edges such as `.reads` are
    /// deliberately excluded so query traffic never reads as schema coupling.
    public static let dependencyKinds: Set<EdgeKind> = [.references, .derivesFrom]
    /// Entries `topCentrality` returns when the caller gives no limit.
    public static let defaultCentralityLimit = 10
    /// Cap on names listed in a `nodeNotFound` error, so a large schema
    /// cannot turn one failed lookup into an unbounded message.
    public static let maximumDiagnosticNames = 50

    /// How a node reference that matches more than one node is resolved.
    public enum ResolutionPolicy: Sendable {
        /// Reject an unqualified reference when more than one node matches.
        case strict
        /// Preserve the original AI tool behavior by selecting the matching
        /// table/view with the lexicographically smallest stable id.
        case legacyFirstStableID
    }

    private let loadGraph: @Sendable (UUID) throws -> SchemaGraph
    /// Per-table statistics, the source of every index counter: the
    /// table-level graph has no index nodes to carry them. `stats` reads the
    /// rows of the tables a summary keeps; `objectStats` reads one by its key.
    private let stats: @Sendable (UUID, [(database: String?, name: String)]) throws -> [SchemaStatsValues]
    private let objectStats: @Sendable (UUID, String?, String) throws -> SchemaStatsRecord?
    /// Serves `schema(...)`; nil for a service built from closures, which
    /// answers graph operations only.
    private let reader: GraphReader?

    /// Reads everything from `reader`; never opens a database connection.
    public init(reader: GraphReader) {
        self.init(reader: reader, tableGraph: { try reader.tableGraph(profileID: $0) })
    }

    /// Reads listings and statistics from `reader` and takes the table-level
    /// graph every graph operation traverses from `tableGraph`, such as a
    /// cache of `reader.tableGraph(profileID:)`.
    public init(reader: GraphReader, tableGraph: @escaping @Sendable (UUID) throws -> SchemaGraph) {
        self.loadGraph = tableGraph
        self.stats = { try reader.stats(profileID: $0, objects: $1) }
        self.objectStats = { try reader.stats(profileID: $0, database: $1, name: $2) }
        self.reader = reader
    }

    /// Injectable graph source for adapters and deterministic tests. Every
    /// graph operation invokes this closure exactly once. The service has no
    /// schema listing and no index statistics, and its table statistics are
    /// the counters the graph's nodes carry.
    public init(loadGraph: @escaping @Sendable (UUID) throws -> SchemaGraph) {
        self.loadGraph = loadGraph
        self.stats = { _, _ in [] }
        self.objectStats = { _, _, _ in nil }
        self.reader = nil
    }

    /// Expected failures of a graph query. Messages name schema objects
    /// only, never data, and `nodeNotFound` lists at most
    /// `maximumDiagnosticNames` names.
    public enum QueryError: Error, Equatable, Sendable, LocalizedError {
        case noSnapshot
        case nodeNotFound(name: String, available: [String])
        case ambiguousNode(name: String, matches: [String])

        public var errorDescription: String? {
            switch self {
            case .noSnapshot:
                return "No schema graph has been harvested yet for this connection."
            case let .nodeNotFound(name, available):
                return "Node '\(name)' not found. Available: \(available.joined(separator: ", "))"
            case let .ambiguousNode(name, matches):
                return "Node '\(name)' is ambiguous. Use one of: \(matches.joined(separator: ", "))"
            }
        }
    }

    /// A table or view with what tells it from another of the same name.
    public struct ObjectName: Equatable, Sendable, Codable {
        public let name: String
        public let database: String?
        public let kind: NodeKind

        init(_ node: GraphNode) {
            name = node.name
            database = node.database
            kind = node.kind
        }
    }

    /// Direct dependencies of one node in both directions, by name, sorted.
    /// Each table or view is named once, whatever number of keys lead to it;
    /// two of the same name in two schemas are two entries, and the `Objects`
    /// lists, in the same order, tell them apart.
    public struct Neighbors: Equatable, Sendable, Codable {
        public let node: String
        public let dependsOn: [String]
        public let dependedOnBy: [String]
        public let dependsOnObjects: [ObjectName]
        public let dependedOnByObjects: [ObjectName]
        /// False when `node` is a view and it is not known what it reads.
        public let dependsOnKnown: Bool
        /// Views for which it is not known what they read, any of which may
        /// read `node`.
        public let viewsNotKnown: Int

        init(node: String, dependsOn: [GraphNode], dependedOnBy: [GraphNode], dependsOnKnown: Bool, viewsNotKnown: Int) {
            self.node = node
            self.dependsOn = dependsOn.map(\.name)
            self.dependedOnBy = dependedOnBy.map(\.name)
            dependsOnObjects = dependsOn.map(ObjectName.init)
            dependedOnByObjects = dependedOnBy.map(ObjectName.init)
            self.dependsOnKnown = dependsOnKnown
            self.viewsNotKnown = viewsNotKnown
        }

        /// This result with at most `limit` entries in each list.
        public func capped(at limit: Int) -> Neighbors { Neighbors(self, limit: limit) }

        private init(_ full: Neighbors, limit: Int) {
            node = full.node
            dependsOn = Array(full.dependsOn.prefix(limit))
            dependedOnBy = Array(full.dependedOnBy.prefix(limit))
            dependsOnObjects = Array(full.dependsOnObjects.prefix(limit))
            dependedOnByObjects = Array(full.dependedOnByObjects.prefix(limit))
            dependsOnKnown = full.dependsOnKnown
            viewsNotKnown = full.viewsNotKnown
        }
    }

    /// The shortest dependency chain from one node to another; `path` is
    /// in traversal order and empty when `reachable` is false.
    public struct Path: Equatable, Sendable, Codable {
        public let from: String
        public let to: String
        public let reachable: Bool
        public let path: [String]
    }

    /// Every node that transitively depends on one node, by name, sorted.
    public struct BlastRadius: Equatable, Sendable, Codable {
        public let node: String
        public let impacted: [String]
        public let count: Int
        /// The entries of `impacted` in the same order.
        public let impactedObjects: [ObjectName]
        /// Views for which it is not known what they read. Any of them may
        /// be impacted too.
        public let viewsNotKnown: Int

        init(node: String, impacted: [GraphNode], viewsNotKnown: Int) {
            self.node = node
            self.impacted = impacted.map(\.name)
            count = impacted.count
            impactedObjects = impacted.map(ObjectName.init)
            self.viewsNotKnown = viewsNotKnown
        }

        /// This result with at most `limit` entries in each list, and the
        /// full `count`.
        public func capped(at limit: Int) -> BlastRadius { BlastRadius(self, limit: limit) }

        private init(_ full: BlastRadius, limit: Int) {
            node = full.node
            impacted = Array(full.impacted.prefix(limit))
            count = full.count
            impactedObjects = Array(full.impactedObjects.prefix(limit))
            viewsNotKnown = full.viewsNotKnown
        }
    }

    /// Dependency cycles as components of node names, in a deterministic
    /// order.
    public struct CircularDependencies: Equatable, Sendable {
        public let components: [[String]]
        public var hasCycles: Bool { !components.isEmpty }

        /// Creates a result from components in their final order.
        public init(components: [[String]]) {
            self.components = components
        }
    }

    /// One node and how many dependency edges point at it: one for each
    /// foreign key and one for each view that reads it.
    public struct CentralityEntry: Equatable, Sendable, Codable {
        public let node: String
        public let inDegree: Int
        public var database: String?
        public var kind: NodeKind?
    }

    /// Harvested statistics of one table or index, limited to the
    /// statistic keys (`rows`, `size_bytes`, `size_read_at`, `seq_scan`,
    /// `idx_scan`, `unused`) so other node attributes are never surfaced.
    public struct NodeStatistics: Equatable, Sendable, Codable {
        public let name: String
        public let fields: [String: String]
    }

    /// Statistics of one table and of each of its indexes. An index has
    /// `idx_scan` where the server counts scans, `scans` with words for a number
    /// that needs them, and `unused` where the finding about unused indexes
    /// would say the same.
    public struct TableStatistics: Equatable, Sendable, Codable {
        public let table: String
        public let fields: [String: String]
        public let indexes: [NodeStatistics]
        /// What is to be known about an index without scans. Nil when there is
        /// none.
        public let indexNote: String?
    }

    /// An index that its server counted no scan of and that nothing else is
    /// known to need.
    public struct IndexWithoutScans: Equatable, Sendable, Codable {
        public let database: String?
        public let table: String
        public let name: String
        /// Since when, in the words of the finding.
        public let scans: String
        /// True where the finding calls it unused, and nil otherwise.
        public let unused: Bool?
    }

    /// Statistics of every table, and the indexes without scans.
    public struct StatisticsSummary: Equatable, Sendable, Codable {
        public let tables: [NodeStatistics]
        /// The names alone of those of `indexesWithoutScans` that are `unused`.
        /// Two tables can have an index of one name.
        public let unusedIndexes: [String]
        /// Those watched longest first, and no more than 100. `indexNote` says
        /// how many others have no scan.
        public let indexesWithoutScans: [IndexWithoutScans]
        /// What is to be known about them. Nil when there is none.
        public let indexNote: String?

        /// Creates a summary from already-ordered tables and indexes.
        public init(
            tables: [NodeStatistics], unusedIndexes: [String], indexesWithoutScans: [IndexWithoutScans] = [], indexNote: String? = nil
        ) {
            self.tables = tables
            self.unusedIndexes = unusedIndexes
            self.indexesWithoutScans = indexesWithoutScans
            self.indexNote = indexNote
        }
    }

    /// Level of detail requested from `schema(...)`.
    public enum SchemaDetail: String, Sendable, Codable {
        /// Object name and kind only — no columns, indexes, or foreign keys.
        case overview
        /// Full column, index, and foreign key detail per object.
        case full
    }

    /// One table or view surfaced by `schema(...)`. Under `.overview` detail,
    /// `columns`, `indexes`, and `foreignKeys` are always empty. They are
    /// empty too while `detailPending` is true: the object is listed but its
    /// columns have not been read yet.
    public struct SchemaObject: Equatable, Sendable, Codable {
        /// One column of the object.
        public struct Column: Equatable, Sendable, Codable {
            public let name: String
            public let type: String
            public let nullable: Bool
            public let primaryKey: Bool
            /// The default as the server gives it, without a password in it:
            /// `TableRules.keptBack` where the name of the column says that
            /// it holds a secret and there can be one. Nil also for a listing
            /// without the rules.
            public var defaultValue: String?

            public init(name: String, type: String, nullable: Bool, primaryKey: Bool, defaultValue: String? = nil) {
                self.defaultValue = defaultValue
                self.name = name
                self.type = type
                self.nullable = nullable
                self.primaryKey = primaryKey
            }
        }

        /// One index on the object. `columns` preserves harvest order (the
        /// key order for a composite index), not alphabetical order.
        public struct Index: Equatable, Sendable, Codable {
            public let name: String
            public let columns: [String]
            public let unique: Bool

            public init(name: String, columns: [String], unique: Bool) {
                self.name = name
                self.columns = columns
                self.unique = unique
            }
        }

        /// One outgoing foreign key column of the object. `referencedDatabase`
        /// is the parent table's database, which can differ from the child's
        /// for a cross-database reference. Columns with the same `key`
        /// number form one foreign key, in the order of `position`.
        public struct ForeignKey: Equatable, Sendable, Codable {
            public let column: String
            public let referencedDatabase: String?
            public let referencedTable: String
            public let referencedColumn: String
            public let key: Int
            public let position: Int

            public init(
                column: String, referencedDatabase: String? = nil,
                referencedTable: String, referencedColumn: String, key: Int = 0, position: Int = 0
            ) {
                self.key = key
                self.position = position
                self.column = column
                self.referencedDatabase = referencedDatabase
                self.referencedTable = referencedTable
                self.referencedColumn = referencedColumn
            }
        }

        public let name: String
        public let database: String?
        public let kind: NodeKind
        public var columns: [Column]
        public let indexes: [Index]
        public let foreignKeys: [ForeignKey]
        public let detailPending: Bool
        /// Constraints, how the indexes are built and what the foreign keys
        /// do, in the server's own words.
        public var rules: TableRules?
        /// Whether `rules` has not been read yet; nil for a listing that does
        /// not have them.
        public let rulesPending: Bool?

        public init(
            name: String, database: String?, kind: NodeKind,
            columns: [Column] = [], indexes: [Index] = [], foreignKeys: [ForeignKey] = [], detailPending: Bool = false,
            rules: TableRules? = nil, rulesPending: Bool? = nil
        ) {
            self.name = name
            self.database = database
            self.kind = kind
            self.columns = columns
            self.indexes = indexes
            self.foreignKeys = foreignKeys
            self.detailPending = detailPending
            self.rules = rules
            self.rulesPending = rulesPending
        }
    }

    /// Result of `schema(...)`: one page of objects, how many objects match
    /// in all (`total`) and after this page (`omittedCount`), the offset of
    /// the next page (nil on the last one), when the schema last changed
    /// (`harvestedAt`) and was last checked, and whether that check is stale.
    ///
    /// Encodes `nextOffset` and `checkedAt` as null when they are nil, so a
    /// client paging by `nextOffset` reads an explicit end rather than a
    /// missing key; `harvestedAt` is left out when nil.
    public struct SchemaListing: Equatable, Sendable, Codable {
        public var objects: [SchemaObject]
        public let omittedCount: Int
        public let harvestedAt: Date?
        public let total: Int
        public let nextOffset: Int?
        public let checkedAt: Date?
        public let stale: Bool

        /// `total` defaults to the objects plus the omitted ones, which is
        /// the total of a first page; a listing with no `checkedAt` is stale.
        public init(
            objects: [SchemaObject], omittedCount: Int, harvestedAt: Date?,
            total: Int? = nil, nextOffset: Int? = nil, checkedAt: Date? = nil, stale: Bool = true
        ) {
            self.objects = objects
            self.omittedCount = omittedCount
            self.harvestedAt = harvestedAt
            self.total = total ?? objects.count + omittedCount
            self.nextOffset = nextOffset
            self.checkedAt = checkedAt
            self.stale = stale
        }

        private enum CodingKeys: String, CodingKey {
            case objects, omittedCount, harvestedAt, total, nextOffset, checkedAt, stale
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(objects, forKey: .objects)
            try container.encode(omittedCount, forKey: .omittedCount)
            try container.encodeIfPresent(harvestedAt, forKey: .harvestedAt)
            try container.encode(total, forKey: .total)
            try container.encode(nextOffset, forKey: .nextOffset)
            try container.encode(checkedAt, forKey: .checkedAt)
            try container.encode(stale, forKey: .stale)
        }
    }

    /// Validates the persisted-snapshot precondition without exposing the
    /// mutable graph representation to transport adapters.
    public func validateSnapshot(profileID: UUID) throws {
        _ = try loadedGraph(profileID: profileID)
    }

    /// Direct dependencies of the node `name` resolves to, under
    /// `resolution`, from the persisted graph of `profileID`.
    public func neighbors(
        profileID: UUID, node name: String, resolution: ResolutionPolicy = .strict
    ) throws -> Neighbors {
        let graph = try loadedGraph(profileID: profileID)
        let node = try resolve(name, in: graph, policy: resolution)
        return Neighbors(
            node: node.name,
            dependsOn: graph.dependencies(of: node.id, direction: .outgoing),
            dependedOnBy: graph.dependencies(of: node.id, direction: .incoming),
            dependsOnKnown: !graph.viewsWithUnknownSources.contains(node.id),
            viewsNotKnown: graph.viewsWithUnknownSources.subtracting([node.id]).count
        )
    }

    /// Shortest dependency path between two nodes, following outgoing
    /// dependency edges only.
    public func path(
        profileID: UUID, from fromName: String, to toName: String,
        resolution: ResolutionPolicy = .strict
    ) throws -> Path {
        let graph = try loadedGraph(profileID: profileID)
        let from = try resolve(fromName, in: graph, policy: resolution)
        let to = try resolve(toName, in: graph, policy: resolution)
        let chain = graph.shortestPath(
            from: from.id, to: to.id, direction: .outgoing, kinds: Self.dependencyKinds
        )
        return Path(
            from: from.name,
            to: to.name,
            reachable: chain != nil,
            path: chain?.map { graph.nodes[$0]?.name ?? $0 } ?? []
        )
    }

    /// Every node that transitively depends on the node `name` resolves to.
    public func blastRadius(
        profileID: UUID, node name: String, resolution: ResolutionPolicy = .strict
    ) throws -> BlastRadius {
        let graph = try loadedGraph(profileID: profileID)
        let node = try resolve(name, in: graph, policy: resolution)
        return BlastRadius(
            node: node.name, impacted: graph.impacted(by: node.id),
            viewsNotKnown: graph.viewsWithUnknownSources.subtracting([node.id]).count
        )
    }

    /// Every dependency cycle in the persisted graph of `profileID`.
    public func circularDependencies(profileID: UUID) throws -> CircularDependencies {
        let graph = try loadedGraph(profileID: profileID)
        let components = graph.circularDependencies()
            .map { names($0, in: graph) }
            .sorted(by: lexicographicallyPrecedes)
        return CircularDependencies(components: components)
    }

    /// The nodes with the most incoming dependency edges; `limit` is
    /// clamped to at least 1.
    public func topCentrality(profileID: UUID, limit: Int = defaultCentralityLimit) throws -> [CentralityEntry] {
        let graph = try loadedGraph(profileID: profileID)
        return graph.topByInDegree(max(1, limit), kinds: Self.dependencyKinds).map {
            let node = graph.nodes[$0.id]
            return CentralityEntry(node: node?.name ?? $0.id, inDegree: $0.inDegree, database: node?.database, kind: node?.kind)
        }
    }

    /// Harvested statistics of every table, sorted by name then stable id, or
    /// of the first `limit` of them, and the indexes of those tables without
    /// a scan.
    ///
    /// The tables are taken from the graph before any statistics are read,
    /// and only their rows are then read, as plain values; their index
    /// counters are decoded with one decoder. At 20,000 tables, decoding
    /// every row as a record and every row's index counters with a decoder
    /// of its own, to keep 500 tables, cost hundreds of milliseconds.
    public func statistics(profileID: UUID, limit: Int? = nil) throws -> StatisticsSummary {
        let graph = try loadedGraph(profileID: profileID)
        let tables = Self.leading(limit.map { max(0, $0) }, of: graph.nodes.values.filter { $0.kind == .table }, by: nodeOrder)
        let rows = try stats(profileID, tables.map { (database: $0.database, name: $0.name) })
        let rowsByObject = Dictionary(
            rows.map { (ObjectKey(database: $0.database, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first }
        )
        let decoder = JSONDecoder()
        var counted: [(table: GraphNode, counters: [String: SchemaIndexCounters])] = []
        let entries = tables.map { node -> NodeStatistics in
            let row = rowsByObject[ObjectKey(database: node.database, name: node.name)]
            if let row { counted.append((node, GraphReader.indexCounters(of: row.indexStats, decoder: decoder))) }
            return NodeStatistics(name: node.name, fields: counters(of: node, row: row.map(GraphReader.counterAttributes(of:))))
        }
        let indexes = try reader?.spareIndexes(
            profileID: profileID, of: counted, in: graph, limit: Self.maximumIndexesWithoutScans
        ) ?? (found: [], unread: 0)
        return StatisticsSummary(
            tables: entries, unusedIndexes: indexes.found.filter(\.use.isUnused).map(\.name),
            indexesWithoutScans: indexes.found.map {
                IndexWithoutScans(
                    database: $0.table.database, table: $0.table.name, name: $0.name, scans: IndexAdvisor.words(for: $0.use),
                    unused: $0.use.isUnused ? true : nil
                )
            },
            indexNote: indexes.found.isEmpty ? nil : Self.indexNote(indexes.found.map(\.use), unread: indexes.unread)
        )
    }

    /// The day after a crash no index has a scan.
    static let maximumIndexesWithoutScans = 100

    /// `unread` is how many more have no scan and are not in the list.
    private static func indexNote(_ uses: [IndexUse], unread: Int = 0) -> String {
        let isOnStandby = uses.contains(where: \.isOnStandby)
        let more = unread == 0 ? "" : "The list has the \(uses.count) that were watched longest. \(unread) more have no scans and were "
            + "not looked at; some of them can be needed all the same. "
        let rule = isOnStandby
            ? "No index is called unused on a standby, since the primary has the same index and counts its own scans. "
            : "Unused are only indexes that BerryDB watched for \(IndexUse.daysToCallUnused) days without a scan in one counting period. "
        return more + rule
            + "Primary keys, unique indexes and those on a column of a foreign key can be needed without scans "
            + "and are never called unused. " + IndexAdvisor.advice(isOnStandby: isOnStandby)
    }

    /// The first `limit` of `nodes` in `order`, sorted, or every node when
    /// `limit` is nil. A sorted buffer of `limit` nodes is kept while the
    /// nodes are read, so a large schema is not sorted whole to keep a few
    /// hundred of its tables.
    private static func leading(
        _ limit: Int?, of nodes: [GraphNode], by order: (GraphNode, GraphNode) -> Bool
    ) -> [GraphNode] {
        guard let limit, nodes.count > limit else { return nodes.sorted(by: order) }
        var kept: [GraphNode] = []
        kept.reserveCapacity(limit + 1)
        for node in nodes {
            if kept.count == limit, let last = kept.last, !order(node, last) { continue }
            var low = 0
            var high = kept.count
            while low < high {
                let middle = (low + high) / 2
                if order(node, kept[middle]) { high = middle } else { low = middle + 1 }
            }
            kept.insert(node, at: low)
            if kept.count > limit { kept.removeLast() }
        }
        return kept
    }

    /// Harvested statistics of one table and its indexes.
    public func statistics(
        profileID: UUID, table name: String, resolution: ResolutionPolicy = .strict
    ) throws -> TableStatistics {
        let graph = try loadedGraph(profileID: profileID)
        let table = try resolve(name, in: graph, policy: resolution)
        let row = try objectStats(profileID, table.database, table.name)
        let counted = row.map(GraphReader.indexCounters(of:)) ?? [:]
        let spare = try reader?.spareIndexes(profileID: profileID, of: [(table, counted)], in: graph).found ?? []
        let spareUses = Dictionary(spare.map { ($0.name, $0.use) }, uniquingKeysWith: { first, _ in first })
        let uses = counted.mapValues { IndexUse($0) }
        let notCounted = try row.flatMap { try reader?.reasonNotCounted(uses, of: $0) }
        let indexes = uses.sorted { $0.key < $1.key }.map { name, use in
            NodeStatistics(name: name, fields: Self.fields(of: use, spare: spareUses[name], notCounted: notCounted))
        }
        let withoutScans = uses.values.filter(\.hasNoScans)
        return TableStatistics(
            table: table.name, fields: counters(of: table, row: row.map(GraphReader.counterAttributes(of:))), indexes: indexes,
            indexNote: withoutScans.isEmpty ? nil : Self.indexNote(withoutScans)
        )
    }

    /// `spare` is the same use with what was watched, for an index that
    /// nothing is known to need.
    private static func fields(of use: IndexUse, spare: IndexUse?, notCounted: Evidence.Reason?) -> [String: String] {
        // Another number than one of scans says no more than `unused`.
        var fields = use.isStartLoose ? [:] : ["idx_scan": String(use.scans)]
        if !use.isCounted {
            fields["scans"] = "Not known. " + FindingWords.indexUseNotCounted(notCounted, in: .english)
        } else if !use.hasNoScans {
            fields["unused"] = "false"
        } else if let spare {
            fields["scans"] = IndexAdvisor.words(for: spare)
            if spare.isUnused { fields["unused"] = "true" }
        } else {
            fields["scans"] = "0 uses counted on this server. The index is needed without them, or its definition was not read"
        }
        return fields
    }

    /// A table's counters. A service that reads a store takes them from the
    /// statistics row, not from the graph: the graph can be a cached one,
    /// and a statistics refresh replaces the rows without changing the
    /// schema, so the node's copy can be out of date or belong to a row
    /// since dropped. A service built from a graph closure has no rows.
    private func counters(of node: GraphNode, row: [String: String]?) -> [String: String] {
        guard reader != nil else { return statFields(node.attrs) }
        return row ?? [:]
    }

    /// One page of tables and views from the stored schema, without opening a
    /// database connection, ordered by namespace and name.
    ///
    /// `objectNames`, when given, selects objects by name: an entry matches
    /// an object of that name in every namespace, or `namespace.name` (split
    /// at the last `.`) in one; an empty namespace, as in `.orders`, is an
    /// object without one. An entry is compared exactly first and, only when
    /// that matches nothing, again ignoring case, so `ORDERS` finds `orders`
    /// while `orders` never also lists `Orders`. Unmatched names are silently
    /// dropped, not reported as errors.
    ///
    /// A page holds `limit` objects, clamped to 1...200, and a full listing
    /// also stops before an object whose estimated size would take it past
    /// `maxBytes`, though never below one object.
    ///
    /// `includesRules` adds the rules and the defaults of columns to a full
    /// listing. Checks, comments and
    /// the text of views can say more of a business than names and types, so
    /// a caller has to ask for them.
    ///
    /// Throws `noSnapshot` when no object of the profile was ever stored, and
    /// for a service built from closures, which has no stored schema to list.
    public func schema(
        profileID: UUID, objectNames: [String]?, detail: SchemaDetail, offset: Int, limit: Int, maxBytes: Int,
        includesRules: Bool = false
    ) throws -> SchemaListing {
        guard let reader else { throw QueryError.noSnapshot }
        let state = try reader.state(profileID: profileID)
        guard state.objectCount > 0 else { throw QueryError.noSnapshot }
        // An overview serialises no definitions, so they do not count
        // against its byte budget.
        let page = try reader.objects(
            profileID: profileID, names: objectNames, offset: offset, limit: limit,
            maxBytes: detail == .full ? maxBytes : .max, includeRelations: detail == .full,
            includeRules: includesRules && detail == .full
        )
        let foreignKeys = detail == .full ? foreignKeysBySource(page.relations) : [:]
        let rules = includesRules ? page.rules : nil
        let objects = page.objects.map { schemaObject(for: $0, detail: detail, foreignKeys: foreignKeys, rules: rules) }
        return SchemaListing(
            objects: objects,
            omittedCount: max(0, page.total - (max(0, offset) + objects.count)),
            harvestedAt: state.changedAt,
            total: page.total, nextOffset: page.nextOffset, checkedAt: state.checkedAt, stale: state.stale
        )
    }

    /// The page's foreign keys grouped by source in one pass, not one filter
    /// per object.
    private func foreignKeysBySource(_ relations: [SchemaRelationRecord]) -> [ObjectKey: [SchemaObject.ForeignKey]] {
        var result: [ObjectKey: [SchemaObject.ForeignKey]] = [:]
        var numbers: [ObjectKey: [String: Int]] = [:]
        for relation in relations {
            let source = ObjectKey(database: relation.srcDatabase, name: relation.srcName)
            // Numbered from 1 in the order of the list. A pair without a key
            // id is a key of its own.
            let id = relation.keyID.isEmpty ? "\(result[source]?.count ?? 0)" : relation.keyID
            let next = (numbers[source]?.count ?? 0) + 1
            let number = numbers[source]?[id] ?? next
            numbers[source, default: [:]][id] = number
            result[source, default: []].append(
                SchemaObject.ForeignKey(
                    column: relation.srcColumn, referencedDatabase: relation.dstDatabase,
                    referencedTable: relation.dstName, referencedColumn: relation.dstColumn,
                    key: number, position: relation.position
                )
            )
        }
        return result
    }

    /// Columns are listed by name, as the listing has always ordered them;
    /// foreign keys keep the store's order, which is by column.
    private func schemaObject(
        for row: SchemaObjectRecord, detail: SchemaDetail, foreignKeys: [ObjectKey: [SchemaObject.ForeignKey]],
        rules: [ObjectKey: TableRules]?
    ) -> SchemaObject {
        let kind: NodeKind = row.kind == "view" ? .view : .table
        // An overview shows no columns, so it needs only whether a definition
        // exists, not the decoded definition.
        guard detail == .full else {
            return SchemaObject(name: row.name, database: row.database, kind: kind, detailPending: row.definition == nil)
        }
        guard let definition = GraphReader.definition(of: row) else {
            return SchemaObject(name: row.name, database: row.database, kind: kind, detailPending: true, rulesPending: rules.map { _ in true })
        }
        let own = rules?[ObjectKey(row)]
        return SchemaObject(
            name: row.name, database: row.database, kind: kind,
            columns: definition.columns.sorted { $0.name < $1.name }.map { column in
                let value = rules == nil ? nil : column.withoutSecrets().defaultValue
                return SchemaObject.Column(
                    name: column.name, type: column.type, nullable: column.nullable, primaryKey: column.primaryKey,
                    defaultValue: value
                )
            },
            indexes: definition.indexes.map { SchemaObject.Index(name: $0.name, columns: $0.columns, unique: $0.unique) },
            foreignKeys: foreignKeys[ObjectKey(database: row.database, name: row.name)] ?? [],
            rules: own, rulesPending: rules.map { _ in own == nil }
        )
    }

    private func loadedGraph(profileID: UUID) throws -> SchemaGraph {
        let graph = try loadGraph(profileID)
        guard graph.nodeCount > 0 else { throw QueryError.noSnapshot }
        return graph
    }

    /// Exact stable id wins. Qualified `database.name` is next, followed by an
    /// unqualified case-insensitive name. Under `.strict`, more than one match
    /// at a step is reported deterministically as `ambiguousNode`; under
    /// `.legacyFirstStableID`, every step picks the smallest stable id instead
    /// and never reports ambiguity.
    private func resolve(
        _ raw: String, in graph: SchemaGraph, policy: ResolutionPolicy
    ) throws -> GraphNode {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = graph.nodes[query] { return exact }

        let key = query.lowercased()
        let allNodes = graph.nodes.values
        // Every step scans every node, and the graph the MCP helper keeps
        // between queries can hold tens of thousands, so the qualified step,
        // which builds and lower-cases a string per node, runs only for a key
        // it can match. A qualified name holds the scalar U+002E between
        // namespace and name, and no other scalar lower-cases to text that
        // holds it or decomposes canonically into it (checked over every
        // scalar with Swift 6.3.3), so a key whose scalars hold no dot matches
        // no qualified name. The test is on scalars: a dot followed by a
        // combining mark is one Character, which `contains(".")` misses.
        if key.unicodeScalars.contains(".") {
            let qualified = allNodes.filter {
                guard let database = $0.database else { return false }
                return "\(database).\($0.name)".lowercased() == key
            }
            if let match = try select(qualified, raw: query, policy: policy) { return match }
        }

        let preferred = allNodes.filter {
            ($0.kind == .table || $0.kind == .view) && $0.name.lowercased() == key
        }
        if let match = try select(preferred, raw: query, policy: policy) { return match }

        let any = allNodes.filter { $0.name.lowercased() == key }
        if let match = try select(any, raw: query, policy: policy) { return match }

        let available = allNodes
            .filter { $0.kind == .table || $0.kind == .view }
            .map(\.name)
            .sorted()
            .prefix(Self.maximumDiagnosticNames)
        throw QueryError.nodeNotFound(name: query, available: Array(available))
    }

    private func select(
        _ matches: [GraphNode], raw: String, policy: ResolutionPolicy
    ) throws -> GraphNode? {
        switch policy {
        case .strict:
            return try unique(matches, raw: raw)
        case .legacyFirstStableID:
            return matches.min { $0.id < $1.id }
        }
    }

    private func unique(_ matches: [GraphNode], raw: String) throws -> GraphNode? {
        guard !matches.isEmpty else { return nil }
        guard matches.count == 1 else {
            throw QueryError.ambiguousNode(name: raw, matches: matches.map(qualifiedName).sorted())
        }
        return matches[0]
    }

    private func qualifiedName(_ node: GraphNode) -> String {
        node.database.map { "\($0).\(node.name)" } ?? node.name
    }

    private func names(_ ids: [String], in graph: SchemaGraph) -> [String] {
        ids.map { graph.nodes[$0]?.name ?? $0 }.sorted()
    }

    private func statFields(_ attrs: [String: String]) -> [String: String] {
        let keys: Set<String> = ["rows", "size_bytes", "size_read_at", "seq_scan", "idx_scan", "unused"]
        return attrs.filter { keys.contains($0.key) }
    }

    private func nodeOrder(_ lhs: GraphNode, _ rhs: GraphNode) -> Bool {
        (lhs.name, lhs.id) < (rhs.name, rhs.id)
    }

    private func lexicographicallyPrecedes(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.lexicographicallyPrecedes(rhs)
    }
}

/// Wire form of `CircularDependencies`: `components` plus the derived
/// `hasCycles` flag, so a client can branch on one boolean without inspecting
/// the list. Decoding reads `components` only, because `hasCycles` is computed
/// and a stored copy could never disagree with it.
extension BerryGraphQueryService.CircularDependencies: Codable {
    private enum CodingKeys: String, CodingKey {
        case components
        case hasCycles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(components: try container.decode([[String]].self, forKey: .components))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(components, forKey: .components)
        try container.encode(hasCycles, forKey: .hasCycles)
    }
}
