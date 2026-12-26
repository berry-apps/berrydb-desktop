import BerryDriverKit
import BerryStore
import Foundation

/// Pins the schema a connection is meant to have and checks the connection
/// against it. It opens no connection: a check takes the recorded schema, or
/// one that its caller has read.
public struct SchemaBaselines: Sendable {
    public enum Refusal: Error, Equatable {
        /// The schema is of another engine than the connection.
        case anotherEngine(SchemaSnapshot.Engine, SchemaSnapshot.Engine)
        /// Nothing was read of it, so everything would differ.
        case empty
        /// None of its schemas is recorded for the connection.
        case noSharedSchema([String])
        /// Another baseline was pinned in the meantime, or it was removed.
        case replaced
        /// Another reading of the schema was compared in the meantime, so what
        /// this one says is not the last word any more.
        case outdated
        /// There is a baseline, and this version of the app cannot read it.
        case unreadable
        case notSaved
        /// The last reading of the schema stopped, or its rules are not read
        /// yet: a copy of it would lack what later checks find.
        case notWhole(HarvestErrorCode?)
    }

    /// What a person decided beside a result.
    public enum Decision: Sendable, Equatable {
        /// The differences as they were shown. One that changed since is not
        /// taken.
        case accept([SchemaBaseline.Accepted])
        case countAgain([SchemaObjectKey])
        /// More kinds of differences to ignore, and those to compare again.
        /// What another window chose beside them stays.
        case ignore(Set<SchemaComparison.Ignorable>, again: Set<SchemaComparison.Ignorable> = [])
    }

    private let store: BerryStore
    /// The store keeps dates to the millisecond, the result of a check keeps
    /// them whole.
    private static let precision: TimeInterval = 0.002

    public init(store: BerryStore) { self.store = store }

    public func baseline(of profileID: UUID) throws -> SchemaBaseline? {
        try store.schemaBaseline(profileID: profileID).map { try SchemaBaseline($0) }
    }

    /// The pinned schema as a schema file.
    public func copy(of baseline: SchemaBaseline) throws -> Data {
        guard let copy = try store.schemaBaselineCopy(profileID: baseline.profileID, id: baseline.id) else { throw Refusal.replaced }
        return Data(copy.utf8)
    }

    /// The pinned schema as one side of a comparison.
    public func schema(of baseline: SchemaBaseline) throws -> SchemaSnapshot {
        Self.side(try SchemaFile.snapshot(from: copy(of: baseline)))
    }

    /// `copy` can be a past state, so both sides are compared in the form of
    /// the history. A schema read from a server has that form as well.
    public static func side(_ copy: SchemaSnapshot) -> SchemaSnapshot {
        var snapshot = copy
        snapshot.origin = .history
        return snapshot
    }

    /// The recorded schema of the connection as it is now.
    public func recorded(_ profileID: UUID, beside engine: SchemaSnapshot.Engine?) throws -> SchemaSnapshot {
        guard let driver = try store.driverID(ofProfile: profileID).flatMap(DriverID.init(rawValue:)) else { throw Refusal.notSaved }
        return try RecordedSchemaReader(store: store).latest(profileID: profileID, driver: driver, counterpart: engine)
    }

    /// The same right after a pass, when the pass read all of it.
    public func recordedWhole(_ profileID: UUID) throws -> SchemaSnapshot {
        let state = try store.schemaGraphState(profileID: profileID)
        let failure = state?.lastErrorCode.map { HarvestErrorCode(rawValue: $0) ?? .introspectionFailed }
        guard let state, failure == nil, state.lastCheckedAt != nil, state.rulesCheckedAt == state.lastCheckedAt else {
            throw Refusal.notWhole(failure)
        }
        return try recorded(profileID, beside: nil)
    }

    // MARK: Pinning

