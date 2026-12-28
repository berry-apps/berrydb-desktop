import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// The named points of the open connection. In a window of another
    /// database there are none, since they are of its own.
    func schemaPointsWork() -> SchemaPointsModel.Work {
        var work = SchemaPointsModel.Work()
        work.refusal = { [weak self] in SchemaPointText.refusal(self?.manualBaseline) }
        work.database = { [weak self] in self?.ownProfile.flatMap { SchemaCompareText.databaseName(of: $0, schema: nil) } }
        work.load = { [weak self] in
            guard let store = self?.store, let id = self?.schemaProfileID else { return [] }
            return try await Self.away { try SchemaPoints(store: store).all(of: id) }
        }
        work.add = { [weak self] version, name, note in
            guard let self else { throw CancellationError() }
            try await self.nameSchema(version, name, note)
        }
        work.change = { [weak self] id, name, note in
            guard let store = self?.store else { throw CancellationError() }
            try await Self.away { try SchemaPoints(store: store).change(id, name: name, note: note) }
        }
        work.delete = { [weak self] id in
            guard let store = self?.store else { throw CancellationError() }
            try await Self.away { try SchemaPoints(store: store).delete(id) }
        }
        work.compare = { [weak self] point, other in self?.compareSchemas(point, with: other) }
        return work
    }

    /// The saved connection that is open with its own database.
    private var ownProfile: ConnectionProfile? { profiles.first { $0.id == schemaProfileID } }

    private func nameSchema(_ version: SchemaPointsModel.Version, _ name: String, _ note: String) async throws {
        guard let store, let profile = ownProfile else { throw SchemaBaselines.Refusal.notSaved }
        let points = SchemaPoints(store: store)
        let id = profile.id
        let database = SchemaCompareText.databaseName(of: profile, schema: nil)
        let snapshot: SchemaSnapshot
        switch version {
        case .present: snapshot = try await wholePresentSchema(of: profile, SchemaBaselines(store: store))
        case let .change(date): snapshot = try await Self.away { try points.recorded(id, at: date) }
        }
        try await Self.away {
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
