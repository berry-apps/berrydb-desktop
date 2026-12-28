import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    func makeSchemaSideSources() -> SchemaSideSources {
        SchemaSideSources(
            span: { [weak self] id in
                guard let store = self?.store else { return nil }
                return await Task.detached { try? RecordedSchemaReader(store: store).span(profileID: id) }.value
            },
            points: { [weak self] id in
                guard let store = self?.store else { return [] }
                return await Task.detached { (try? SchemaPoints(store: store).all(of: id)) ?? [] }.value
            },
            saver: SchemaFileSaver(read: { [weak self] side in
                guard let self else { throw CancellationError() }
                return try await self.presentSchema(on: side)
            })
        )
    }

    /// Reads one connection as its server has it, also in the form of the
    /// history: the snapshot is kept, and compared with others later.
    func presentSchema(on side: SchemaCompareModel.Side) async throws -> SchemaSnapshot {
        let one = try await reading(side, as: .source)
        let reader = SchemaSidesReader(manager: connectionManager)
        let answers = try await reader.read([.source: one], readsListed: true, report: { _, _ in })
        guard let snapshot = answers[.source] else { throw CancellationError() }
        return snapshot
    }

    /// Reads the sides that are a server, and only those over a connection.
    /// A file or a named point that does not have what was chosen is refused
    /// before that. The past comes last: a history that does not know whether
    /// its server was MySQL or MariaDB takes the word of the other side.
    func readSchemas(
        _ sides: [SchemaComparison.Side: SchemaCompareModel.Side], report: @escaping SchemaCompareModel.Report
    ) async throws -> (source: SchemaSnapshot, target: SchemaSnapshot) {
        var found: [SchemaComparison.Side: SchemaSnapshot] = [:]
        for (place, side) in sides {
            guard let file = side.origin.file else { continue }
            do { found[place] = try file.snapshot.limited(to: side.schemas) } catch { throw Self.refusal(error, on: place) }
        }
        for (place, side) in sides {
            guard let point = side.origin.point else { continue }
            let schemas = side.schemas
            found[place] = try await stored(on: place) { store in
                do {
                    return try SchemaPoints(store: store).schema(of: point.id).limited(to: schemas)
                } catch let error as SchemaFile.Failure {
                    throw SchemaSidesReader.Refusal(errorDescription: SchemaPointText.unreadable(error))
                }
            }
        }
        var live: [SchemaComparison.Side: SchemaSidesReader.Side] = [:]
        for place in SchemaComparison.Side.allCases {
            guard let side = sides[place], side.origin == .now else { continue }
            live[place] = try await reading(side, as: place)
        }
        if !live.isEmpty {
            let reader = SchemaSidesReader(manager: connectionManager)
            let hasPast = sides.values.contains { $0.origin.date != nil || $0.origin.point != nil }
            let answers = try await reader.read(live, readsListed: hasPast, report: report)
            for (place, snapshot) in answers { found[place] = snapshot }
        }
        let past = SchemaComparison.Side.allCases.filter { sides[$0]?.origin.date != nil }
        for place in past {
            guard let side = sides[place] else { continue }
            found[place] = try await recorded(side, as: place, beside: found.values.first?.engine)
        }
        // The first of two histories was read without a word of the second.
        if past.count == 2, let first = past.first, let side = sides[first], let one = found[.source], let other = found[.target],
           one.engine != other.engine {
            found[first] = try await recorded(side, as: first, beside: other.engine)
        }
        guard let source = found[.source], let target = found[.target] else { throw CancellationError() }
        return (source: source, target: target)
    }

    private func recorded(
        _ side: SchemaCompareModel.Side, as place: SchemaComparison.Side, beside engine: SchemaSnapshot.Engine?
    ) async throws -> SchemaSnapshot {
        guard let profile = side.profile, let driver = profile.driver, let date = side.origin.date else { throw CancellationError() }
        let (id, schemas) = (profile.id, side.schemas)
        return try await stored(on: place) { store in
            try RecordedSchemaReader(store: store).read(profileID: id, driver: driver, at: date, schemas: schemas, counterpart: engine)
        }
    }

    /// Reads a side that BerryDB has kept, away from the main actor.
    private func stored(
        on place: SchemaComparison.Side, _ read: @escaping @Sendable (BerryStore) throws -> SchemaSnapshot
    ) async throws -> SchemaSnapshot {
        guard let store else {
            let refusal = SchemaSidesReader.Refusal(errorDescription: L("BerryDB could not open its own database, so the past cannot be read."))
            throw SchemaSidesReader.SideFailure(side: place, error: refusal)
        }
        let reading = Task.detached { try read(store) }
        do {
            return try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.refusal(error, on: place)
        }
    }

    private static func refusal(_ error: any Error, on place: SchemaComparison.Side) -> SchemaSidesReader.SideFailure {
        .init(side: place, error: SchemaSidesReader.Refusal(errorDescription: SchemaCompareText.reason(error)))
    }
}
