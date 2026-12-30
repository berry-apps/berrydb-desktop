import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Reads the stored routines of a connection.
public struct RoutineReader: Sendable {
    let store: BerryStore

    public init(store: BerryStore) {
        self.store = store
    }

    /// Without the texts. Nil when nothing was read yet.
    ///
    /// The queries of the views are read here for what they call, so this is
    /// no work for the main actor.
    public func catalog(profileID: UUID) throws -> RoutineCatalog? {
        guard let state = try store.schemaGraphState(profileID: profileID), let from = state.routinesFrom else { return nil }
        let parts = try store.currentRoutines(profileID: profileID).compactMap(Self.part)
        var gaps = RoutineStorage.gaps(state.routineListGaps)
        // No list of all these schemas was whole yet.
        if !state.hasListedRoutinesOfScope { gaps.append(.notReadYet) }
        let leftOut = state.schemasWithoutRoutineList
        if state.selectedSchemas != nil {
            gaps.append(.outsideScope([]))
        } else if !leftOut.isEmpty {
            gaps.append(.outsideScope(leftOut))
        }
        return RoutineCatalog(
            parts: parts, views: try views(profileID: profileID, routines: parts.map(\.entry.id)),
            listGaps: RoutineMerge.union(gaps), readAt: state.routinesCheckedAt ?? from
        )
    }

    /// The uses that are stored are those of the present text, or of the last
    /// one that could be read.
    static func part(_ record: SchemaRoutineRecord) -> RoutineCatalog.Part? {
        guard let entry = RoutineStorage.entry(record) else { return nil }
        // Without an answer about the text they are of the place that the
        // connection led to before.
        let isOfThisPlace = record.textReadAt != nil || record.gap != nil
        let stored = record.usesVersion == 0 || !isOfThisPlace ? nil : StoredRoutineUses(json: record.uses)
        return RoutineCatalog.Part(entry: entry, uses: stored?.uses, hasFormerName: stored?.hasFormerName ?? false)
    }

    /// Nil when the store does not know the routine. The current text, or why
    /// there is none.
    func text(profileID: UUID, of id: RoutineID) throws -> RoutineText? {
        try current(profileID: profileID, of: id).map(RoutineStorage.text)
    }

    func current(profileID: UUID, of id: RoutineID) throws -> SchemaRoutineRecord? {
        try store.routineVersions(profileID: profileID, of: RoutineStorage.key(id)).first { $0.removedAt == nil }
    }

    /// The current texts of several, masked. One without a text is not among
    /// them.
    public func texts(profileID: UUID, of ids: Set<RoutineID>) throws -> [RoutineID: String] {
        guard !ids.isEmpty else { return [:] }
        var rows: [Int64: RoutineID] = [:]
        for record in try store.currentRoutines(profileID: profileID) {
            if let row = record.id, let id = RoutineStorage.id(record.key), ids.contains(id) { rows[row] = id }
        }
        var texts: [RoutineID: String] = [:]
        for (row, text) in try store.routineTexts(ids: Array(rows.keys)) {
            if let id = rows[row] { texts[id] = text }
        }
        return texts
    }

    /// Newest first.
    public func versions(profileID: UUID, of id: RoutineID) throws -> [RoutineVersion] {
        try versions(store.routineVersions(profileID: profileID, of: RoutineStorage.key(id)))
    }

    /// Without texts for records that were read without them: a text that is
    /// missing there is no gap.
    func versions(_ records: [SchemaRoutineRecord], withTexts: Bool = true) throws -> [RoutineVersion] {
        let changes = try store.routineChangeIDs(ofVersions: records.compactMap(\.id))
        return records.compactMap { record in
            guard let id = record.id, let entry = RoutineStorage.entry(record) else { return nil }
            return RoutineVersion(
                id: id, entry: entry, text: withTexts ? RoutineStorage.text(record) : nil, firstSeen: record.firstSeen,
                removedAt: record.removedAt, changeID: changes[id]
            )
        }
    }

    /// Since when changes of routines are recorded. Nil when nothing was read
    /// yet.
    public func recordedFrom(profileID: UUID) throws -> Date? { try store.schemaGraphState(profileID: profileID)?.routinesFrom }

    // MARK: Names

    /// The tables and views that a name in a text can mean.
    func objects(profileID: UUID) throws -> [SchemaObject] {
        try store.currentSchemaObjectNames(profileID: profileID).map {
            SchemaObject(kind: $0.kind == "view" ? .view : .table, name: $0.name, database: $0.database)
        }
    }

    /// Without the rules of a view its text is not known, and then what it
    /// calls is not either.
    func views(profileID: UUID, routines: [RoutineID]) throws -> RoutineViews {
        guard let profile = try store.connectionProfile(id: profileID), let driver = profile.driver else { return RoutineViews() }
        let objects = try self.objects(profileID: profileID)
        let known = try store.schemaViewSources(profileID: profileID).map { entry in
            ViewSources(
                view: TableRef(database: entry.view.database, name: entry.view.name),
                sources: entry.sources.map { TableRef(database: $0.database, name: $0.name) }
            )
        }
        let names = objects.filter { $0.kind == .view }.map(\.name)
        let rules = try names.isEmpty ? [] : store.schemaRules(profileID: profileID, names: names)
        var texts: [(view: TableRef, text: String)] = []
        for record in rules where record.kind == "view" {
            guard let text = TableRules(json: record.rules)?.viewText else { continue }
            texts.append((TableRef(database: record.database, name: record.name), text))
        }
        let scan = RoutineScan(driver: driver, objects: objects, routines: routines, database: profile.database)
        return RoutineViews(known: known, texts: texts, scan: scan)
    }
}

/// A routine as it was from one reading to another.
public struct RoutineVersion: Sendable, Identifiable {
    public let id: Int64
    public let entry: RoutineEntry
    /// Masked. Nil where the versions were listed without their texts.
    public let text: RoutineText?
    public let firstSeen: Date
    public let removedAt: Date?
    /// The change that it began with. Nil when it was there at the first
    /// reading. The change can be deleted by now.
    public let changeID: Int64?

    public init(id: Int64, entry: RoutineEntry, text: RoutineText? = nil, firstSeen: Date, removedAt: Date? = nil, changeID: Int64? = nil) {
        self.id = id
        self.entry = entry
        self.text = text
        self.firstSeen = firstSeen
        self.removedAt = removedAt
        self.changeID = changeID
    }
}

/// What one change did to one routine.
public struct RoutineChange: Sendable, Identifiable {
    /// A list from which some routines can be missing tells neither that one
    /// was removed nor that one is new: the account can see less than before,
    /// or more. Then it is `noLongerListed` or `nowListed`.
    public enum Kind: Sendable {
        case added, nowListed, changed, noLongerListed, removed
    }

    public let kind: Kind
    /// Nil for one that was not there, and when that version is deleted.
    public let before: RoutineVersion?
    public let after: RoutineVersion?

    /// The one before comes first.
    public var versionIDs: [Int64] { [before, after].compactMap { $0?.id } }

    public var id: RoutineID { (after ?? before)?.entry.id ?? RoutineID(kind: .function, name: "") }

    /// - Precondition: one of the two versions is there.
    public init(kind: Kind, before: RoutineVersion? = nil, after: RoutineVersion? = nil) {
        precondition(before != nil || after != nil, "a change is of a routine")
        self.kind = kind
        self.before = before
        self.after = after
    }
}
