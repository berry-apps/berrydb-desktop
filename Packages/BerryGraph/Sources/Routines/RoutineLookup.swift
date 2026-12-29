import BerryCore
import BerryDriverKit
import Foundation

extension RoutineID {
    /// Whether the list of objects shows this one as `object`. The list has
    /// neither the table of a trigger nor a kind for aggregates.
    public func isListed(as object: SchemaObject) -> Bool {
        Self.kinds(of: object.kind).contains(kind) && name == object.name && database == object.database
    }

    /// Whether a change of the rows of `table` runs it. Also for a table of the
    /// list of objects, which can name its catalog.
    public func isTrigger(of table: TableRef) -> Bool {
        kind == .trigger && self.table.map { ObjectKey($0) == ObjectKey(table) } == true
    }

    static func kinds(of kind: SchemaObjectKind) -> [Kind] {
        switch kind {
        case .function: [.function, .aggregate]
        case .procedure: [.procedure]
        case .trigger: [.trigger]
        case .table, .view, .index: []
        }
    }
}

// MARK: - Reading one

extension RoutineCatalog {
    /// What the server says now about one function, procedure or trigger. It
    /// keeps nothing. The texts are masked, and an account that the routine
    /// runs as has its name, for the screen alone.
    ///
    /// Who calls it is not looked for, since that takes all texts.
    ///
    /// - Parameters:
    ///   - database: the one of the connection.
    ///   - names: the objects that a name in the text can mean.
    /// - Returns: several where tables have triggers of one name. Empty when
    ///   the server lists none.
    public static func routines(
        of object: SchemaObject, on introspector: any Introspector, driver: DriverID, database: String?, among names: [SchemaObject]
    ) async throws -> [RoutineInfo] {
        let kinds = RoutineID.kinds(of: object.kind)
        guard let kind = kinds.first else { return [] }
        guard let reader = introspector as? any RoutineReading else {
            return RoutineCatalog(
                parts: [Part(entry: unknown(RoutineID(kind: kind, name: object.name, database: object.database), gap: .notSupported))],
                views: RoutineViews(), listGaps: [], readAt: Date()
            ).routines
        }
        let source = RoutineSource(reader: reader, driver: driver, isShared: true)
        let scope = object.database.map { SchemaScope.schemas([$0]) } ?? .allUserSchemas
        let listing = try await source.list(in: scope)
        var entries = listing.entries.filter { $0.id.isListed(as: object) }
        if entries.isEmpty, driver == .postgres {
            // The members of an extension are in no list of routines. Asked for
            // by its name, one tells the extension.
            entries = kinds.filter { $0 != .trigger }.map { unknown(RoutineID(kind: $0, name: object.name, database: object.database)) }
        }
        guard !entries.isEmpty else { return [] }

        // Before the texts: PostgreSQL keeps the lock that a text needs until
        // the outermost scope ends.
        let named = try await source.named(in: scope)
        let texts = try await source.texts(of: entries, in: listing) { false }.found
        let listed = names.compactMap { name in
            RoutineID.kinds(of: name.kind).first.map { RoutineID(kind: $0, name: name.name, database: name.database) }
        }
        var seen = Set<RoutineID>()
        let scan = RoutineScan(
            driver: driver,
            objects: names.filter(\.kind.isRelational).map { SchemaObject(kind: $0.kind, name: $0.name, database: $0.database) },
            routines: (listing.entries.map(\.id) + listed.filter { $0.kind != .trigger }).filter { seen.insert($0).inserted }, database: database
        )
        var parts: [Part] = []
        for entry in entries {
            // One that is gone since the list was read.
            guard let text = texts[entry.id] else { continue }
            var part = Part(entry, text: text, named: named, scan: scan, source: source)
            try await part.readDetails(from: source)
            parts.append(part)
        }
        return RoutineCatalog(parts: parts, views: RoutineViews(), listGaps: listing.gaps, readAt: Date()).routines
    }

    /// Of one that no list describes.
    private static func unknown(_ id: RoutineID, gap: RoutineGap? = nil) -> RoutineEntry {
        RoutineEntry(id: id, facts: RoutineFacts(settings: [], events: []), isRebuilt: false, gap: gap)
    }
}
