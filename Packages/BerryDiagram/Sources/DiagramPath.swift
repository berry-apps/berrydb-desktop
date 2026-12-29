import BerryDriverKit

/// The shortest chains of foreign keys that lead from one table to another,
/// in whatever direction each key points. Only declared keys are followed,
/// and only whole ones: a join over some of the columns finds other rows.
public struct DiagramPaths: Sendable, Equatable {
    /// Each with its keys in order, from the first table on.
    public let paths: [[ForeignKeyConstraint]]
    /// Whether there are more than `paths` has.
    public let isCut: Bool

    /// Two keys between the same tables make two paths, since a join over one
    /// of them means something else than over the other.
    /// - Throws: `CancellationError`.
    public init(from start: TableRef, to end: TableRef, in keys: [ForeignKeyConstraint], limit: Int = 100) throws {
        let (first, last) = (DiagramNodeID(start), DiagramNodeID(end))
        var steps: [DiagramNodeID: [(key: ForeignKeyConstraint, next: DiagramNodeID, id: String)]] = [:]
        var known: Set<String> = []
        for key in keys where key.isTargetKnown && key.isWhole {
            let (child, parent, id) = (DiagramNodeID(key.source), DiagramNodeID(key.target), DiagramRelationship.id(of: key))
            guard child != parent, known.insert(id).inserted else { continue }
            steps[child, default: []].append((key: key, next: parent, id: id))
            steps[parent, default: []].append((key: key, next: child, id: id))
        }
        // How far each table is from the end, up to where the start is.
        var distances = [last: 0]
        var edge = [last]
        while !edge.isEmpty, distances[first] == nil {
            try Task.checkCancellation()
            var next: [DiagramNodeID] = []
            for table in edge {
                let distance = distances[table, default: 0] + 1
                for step in steps[table] ?? [] where distances[step.next] == nil {
                    distances[step.next] = distance
                    next.append(step.next)
                }
            }
            edge = next
        }
        guard first != last, let length = distances[first] else {
            (paths, isCut) = ([], false)
            return
        }
        // Every step towards the end belongs to a shortest path, so no way
        // that is begun leads nowhere.
        var found: [[ForeignKeyConstraint]] = []
        func follow(_ table: DiagramNodeID, _ path: [ForeignKeyConstraint]) {
            guard found.count <= limit else { return }
            guard path.count < length else { return found.append(path) }
            let nearer = (steps[table] ?? []).filter { distances[$0.next] == length - path.count - 1 }
            for step in nearer.sorted(by: { $0.id < $1.id }) { follow(step.next, path + [step.key]) }
        }
        follow(first, [])
        paths = Array(found.prefix(limit))
        isCut = found.count > limit
    }

    /// The tables of a path in order, with both ends.
    public static func tables(of path: [ForeignKeyConstraint], from start: TableRef) -> [TableRef] {
        var tables = [start]
        for key in path { tables.append(DiagramNodeID(key.source) == DiagramNodeID(tables[tables.count - 1]) ? key.target : key.source) }
        return tables
    }

    /// A statement that joins the tables of a path. Nil when the server did
    /// not say which column a key refers to.
    public static func join(_ path: [ForeignKeyConstraint], from start: TableRef, dialect: some SQLDialect) -> String? {
        let tables = Self.tables(of: path, from: start)
        var lines = ["SELECT *", "FROM " + dialect.qualifiedName(of: start)]
        for (table, key) in zip(tables.dropFirst(), path) {
            var conditions: [String] = []
            for (index, pair) in key.pairs.enumerated() {
                guard let referenced = pair.referencedColumn else { return nil }
                let own = dialect.qualifiedName(of: key.source) + "." + dialect.quoteIdentifier(pair.column)
                let other = dialect.qualifiedName(of: key.target) + "." + dialect.quoteIdentifier(referenced)
                // The last column of a key with PERIOD holds a range. A row
                // belongs to every row of the parent whose range overlaps it
                // (https://www.postgresql.org/docs/18/sql-createtable.html).
                let isPeriod = key.matchesPeriod && index == key.pairs.count - 1
                conditions.append(own + (isPeriod ? " && " : " = ") + other)
            }
            guard !conditions.isEmpty else { return nil }
            lines.append("JOIN " + dialect.qualifiedName(of: table) + " ON " + conditions.joined(separator: " AND "))
        }
        return lines.joined(separator: "\n")
    }
}