    /// Takes a copy of `snapshot` as the baseline, in place of the one there
    /// was. Nothing is replaced when it is refused.
    ///
    /// - Parameter current: the engine the server of the connection turned out
    ///   to have, when it was asked. MySQL and MariaDB share a driver.
    ///
    /// What is ignored stays as it was in the baseline before.
    @discardableResult
    public func pin(
        _ snapshot: SchemaSnapshot, from source: SchemaBaseline.Source, for profileID: UUID, current: SchemaSnapshot.Engine? = nil,
        at date: Date
    ) throws -> SchemaBaseline {
        guard let driver = try store.driverID(ofProfile: profileID).flatMap(DriverID.init(rawValue:)) else { throw Refusal.notSaved }
        guard let known = current ?? SchemaSnapshot.Engine(driver: driver) else { throw RecordedSchemaReader.Refusal.engineNotCompared }
        let recorded = try? RecordedSchemaReader(store: store).latest(profileID: profileID, driver: driver, counterpart: snapshot.engine)
        let engine = current ?? recorded?.engine ?? known
        // Before the server has told its version, only the driver is known.
        let isSame = engine == snapshot.engine || (current == nil && recorded == nil && known.family == snapshot.engine.family)
        guard isSame else { throw Refusal.anotherEngine(snapshot.engine, engine) }
        guard !snapshot.objects.isEmpty else { throw Refusal.empty }
        var snapshot = snapshot
        switch source {
        case .now, .recorded: break
        case .file, .connection:
            guard let part = snapshot.covering(only: recorded?.limitedTo) else { throw Refusal.noSharedSchema(snapshot.schemas) }
            snapshot = part
        }
        let earlier = try self.baseline(of: profileID)?.ignored
        // Between two checks the history has the schema of the first one.
        let takenAt = snapshot.unchecked?.from ?? snapshot.readAt
        let record = SchemaBaselineRecord(
            profileID: profileID, sourceJSON: try SchemaBaseline.json(source), takenAt: takenAt, pinnedAt: date,
            settingsJSON: try SchemaBaseline.json((earlier ?? []).sorted { $0.rawValue < $1.rawValue }), acceptedJSON: "[]"
        )
        try store.pinSchemaBaseline(record, copy: String(decoding: try SchemaFile.data(of: snapshot), as: UTF8.self))
        return try SchemaBaseline(record)
    }

    public func remove(of profileID: UUID, at date: Date) throws {
        try store.deleteSchemaBaseline(profileID: profileID, at: date)
    }

    // MARK: Deciding

    /// The difference `entry` of a result, as a person accepts it.
    public static func accepted(_ entry: SchemaComparison.Entry, in comparison: SchemaComparison) -> SchemaBaseline.Accepted {
        // Only a recorded schema is kept on this Mac.
        let target = comparison.targetOrigin == .history ? entry.target : nil
        return SchemaBaseline.Accepted(
            entry.id, mark: SchemaDrift.mark(of: entry, in: comparison), state: target.flatMap { try? SchemaFile.text(of: $0) },
            sawEverything: !comparison.mayHideTargets, ignored: comparison.spelling.target.ignored
        )
    }

    // MARK: Checking

    /// Compares a schema that its caller read, and writes what came of it.
    ///
    /// - Parameter start: the baseline as it was before the schema was read. A
    ///   decision is about differences that were listed, so there it is the
    ///   baseline with the check of that same reading. Throws
    ///   `Refusal.outdated` and writes nothing when another reading was
    ///   compared since, and `Refusal.replaced` when that baseline is gone.
    @discardableResult
    public func check(
        _ current: SchemaSnapshot, since start: SchemaBaseline, deciding decision: Decision? = nil, at date: Date
    ) throws -> SchemaBaseline {
        let found = try settle(start.profileID, of: start.id, decision, at: date) { baseline, _ in
            guard baseline.readings == start.readings else { throw Refusal.outdated }
            return Reading(schema: current, revision: nil)
        }
        guard let found else { throw Refusal.replaced }
        return found
    }

    /// Compares the recorded schema as it is now, and writes what came of it.
    /// Nil without a baseline.
    ///
    /// - Parameter id: the baseline a decision was made about. A decision
    ///   about one that is gone throws `Refusal.replaced`.
    @discardableResult
    public func checkRecorded(
        _ profileID: UUID, of id: UUID? = nil, deciding decision: Decision? = nil, at date: Date
    ) throws -> SchemaBaseline? {
        try settle(profileID, of: id, decision, at: date) { _, engine in
            // Before the schema: one that changes in between is then compared
            // once more, and not taken for the one that was.
            let revision = try store.schemaGraphState(profileID: profileID)?.revision
            return Reading(schema: try recorded(profileID, beside: engine), revision: revision)
        }
    }

    /// A schema to compare, and which recorded one it is.
    struct Reading {
        let schema: SchemaSnapshot
        let revision: Int?
    }

