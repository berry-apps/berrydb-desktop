import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What the screen for functions, procedures and triggers asks of the window.
extension WorkspaceViewModel {
    var routinesKey: RoutinesModel.Key {
        RoutinesModel.Key(
            sessionID: session?.id, revision: schemaStatus.revision, readings: routinesRevision,
            once: isSchemaReadOff ? productionRoutines.check.revision : 0, texts: routineTexts
        )
    }

    private var routineTexts: RoutinesModel.Texts {
        if isSchemaReadOff { return .production }
        return openProfile?.keepsRoutineTexts == false ? .notKept : .kept
    }

    /// Whether the server tells more about a single routine than its list and
    /// its text do.
    var canReadRoutineDetails: Bool { session?.connection.introspector is any RoutineDetailReading }

    /// What the screen offers on a production database. Nil elsewhere, and
    /// where another connection would not see the same database.
    var productionRoutinesOffer: ProductionRoutinesOffer? {
        guard intelligenceEntitled, schemaStatus.situation == .production, let session, !session.hasPrivateDatabase,
              session.connection.introspector is any RoutineReading else { return nil }
        return ProductionRoutinesOffer(
            routines: productionRoutines, driver: session.config.driver, hasDetails: canReadRoutineDetails
        )
    }

    func makeRoutinesModel() -> RoutinesModel {
        var work = RoutinesModel.Work()
        work.load = { [weak self] in
            guard let self else { return nil }
            // A copy from before the connection was marked as production is
            // not what the database has now.
            if self.isSchemaReadOff { return self.session.flatMap { self.productionRoutines.catalog(of: $0.id) } }
            return try await self.storedRoutines()
        }
        work.readRest = { [weak self] routines, progress in
            await self?.readRoutineDetails(of: routines, progress: progress) ?? .notNeeded
        }
        work.hits = { [weak self] needle in
            guard let self else { return nil }
            if self.isSchemaReadOff {
                let catalog = self.session.flatMap { self.productionRoutines.catalog(of: $0.id) }
                return catalog.map { RoutineSearch.hits(for: needle, in: $0) }
            }
            guard let store = self.store, let profileID = self.schemaProfileID else { return nil }
            return RoutineSearch.hits(for: needle, in: store, profileID: profileID)
        }
        work.deletedContent = { [weak self] in
            guard let store = self?.store else { return nil }
            return try await offMainActor { try store.deletedContent() }
        }
        work.rewriteFile = { [weak self] in
            guard let store = self?.store else { return false }
            return try await offMainActor { try store.rewriteFile() }
        }
        return RoutinesModel(work: work)
    }

    func makeProductionRoutines() -> ProductionRoutines {
        ProductionRoutines { [weak self] request, progress in
            guard let self, self.productionRoutinesOffer != nil, let session = self.session else { throw CancellationError() }
            let catalog = try await SessionCatalog.reading(session, inOneScope: false) { catalog -> RoutineCatalog in
                switch request {
                case .all(let details):
                    try await RoutineCatalog.read(on: catalog, scope: .allUserSchemas, details: details, progress: progress)
                case .rest(let known): try await known.addingDetails(on: catalog, progress: progress)
                }
            }
            guard self.session?.id == session.id else { throw CancellationError() }
            return (session.id, catalog)
        }
    }

    /// Opens the page of a routine. One that the sidebar does not list has a
    /// page too, and that says when the server does not list it either.
    ///
    /// - Parameter object: the one whose page names the routine, which is then
    ///   in the same database.
    func openRoutine(_ id: RoutineID, beside object: SchemaObject? = nil) {
        let listed = objects.first { other in
            id.isListed(as: other) && (object.map { $0.catalog == other.catalog } ?? isOfProfileDatabase(other))
        }
        let kind: SchemaObjectKind = switch id.kind {
        case .function, .aggregate: .function
        case .procedure: .procedure
        case .trigger: .trigger
        }
        let shown = listed ?? SchemaObject(kind: kind, name: id.name, database: id.database, catalog: object?.catalog)
        showObject(shown, at: .overview, routine: id)
    }
}
