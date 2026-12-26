import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// How the rows are found that `key`, a foreign key of `object`, can refer
    /// to. They are read on a connection beside the session's, so that a
    /// search neither waits for a statement of the user nor touches the user's
    /// transaction.
    func referenceSource(of key: ForeignKeyInfo, in object: SchemaObject) -> ReferenceSource? {
        guard let session, let catalog else { return nil }
        let router = planRouter, store = store, profileID = activeProfileID
        return ReferenceSource(
            tableName: key.referencedTable,
            table: { try await catalog.referencedTable(by: key.column, of: object.ref) },
            rows: { try await $0.rows(matching: $1, current: $2, showing: $3, on: session, through: router) },
            chosenColumns: { table in
                guard let profileID else { return nil }
                return try? store?.referenceColumns(profileID: profileID, of: table.table)
            },
            choose: { table, columns in
                guard let profileID else { return }
                // Without a place to keep it, the choice holds for this list.
                try? store?.setReferenceColumns(columns, profileID: profileID, of: table.table)
            },
            hasOpenTransaction: { SessionStateTracker.shared.state(for: session.id).hasOpenTransaction },
            schema: object.database
        )
    }
}
