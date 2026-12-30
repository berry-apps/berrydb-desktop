import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What BerryDB has stored of the functions, procedures and triggers of a
/// connection, or why there is nothing.
enum StoredRoutines<Value: Sendable>: Sendable {
    case read(Value)
    /// The status says why, where the connection is the reason.
    case notRead(StoredSchemaStatus)
    /// Left out in "Schemas to Index".
    case schemaNotRead
    case unreadable

    var value: Value? { if case .read(let value) = self { value } else { nil } }
}

/// What is stored about a function, procedure or trigger, beside what the
/// server says of it now. Two triggers of one name have an entry each.
struct RecordedRoutine: Sendable {
    /// `basis` says whether the server names the call, or its text does.
    struct Caller: Sendable, Hashable {
        let caller: RoutineCaller
        let basis: RoutineUse.Basis
    }

    struct Version: Sendable, Equatable {
        /// Masked. Nil when none is kept.
        let text: String?
        /// When it was read for the first time.
        let since: Date
    }

    var callers: [RoutineID: [Caller]] = [:]
    var versions: [RoutineID: Version] = [:]
    /// All that were not read in full.
    var unread: Set<RoutineID> = []
    /// How many were searched for a call.
    var searched = 0
    /// How many others can call it unseen.
    var canBeMissing: [RoutineID: Int] = [:]
    var listGaps: [RoutineGap] = []

    init() {}

    init(of object: SchemaObject, in catalog: RoutineCatalog, versions: (RoutineID) throws -> [RoutineVersion]) rethrows {
        let routines = Dictionary(catalog.routines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hiding = Set(catalog.canHideUses)
        for routine in catalog.routines where routine.id.isListed(as: object) {
            callers[routine.id] = routine.callers.map { caller in
                // What a view calls is found in its text alone.
                guard case .routine(let id) = caller, let uses = routines[id]?.uses.uses else { return Caller(caller: caller, basis: .text) }
                let isTold = uses.contains { $0.target == .routine(routine.id) && $0.basis == .server }
                return Caller(caller: caller, basis: isTold ? .server : .text)
            }
            var known: Set<RoutineID> = [routine.id]
            for case .routine(let id) in routine.callers { known.insert(id) }
            canBeMissing[routine.id] = hiding.subtracting(known).count
            if let version = try versions(routine.id).first(where: { $0.removedAt == nil }) {
                self.versions[routine.id] = Version(text: version.text?.text, since: version.firstSeen)
            }
        }
        unread = Set(catalog.routines.filter { !$0.uses.isReadInFull }.map(\.id))
        searched = catalog.searched
        listGaps = catalog.listGaps
    }
}

extension WorkspaceViewModel {
    /// Changes when what is stored for the page of an object can be another.
    struct ObjectRoutinesKey: Equatable {
        let objectID: String
        let situation: StoredSchemaStatus.Situation
        let revision: Int?
        let readings: Int
        /// Of a production database, which is read when a person asks for it.
        let once: Int
    }

    func objectRoutinesKey(of object: SchemaObject) -> ObjectRoutinesKey { routinesKey(ofObject: WorkspaceTab.objectID(of: object)) }

    /// - Parameter id: empty where one object after the other is shown.
    func routinesKey(ofObject id: String) -> ObjectRoutinesKey {
        let status = schemaStatus
        return ObjectRoutinesKey(
            objectID: id, situation: status.situation, revision: status.revision, readings: routinesRevision,
            once: isSchemaReadOff ? productionRoutines.check.revision : 0
        )
    }

    /// The reading of all of them into the store, and how the last one went.
    var routineReadingNotice: RoutineReadingNotice {
        RoutineReadingNotice(isRunning: !routineReadings.isEmpty, notice: routineOutcome.flatMap { RoutineWords.notice($0) })
    }

    func routinesUsing(_ object: SchemaObject) async -> StoredRoutines<RoutineCatalog.TableUse>? {
        await stored(for: object) { catalog, _ in catalog.using(object.ref) }
    }

    /// The same as the page of a table or view shows it.
    func listedRoutines(using object: SchemaObject) async -> StoredRoutines<TableRoutines>? {
        await stored(for: object) { catalog, _ in TableRoutines(catalog.using(object.ref), on: object.ref) }
    }

    func recordedRoutine(_ object: SchemaObject) async -> StoredRoutines<RecordedRoutine>? {
        await stored(for: object) { catalog, versions in try RecordedRoutine(of: object, in: catalog, versions: versions) }
    }

    /// Nil on an engine without functions, procedures and triggers, and without
    /// the feature that stores them. Of a production connection only what was
    /// read once is given, which has no versions. A copy from before is not
    /// what the database has now.
    private func stored<Value: Sendable>(
        for object: SchemaObject, _ pick: @escaping @Sendable (RoutineCatalog, (RoutineID) throws -> [RoutineVersion]) throws -> Value
    ) async -> StoredRoutines<Value>? {
        guard intelligenceEntitled, let session, session.connection.introspector is any RoutineReading else { return nil }
        let status = schemaStatus
        switch status.situation {
        case .production:
            guard canHaveHistory(object), let catalog = productionRoutines.catalog(of: session.id) else { return .notRead(status) }
            do {
                return .read(try await offMainActor { try pick(catalog) { _ in [] } })
            } catch {
                return .unreadable
            }
        case .unsaved, .otherDatabase, .notCovered, .notConnected: return .notRead(status)
        case .neverRead, .reading, .current, .stopped, .tooManyTables: break
        }
        guard canHaveHistory(object) else { return .notRead(StoredSchemaStatus(connection: .otherDatabase, state: nil)) }
        guard let profileID = schemaProfileID, let store else { return nil }
        do {
            guard let catalog = try await storedRoutines() else { return .notRead(status) }
            return try await offMainActor { () -> StoredRoutines<Value> in
                let selected = try GraphReader(store: store).state(profileID: profileID).selectedSchemas
                if let selected, !selected.contains(object.database ?? "") { return .schemaNotRead }
                let reader = RoutineReader(store: store)
                return .read(try pick(catalog) { try reader.versions(profileID: profileID, of: $0) })
            }
        } catch {
            return .unreadable
        }
    }
}