    /// The comparison takes long for a large schema and holds no place in the
    /// store. What it started from is therefore looked at again in the
    /// transaction that writes the result, and when somebody else wrote in
    /// between it starts over: neither their answer nor their result is lost.
    func settle(
        _ profileID: UUID, of id: UUID?, _ decision: Decision?, at date: Date,
        _ read: (SchemaBaseline, SchemaSnapshot.Engine) throws -> Reading
    ) throws -> SchemaBaseline? {
        var pinned: (id: UUID, schema: SchemaSnapshot)?
        while true {
            try Task.checkCancellation()
            guard let record = try store.schemaBaseline(profileID: profileID) else {
                if id != nil { throw Refusal.replaced }
                return nil
            }
            let baseline = try SchemaBaseline(record)
            if let id, id != baseline.id { throw Refusal.replaced }
            let wanted: SchemaSnapshot
            if let pinned, pinned.id == baseline.id {
                wanted = pinned.schema
            } else {
                do {
                    wanted = try schema(of: baseline)
                } catch Refusal.replaced {
                    if id != nil { throw Refusal.replaced }
                    continue
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if decision != nil { throw error }
                    return try write(.unreadable, on: baseline, at: date)
                }
                pinned = (baseline.id, wanted)
            }
            let reading = try read(baseline, wanted.engine)
            let result: (drift: SchemaDrift, ignored: Set<SchemaComparison.Ignorable>)
            do {
                result = try Self.compare(reading.schema, with: wanted, of: baseline, decision)
            } catch SchemaComparison.Failure.differentEngines(_, _) {
                return try write(.engine, on: baseline, at: reading.schema.readAt)
            }
            try Task.checkCancellation()
            var isMoved = false
            let stored = try store.updateSchemaBaseline(profileID: profileID, id: baseline.id) { now -> SchemaDriftMove? in
                guard now == record else {
                    isMoved = true
                    return nil
                }
                var check = Self.check(result.drift, of: reading, after: baseline.check, isDecision: decision != nil)
                now.acceptedJSON = try SchemaBaseline.json(result.drift.accepted)
                now.settingsJSON = try SchemaBaseline.json(result.ignored.sorted { $0.rawValue < $1.rawValue })
                // The schema can have been read before the baseline was
                // pinned, and it did not differ from this one then.
                let since = max(reading.schema.readAt, baseline.pinnedAt)
                check.unchecked = SchemaBaseline.Unchecked(
                    result.drift.unchecked, at: decision == nil ? since : date, after: baseline.check?.unchecked
                )
                now.checkJSON = try SchemaBaseline.json(check)
                if check.counted > 0 { return .begins(at: decision == nil ? since : date) }
                guard check.problem == nil else { return nil }
                if decision != nil { return .ends(at: date, .accepted) }
                return .ends(at: since, check.accepted == 0 ? .matched : .accepted)
            }
            if let stored, !isMoved { return try SchemaBaseline(stored) }
        }
    }

    /// What a comparison finds when `decision` is taken with it.
    private static func compare(
        _ current: SchemaSnapshot, with pinned: SchemaSnapshot, of baseline: SchemaBaseline, _ decision: Decision?
    ) throws -> (drift: SchemaDrift, ignored: Set<SchemaComparison.Ignorable>) {
        let sawEverything = baseline.check?.sawEverything == true
        func drift(_ ignored: Set<SchemaComparison.Ignorable>, _ accepted: [SchemaBaseline.Accepted]) throws -> SchemaDrift {
            try SchemaDrift(baseline: pinned, current: current, ignored: ignored, accepted: accepted, sawEverything: sawEverything)
        }
        var ignored = baseline.ignored
        var accepted = baseline.accepted
        switch decision {
        case nil: break
        case let .accept(shown)?:
            let keys = Set(shown.map(\.key))
            accepted = accepted.filter { !keys.contains($0.key) } + shown
        case let .countAgain(keys)?:
            accepted.removeAll { keys.contains($0.key) }
        case let .ignore(more, again: again)?:
            let wanted = ignored.union(more).subtracting(again)
            // With more ignored, what was accepted is still accepted, though
            // less of it is compared. With less, there is something in it
            // that nobody has seen.
            if wanted.isSuperset(of: ignored) {
                let before = try drift(ignored, accepted)
                let after = try drift(wanted, [])
                let keys = Set(before.accepted.filter { $0.isUnseen != true }.map(\.key))
                let seen = after.comparison.entries.filter { keys.contains($0.id) && $0.isDifference }
                accepted = before.accepted.filter { $0.isUnseen == true } + seen.map { Self.accepted($0, in: after.comparison) }
            }
            ignored = wanted
        }
        return (drift: try drift(ignored, accepted), ignored: ignored)
    }

