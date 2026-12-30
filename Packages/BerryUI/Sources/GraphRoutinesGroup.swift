import BerryCore
import BerryDriverKit
import BerryGraph
import SwiftUI

/// The functions, procedures and triggers that use one table or view of Graph
/// Explorer, or why they are not known.
struct GraphRoutines: Sendable {
    let object: SchemaObject
    let driver: DriverID
    let stored: StoredRoutines<RoutineCatalog.TableUse>
    /// The rows of the list.
    let listed: StoredRoutines<TableRoutines>

    /// Not for the main thread.
    init(_ stored: StoredRoutines<RoutineCatalog.TableUse>, of object: SchemaObject, on driver: DriverID) {
        self.object = object
        self.driver = driver
        self.stored = stored
        listed = switch stored {
        case .read(let use): .read(TableRoutines(use, on: object.ref))
        case .notRead(let status): .notRead(status)
        case .schemaNotRead: .schemaNotRead
        case .unreadable: .unreadable
        }
    }
}

/// Where Graph Explorer has them from, and what a click on one does.
struct GraphRoutinesSource {
    /// Changes when what is stored can be another.
    let key: WorkspaceViewModel.ObjectRoutinesKey?
    var reading = RoutineReadingNotice()
    var isUsable = true
    /// By node id. Nil where there is nothing to say.
    let load: (String) async -> GraphRoutines?
    let onAction: (ObjectAction, SchemaObject) -> Void
}

/// The list as the page of the table has it, on a card of Graph Explorer.
struct GraphRoutinesGroup: View {
    /// Nil while they are being read from the store.
    let routines: GraphRoutines?
    let source: GraphRoutinesSource

    @State private var width: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let routines {
                TableRoutinesSection(
                    stored: routines.listed, object: routines.object, driver: routines.driver,
                    // The card has its margin around it already.
                    widths: ObjectListWidths(total: width + 2 * ObjectListWidths.margin), isUsable: source.isUsable, reading: source.reading
                ) { source.onAction($0, routines.object) }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .bentoCard()
    }
}

extension WorkspaceViewModel {
    /// Nil on an engine without functions, procedures and triggers.
    var graphRoutinesSource: GraphRoutinesSource? {
        guard let session, session.connection.introspector is any RoutineReading else { return nil }
        return GraphRoutinesSource(
            key: routinesKey(ofObject: ""), reading: routineReadingNotice, isUsable: !isConnectionLost,
            load: { [weak self] in await self?.graphRoutines(ofNode: $0) },
            onAction: { [weak self] action, object in self?.performOnRoutines(action, beside: object) }
        )
    }

    func graphRoutines(ofNode id: String) async -> GraphRoutines? {
        guard let driver = session?.config.driver, let node = await graphObjects().first(where: { $0.id == id }) else { return nil }
        let object = listedObject(node.key) ?? SchemaObject(kind: node.isView ? .view : .table, name: node.name, database: node.database)
        guard let stored = await routinesUsing(object) else { return nil }
        return try? await offMainActor { GraphRoutines(stored, of: object, on: driver) }
    }
}
