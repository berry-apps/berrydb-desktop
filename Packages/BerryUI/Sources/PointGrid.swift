import AppKit
import BerryDataSourceKit

/// What `DocumentGridView` adds for the points of a vector store: a column
/// for each vector, and what can be done with one.
struct PointGrid {
    /// The field of a document that holds all of its vectors.
    static let key = "vector"

    let fields: [VectorField]
    let onFindSimilar: (PointID, VectorField) -> Void
    let onCopyVector: (BerryDocument, VectorField) -> Void
    /// What the tab calls the control that reads the vectors.
    var loadingControl = L("Load Vectors")

    static func title(of field: VectorField) -> String { field.name ?? key }

    /// Nil when the point was read without its vectors.
    static func text(of field: VectorField, in document: BerryDocument) -> String? {
        guard document[key] != nil else { return nil }
        guard let vector = document.storedVector(field) else { return BerryDocument.null.gridCellString }
        return VectorQuery.Target(vector)?.preview ?? vector.gridCellString
    }

    /// The items for `field`, or for each vector when the click was on
    /// another column.
    @MainActor
    func menuItems(for document: BerryDocument, field: VectorField?) -> [NSMenuItem] {
        guard let id = PointID(document["id"] ?? .null) else { return [] }
        let offered = field.map { [$0] } ?? fields
        let find = menuItem(L("Find Similar"), offered) { onFindSimilar(id, $0) }
        let copy = menuItem(L("Copy Vector"), offered) { onCopyVector(document, $0) }
        return [find, copy].compactMap { $0 }
    }