    /// The check to store. A decision is about a reading that was compared
    /// before, so it is no check of its own: it moves neither the number nor
    /// the time, and does not undo that a later attempt to read failed.
    private static func check(
        _ found: SchemaDrift, of reading: Reading, after last: SchemaBaseline.Check?, isDecision: Bool
    ) -> SchemaBaseline.Check {
        var check = SchemaBaseline.Check(at: isDecision ? last?.at ?? reading.schema.readAt : reading.schema.readAt)
        check.readings = (last?.readings ?? 0) + (isDecision && last != nil ? 0 : 1)
        check.revision = reading.revision
        check.problem = found.problem
        if isDecision, let earlier = last?.problem, case .failed = earlier { check.problem = earlier }
        check.finishedAt = check.problem == nil ? check.at : last?.finishedAt
        check.counted = found.counted
        check.accepted = found.accepted.filter { $0.isUnseen != true }.count
        check.isSure = found.comparison.doubts.isEmpty && found.comparison.isWholeRecord
        check.sawEverything = found.seesEverything || last?.sawEverything == true
        check.seesEverything = found.seesEverything
        return check
    }

    /// Notes that a pass could not read the schema. What the check before
    /// found stays, since nothing says that it is over.
    public func noteFailure(_ code: HarvestErrorCode, of profileID: UUID, at date: Date) throws {
        try note(.failed(code: code.rawValue), of: profileID, at: date)
    }

    func note(_ problem: SchemaBaseline.Problem, of profileID: UUID, at date: Date) throws {
        guard let baseline = try self.baseline(of: profileID) else { return }
        try write(problem, on: baseline, at: date)
    }

    /// The same after a reading that was no pass, unless another one was
    /// compared since `start`.
    public func noteFailure(_ error: any Error, since start: SchemaBaseline, at date: Date) throws {
        let code = HarvestPass.code(for: error)
        guard code != .cancelled else { return }
        try write(.failed(code: code.rawValue), on: start, onlyAfter: start.readings, at: date)
    }

    /// Notes that the schema was read again and is the one of the last check.
    /// Returns false when that check does not cover it: a pass that was
    /// stopped can have recorded something in between, and so can a version of
    /// the app that knows no baseline, which moves the time of the last pass.
    func noteUnchanged(since last: Date?, of profileID: UUID, at date: Date) throws -> Bool {
        guard let last, let baseline = try self.baseline(of: profileID) else { return false }
        let revision = try store.schemaGraphState(profileID: profileID)?.revision
        var isNoted = false
        try store.updateSchemaBaseline(profileID: profileID, id: baseline.id) { record -> SchemaDriftMove? in
            guard var check = try SchemaBaseline(record).check, check.problem == nil, let revision, check.revision == revision,
                  abs(check.at.timeIntervalSince(last)) < Self.precision else { return nil }
            check.at = date
            check.finishedAt = date
            record.checkJSON = try SchemaBaseline.json(check)
            isNoted = true
            return nil
        }
        return isNoted
    }

    /// - Parameter readings: the number of the last reading that may have been
    ///   compared, or nil when that does not matter.
    @discardableResult
    private func write(
        _ problem: SchemaBaseline.Problem, on baseline: SchemaBaseline, onlyAfter readings: Int? = nil, at date: Date
    ) throws -> SchemaBaseline? {
        let stored = try store.updateSchemaBaseline(profileID: baseline.profileID, id: baseline.id) { record -> SchemaDriftMove? in
            var check = try SchemaBaseline(record).check ?? SchemaBaseline.Check(at: date)
            if let readings, check.readings != readings { return nil }
            check.at = date
            check.problem = problem
            record.checkJSON = try SchemaBaseline.json(check)
            return nil
        }
        return try stored.map { try SchemaBaseline($0) }
    }

    // MARK: The timeline

    /// When the schema differed from its baseline, the latest first.
    public func drifts(of profileID: UUID, limit: Int = 200) throws -> [SchemaDriftRecord] {
        try store.schemaDrifts(profileID: profileID, limit: limit)
    }
}

extension SchemaSnapshot {
    /// Without the schemas that the connection does not record: a check could
    /// never tell what became of them. A database server whose schemas are its
    /// databases is compared under two names, and keeps all. Nil when nothing
    /// is left.
    fileprivate func covering(only schemas: [String]?) -> SchemaSnapshot? {
        guard let schemas, !engine.schemaIsDatabase else { return self }
        let covered = Set(schemas).intersection(limitedTo ?? schemas)
        let kept = objects.filter { object in object.key.database.map(covered.contains) ?? true }
        guard !kept.isEmpty else { return nil }
        guard kept.count < objects.count else { return self }
        var snapshot = SchemaSnapshot(
            engine: engine, version: version, readAt: readAt, schemas: covered.sorted(), objects: kept, facts: facts
        )
        snapshot.origin = origin
        snapshot.limitedTo = covered.sorted()
        return snapshot
    }
}
