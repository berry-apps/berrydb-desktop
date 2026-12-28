import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// The named points of a saved connection, which need not be open: a
    /// server can be gone while its points are still there. A schema is named
    /// only while its connection is open.
    ///
    /// - Parameter profileID: nil for the open connection. In a window of
    ///   another database there are none then, since they are of its own.
    func schemaPointsWork(of profileID: UUID? = nil) -> SchemaPointsModel.Work {
        var work = SchemaPointsModel.Work()
        work.refusal = { [weak self] in
            guard let self, self.session != nil, profileID == nil || profileID == self.activeProfileID else { return SchemaPointText.notOpen }
            return SchemaPointText.refusal(self.manualBaseline)
        }
        work.hasConnection = { [weak self] in (profileID ?? self?.schemaProfileID) != nil }
        work.database = { [weak self] in
            let id = profileID ?? self?.schemaProfileID
            return self?.profiles.first { $0.id == id }.flatMap { SchemaCompareText.databaseName(of: $0, schema: nil) }
        }
        work.load = { [weak self] in
            guard let store = self?.store, let id = profileID ?? self?.schemaProfileID else { return [] }
            return try await offMainActor { try SchemaPoints(store: store).all(of: id) }
        }
        work.add = { [weak self] version, name, note in
            guard let self else { throw CancellationError() }
            try await self.nameSchema(version, of: profileID, name, note)
        }
        work.change = { [weak self] id, name, note in
            guard let store = self?.store else { throw CancellationError() }
            try await offMainActor { try SchemaPoints(store: store).change(id, name: name, note: note) }
        }
        work.delete = { [weak self] id in
            guard let store = self?.store else { throw CancellationError() }
            try await offMainActor { try SchemaPoints(store: store).delete(id) }
        }
        work.compare = { [weak self] point, other in self?.compareSchemas(point, with: other) }
        return work
    }

    private func nameSchema(
        _ version: SchemaPointsModel.Version, of profileID: UUID?, _ name: String, _ note: String
    ) async throws {
        guard let store else { throw SchemaBaselines.Refusal.notSaved }
        // The one that is open with its own database. It can have been lost
        // while the name was typed.
        guard let profile = profiles.first(where: { $0.id == schemaProfileID }), profileID ?? profile.id == profile.id else {
            throw SchemaSidesReader.Refusal(errorDescription: SchemaPointText.notOpen)
        }
        let points = SchemaPoints(store: store)
        let id = profile.id
        let database = SchemaCompareText.databaseName(of: profile, schema: nil)
        let snapshot: SchemaSnapshot
        switch version {
        case .present: snapshot = try await wholePresentSchema(of: profile, SchemaBaselines(store: store))
        case let .change(date): snapshot = try await offMainActor { try points.recorded(id, at: date) }
        }
        try await offMainActor {
            try Task.checkCancellation()
            try points.add(snapshot, for: id, name: name, note: note, database: database)
        }
    }

    /// Opens the comparison with the earlier one as the source, so that what
    /// came later reads as in the target.
    private func compareSchemas(_ point: SchemaPoint, with other: SchemaPoint?) {
        openTool(.compareSchemas)
        guard let model = schemaCompare else { return }
        model.cancel()
        func side(_ origin: SchemaSideOrigin) -> SchemaCompareModel.Choice { .init(profileID: point.profileID, origin: origin) }
        let ordered = [point, other].compactMap { $0 }.sorted { $0.takenAt < $1.takenAt }
        model.put(side(.point(ordered[0])), on: .source)
        model.put(side(ordered.count > 1 ? .point(ordered[1]) : .now), on: .target)
        model.compare()
    }
}