    @MainActor
    private func menuItem(
        _ title: String, _ fields: [VectorField], _ perform: @escaping (VectorField) -> Void
    ) -> NSMenuItem? {
        guard let first = fields.first else { return nil }
        if fields.count == 1 {
            let full = first.name.map { "\(title): \($0)" } ?? title
            return ActionMenuItem(full, key: "", isEnabled: true) { perform(first) }
        }
        let submenu = NSMenu()
        for field in fields {
            submenu.addItem(ActionMenuItem(field.summary, key: "", isEnabled: true) { perform(field) })
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    /// Puts the whole vector on the clipboard as JSON, reading it when the
    /// grid has the point without it. Nil when that worked, else why not.
    @MainActor
    static func copy(
        _ field: VectorField, of document: BerryDocument, in collection: String, on connection: any DataSourceConnection,
        to pasteboard: NSPasteboard = .general
    ) async -> String? {
        guard let store = connection as? any VectorSearching else { return PointProblem.noVector.localizedDescription }
        do {
            let whole = try await store.whole(document, in: collection)
            guard let value = whole.storedVector(field), let vector = VectorQuery.Target(value) else { throw PointProblem.noVector }
            GridCopy.write(QdrantQueryScript.text(of: vector), formulaProtected: false, to: pasteboard)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

enum PointProblem: LocalizedError {
    case gone
    case noVector
    case vectorsNotRead
    case vectorUnreadable
    case hasOtherParts

    /// Why saving `edited` would leave out a part of it without an error; nil
    /// when all of it is saved. `opened` is nil for a new point.
    init?(saving edited: BerryDocument, over opened: BerryDocument?) {
        if let opened, opened[PointGrid.key] == nil {
            self = .vectorsNotRead
            return
        }
        switch edited[PointGrid.key] {
        case .vector?, .array?, .object?: break
        default:
            self = .vectorUnreadable
            return
        }
        let isPayload = switch edited["payload"] {
        case .object?, .null?, nil: true
        default: false
        }
        let parts: Set<String> = ["id", "score", "payload", PointGrid.key]
        let keepsID = opened == nil || edited["id"] == nil || edited["id"] == opened?["id"]
        guard case .object(let fields) = edited, isPayload, keepsID, fields.allSatisfy({ parts.contains($0.0) }) else {
            self = .hasOtherParts
            return
        }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .gone: L("This point is no longer in the collection.")
        case .noVector: L("This point has no such vector.")
        case .vectorsNotRead:
            L("The vectors of this point were not read, so nothing was saved. Close this window and open the point again.")
        case .vectorUnreadable:
            L("The vector of this point is missing or cannot be read, so nothing was saved. Restore it, or close this window and open the point again.")
        case .hasOtherParts:
            L("Besides its id, which stays as it is, a point has a vector and a payload, and the payload is a JSON object. Put other fields into the payload. Nothing was saved.")
        }
    }
}

extension VectorSearching {
    /// `document` with its vectors, which are read when it came without them.
    func whole(_ document: BerryDocument, in collection: String) async throws -> BerryDocument {
        if document[PointGrid.key] != nil { return document }
        guard let id = PointID(document["id"] ?? .null) else { throw PointProblem.gone }
        guard let found = try await point(id, in: collection) else { throw PointProblem.gone }
        return found
    }
}

extension BerryDocument {
    /// The vector of a point. Beside sparse vectors the one without a name is
    /// under an empty one
    /// (https://github.com/qdrant/qdrant/blob/v1.10.1/lib/segment/src/data_types/vectors.rs#L186).
    fileprivate func storedVector(_ field: VectorField) -> BerryDocument? {
        guard let vectors = self[PointGrid.key] else { return nil }
        if case .object = vectors { return vectors[field.name ?? ""] }
        return field.name == nil ? vectors : nil
    }
}

extension VectorQuery.Target {
    /// From a document that the driver made of a stored vector.
    init?(_ document: BerryDocument) {
        switch document {
        case .vector(let numbers):
            self = .dense(numbers)
        case .array(let items):
            var rows: [[Float]] = []
            for item in items {
                guard case .vector(let row) = item else { return nil }
                rows.append(row)
            }
            self = .multi(rows)
        case .object:
            guard case .array(let items)? = document["indices"], case .vector(let values)? = document["values"] else { return nil }
            var indices: [UInt32] = []
            for item in items {
                guard case .int(let number) = item, let index = UInt32(exactly: number) else { return nil }
                indices.append(index)
            }
            self = .sparse(indices: indices, values: values)
        default:
            return nil
        }
    }

    /// The first numbers, and how many there are.
    var preview: String {
        switch self {
        case .dense(let numbers):
            return "\(Self.beginning(of: numbers)) (\(numbers.count))"
        case .multi(let rows):
            return "\(rows.count) × \(Self.beginning(of: rows.first ?? [])) (\(rows.first?.count ?? 0))"
        case .sparse(let indices, let values):
            let pairs = zip(indices, values).prefix(3).map { "\($0): \(Self.short($1))" }
            let rest = values.count > 3 ? ", …" : ""
            return "{\(pairs.joined(separator: ", "))\(rest)} (\(values.count))"
        case .point(let id):
            return id.text
        }
    }

    private static func beginning(of numbers: [Float]) -> String {
        let shown = numbers.prefix(3).map { short($0) }.joined(separator: ", ")
        return numbers.count > 3 ? "[\(shown), …]" : "[\(shown)]"
    }

    private static func short(_ number: Float) -> String { String(format: "%.4g", Double(number)) }
}

extension WorkspaceViewModel {
    /// Opens the search for the points like `id` in a query tab and runs it,
    /// which only reads.
    func findSimilar(to id: PointID, by field: VectorField, in collection: String) {
        guard let dataSourceSession else { return }
        newQdrantQueryTab(
            rawJSON: QdrantQueryScript.similar(to: id, by: field, in: collection), title: L("Similar to \(id.text)")
        )
        // Not `activeTab`: the new one can be in a window of its own.
        guard case .qdrantQuery(let state)? = tabs.last else { return }
        state.run(session: dataSourceSession, applyWrites: { [weak self] changes in
            guard let self else { return DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) }
            return await self.applyDataSourceWrites(changes)
        })
    }
}
