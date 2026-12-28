import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// Why the open connection is not checked against its baseline by itself,
    /// or nil when every reading of its schema does that.
    var manualBaseline: SchemaBaselineModel.Manual? {
        guard let session, SchemaSnapshot.Engine(driver: session.config.driver) != nil else { return .notCovered }
        guard session.profileID != nil, store != nil else { return .unsaved }
        guard schemaProfileID != nil else { return .otherDatabase }
        guard intelligenceEntitled else { return .noLicence }
        return isSchemaReadOff ? .production : nil
    }

    /// Reads what is stored about the baseline of the open connection, which
    /// is little: neither the copy nor the recorded schema. What was shown
    /// stays when the store does not answer, and the error is returned.
    @discardableResult
    func reloadSchemaBaseline() async -> (any Error)? {
        guard let store, let profileID = session?.profileID, schemaProfileID == profileID else {
            (pinnedSchema, isBaselineUnreadable, schemaDrifts) = (nil, false, [])
            return nil
        }
        typealias Found = (baseline: Result<SchemaBaseline?, any Error>, drifts: [SchemaDriftRecord]?)
        let found = await Task.detached(priority: .userInitiated) { () -> Found in
            let baselines = SchemaBaselines(store: store)
            let drifts = try? baselines.drifts(of: profileID)
            return (baseline: Result { try baselines.baseline(of: profileID) }, drifts: drifts)
        }.value
        guard schemaProfileID == profileID else { return nil }
        if let drifts = found.drifts { schemaDrifts = drifts }
        switch found.baseline {
        case let .success(baseline):
            (pinnedSchema, isBaselineUnreadable) = (baseline, false)
            return nil
        case let .failure(error):
            if case SchemaBaselines.Refusal.unreadable = error { (pinnedSchema, isBaselineUnreadable) = (nil, true) }
            return error
        }
    }

    /// A pass compared the schema with the baseline.
    func noteBaselineChecked(_ profileID: UUID) async {
        guard schemaProfileID == profileID, session?.profileID == profileID else { return }
        await reloadSchemaStatus()
        await reloadSchemaBaseline()
        // While it pins or checks, the screen lists the differences itself.
        if let schemaBaselineScreen, !schemaBaselineScreen.isBusy { await schemaBaselineScreen.refresh() }
    }

    func makeSchemaBaselineScreen() -> SchemaBaselineModel {
        guard let store, let profile = profiles.first(where: { $0.id == schemaProfileID }), session?.profileID == profile.id else {
            return SchemaBaselineModel(profile: nil, work: SchemaBaselineModel.Work(manual: { [weak self] in self?.manualBaseline ?? .notCovered }))
        }
        let baselines = SchemaBaselines(store: store)
        let id = profile.id
        var work = SchemaBaselineModel.Work()
        work.manual = { [weak self] in self?.manualBaseline }
        work.version = { [weak self] in [self?.schemaStatus.revision ?? 0, self?.rulesRevision ?? 0] }
        work.load = { [weak self] in
            if let failure = await self?.reloadSchemaBaseline() { throw failure }
            return self?.pinnedSchema
        }
        work.copy = { baseline in
            try await Self.away { try SchemaSideFile(name: L("Baseline"), data: baselines.copy(of: baseline)) }
        }
        work.recorded = { engine in try await Self.away { try baselines.recorded(id, beside: engine) } }
        work.pin = { [weak self] origin in
            guard let self else { throw CancellationError() }
            return try await self.pinSchema(origin, for: profile, baselines)
        }
        work.check = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.checkSchema(of: profile, baselines)
        }
        work.decide = { [weak self] baseline, decision, shown in
            let isRecorded = self?.manualBaseline == nil
            let found = try await Self.away { () throws -> SchemaBaseline? in
                let chosen = decision()
                guard isRecorded else { return try baselines.check(shown, since: baseline, deciding: chosen, at: Date()) }
                // What was shown can be older than the last pass by now.
                return try baselines.checkRecorded(id, of: baseline.id, deciding: chosen, at: Date())
            }
            await self?.reloadSchemaBaseline()
            return found
        }
        work.remove = { [weak self] in
            try await Self.away { try baselines.remove(of: id, at: Date()) }
            await self?.reloadSchemaBaseline()
        }
        work.span = { try? await Self.away { try RecordedSchemaReader(store: store).span(profileID: id) } }
        work.others = { [weak self] in
            let engine = profile.driver.flatMap { SchemaSnapshot.Engine(driver: $0) }
            return (self?.profiles ?? []).filter { other in
                other.id != id && engine != nil && other.driver.flatMap { SchemaSnapshot.Engine(driver: $0) } == engine
            }
        }
        return SchemaBaselineModel(profile: profile, work: work)
    }

    /// Comparing two schemas and reading a copy take long for a large one.
    nonisolated static func away<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let running = Task.detached(priority: .userInitiated) { try work() }
        return try await withTaskCancellationHandler { try await running.value } onCancel: { running.cancel() }
    }

    // MARK: Pinning

    private func pinSchema(
        _ origin: SchemaBaselineModel.Origin, for profile: ConnectionProfile, _ baselines: SchemaBaselines
    ) async throws -> SchemaBaselineModel.Answer {
        let id = profile.id
        let isRecorded = manualBaseline == nil
        let source: SchemaBaseline.Source
        let snapshot: SchemaSnapshot
        // The schema of this connection as it was read for it.
        var read: SchemaSnapshot?
        switch origin {
        case .now:
            snapshot = try await wholePresentSchema(of: profile, baselines)
            if !isRecorded { read = snapshot }
            source = .now
        case let .recorded(date):
            guard let store, let driver = profile.driver else { throw CancellationError() }
            snapshot = try await Self.away { try RecordedSchemaReader(store: store).read(profileID: id, driver: driver, at: date, schemas: nil) }
            source = .recorded
        case let .file(file):
            snapshot = file.snapshot
            source = .file(name: file.name)
        case let .connection(otherID):
            guard let other = profiles.first(where: { $0.id == otherID }) else { throw CancellationError() }
            snapshot = try await presentSchema(of: other)
            // Without what tells it from another one of that name: this stays
            // when the connection is deleted, and hosts and accounts go then.
            source = .connection(name: other.name)
        }
        // Before the baseline is replaced, so that one without a first check
        // is not left behind when the server cannot be read.
        if !isRecorded, read == nil { read = try await presentSchema(of: profile) }
        try Task.checkCancellation()
        let present = read
        let pinned = try await Self.away { () throws -> SchemaBaseline? in
            let baseline = try baselines.pin(snapshot, from: source, for: id, current: present?.engine, at: Date())
            if let present { return try baselines.check(present, since: baseline, at: Date()) }
            do {
                return try baselines.checkRecorded(id, of: baseline.id, at: Date())
            } catch RecordedSchemaReader.Refusal.nothingRecorded {
                return baseline
            }
        }
        await reloadSchemaBaseline()
        // Nothing was recorded yet to check it against.
        if isRecorded, pinned?.check == nil { return try await checkSchema(of: profile, baselines) }
        return SchemaBaselineModel.Answer(baseline: pinned, read: read)
    }

    /// The schema of the open connection for a copy that is kept: after a pass
    /// that read all of it, or read once where no pass runs.
    func wholePresentSchema(of profile: ConnectionProfile, _ baselines: SchemaBaselines) async throws -> SchemaSnapshot {
        guard manualBaseline == nil else { return try await presentSchema(of: profile) }
        let id = profile.id
        await readRecordedSchema(of: id)
        guard let harvestCoordinator else { throw CancellationError() }
        // Another window can have begun a pass, which writes the schema step by
        // step.
        return try await harvestCoordinator.betweenPasses(of: id) { try baselines.recordedWhole(id) }
    }

    // MARK: Checking

    /// On a connection whose schema is recorded, a pass does it. Otherwise the
    /// schema is read once on a connection of its own and not stored.
    private func checkSchema(of profile: ConnectionProfile, _ baselines: SchemaBaselines) async throws -> SchemaBaselineModel.Answer {
        let id = profile.id
        guard manualBaseline != nil else {
            await readRecordedSchema(of: id)
            try Task.checkCancellation()
            return SchemaBaselineModel.Answer(baseline: pinnedSchema)
        }
        // As it is now: another window can have checked it since.
        guard let start = try await Self.away({ try baselines.baseline(of: id) }) else { throw SchemaBaselines.Refusal.replaced }
        let read: SchemaSnapshot
        do {
            read = try await presentSchema(of: profile)
        } catch {
            let cause = (error as? SchemaSidesReader.SideFailure)?.error ?? error
            if !(error is CancellationError) { try? await Self.away { try baselines.noteFailure(cause, since: start, at: Date()) } }
            await reloadSchemaBaseline()
            throw error
        }
        let found = try await Self.away { try baselines.check(read, since: start, at: Date()) }
        await reloadSchemaBaseline()
        return SchemaBaselineModel.Answer(baseline: found, read: read)
    }

    /// Runs a pass to its end, with the rules it reads after its outcome.
    private func readRecordedSchema(of profileID: UUID) async {
        await harvestGraphNow(reason: .userAction)
        await harvestCoordinator?.waitUntilIdle(profileID: profileID)
        await reloadSchemaStatus()
        await reloadSchemaBaseline()
    }

    private func presentSchema(of profile: ConnectionProfile) async throws -> SchemaSnapshot {
        try await presentSchema(on: SchemaCompareModel.Side(profile: profile, schema: nil, label: profile.name))
    }
}
