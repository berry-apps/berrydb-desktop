import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// The recorded numbers of a table, or why there are none. Nil for what is
    /// no table, and without the feature that records them.
    func history(of object: SchemaObject) async -> ObjectHistory? {
        guard intelligenceEntitled, object.kind == .table, let session, let store else { return nil }
        guard StatsHarvester.reads(session.config.driver) else { return .notCovered(engine: session.driverDisplayName) }
        guard !isSchemaReadOff else { return .production }
        guard let profileID = session.profileID else { return .unsaved }
        guard canHaveHistory(object), let place = graphPlace else { return .otherDatabase }
        return await Self.recordedHistory(of: object, profileID: profileID, place: place, in: store)
    }

    nonisolated static func recordedHistory(
        of object: SchemaObject, profileID: UUID, place: String, in store: BerryStore
    ) async -> ObjectHistory {
        let read = try? await offMainActor { () -> ObjectHistory in
            let reader = GraphReader(store: store)
            if let selected = try reader.state(profileID: profileID).selectedSchemas, !selected.contains(object.database ?? "") {
                return .schemaNotRead
            }
            return .recorded(try reader.history(profileID: profileID, place: place, database: object.database, name: object.name))
        }
        return read ?? .unreadable
    }
}
