import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What the given names of the lists were read for.
struct GivenNamesSource: Equatable {
    let profileID: UUID
    let catalog: String?
    let objects: [SchemaObject]
}

extension SchemaAnnotation {
    /// Whether the lists show it as the name of its table or view: somebody
    /// confirmed or typed it. A name that a person typed becomes a suggestion
    /// when another table may be the one it was meant for.
    fileprivate var isGivenName: Bool {
        guard field == .displayName, place.column == nil, !value.isEmpty else { return false }
        return state == .confirmed || (source == .person && state != .suggested)
    }
}

extension ObjectSearch {
    /// - Parameter objects: the tables and views of a list.
    /// - Parameter collation: of the database, as for `SchemaAnnotations`.
    static func givenNames(
        in entries: [SchemaAnnotation], of objects: [SchemaObject], engine: SchemaSnapshot.Engine, collation: String?
    ) -> [SchemaObject: GivenName] {
        let names = entries.filter(\.isGivenName)
        guard !names.isEmpty else { return [:] }
        let keys = objects.map { SchemaObjectKey($0) }
        let listed = Dictionary(zip(keys, objects), uniquingKeysWith: { first, _ in first })
        let schema = WorkspaceViewModel.schema(of: keys, checked: nil, engine: engine, collation: collation)
        var given: [SchemaObject: GivenName] = [:]
        for entry in schema.placing(names).here {
            if let object = listed[entry.place.object] { given[object] = GivenName(entry.value) }
        }
        return given
    }
}

/// Reads from the store which names the lists show for `objects`.
struct GivenNamesReader: Sendable {
    let store: BerryStore
    let profileID: UUID
    let catalog: String?
    let engine: SchemaSnapshot.Engine
    let objects: [SchemaObject]

    /// Of a collation that takes two cases of a name for one.
    private static let ignoringCase = "Latin1_General_CI_AS"

    /// - Parameter collation: the one that is known.
    /// - Parameter ask: gives the collation of a database on SQL Server. It is
    ///   asked only when a name differs from its table in case alone. Without
    ///   an answer, names count as they are written.
    func names(
        collation: String?, asking ask: @MainActor () async -> String?
    ) async throws -> [SchemaObject: ObjectSearch.GivenName] {
        let written = try await offMainActor { try names(under: collation) }
        guard engine == .sqlserver, collation == nil else { return written }
        let possible = try await offMainActor { try names(under: Self.ignoringCase) }
        guard possible != written, let answer = await ask() else { return written }
        return try await offMainActor { try names(under: answer) }
    }

    private func names(under collation: String?) throws -> [SchemaObject: ObjectSearch.GivenName] {
        let names = SchemaAnnotations(store: store, profileID: profileID, catalog: catalog, engine: engine, collation: collation)
        return ObjectSearch.givenNames(in: try names.all(), of: objects, engine: engine, collation: collation)
    }
}

/// The names of tables and views that the sidebar and Quick Open show beside
/// those of the database.
extension WorkspaceViewModel {
    /// Reads them for the listed tables, unless that was done for this list.
    ///
    /// - Parameter again: after a name changed.
    func readGivenNames(again: Bool = false) {
        let listed = objects.filter(\.kind.isRelational)
        guard !listed.isEmpty, let target = annotationTarget(in: nil) else { return forgetGivenNames() }
        let source = GivenNamesSource(profileID: target.profile.id, catalog: target.catalog, objects: listed)
        guard again || source != givenNamesSource else { return }
        if source.profileID != givenNamesSource?.profileID || source.catalog != givenNamesSource?.catalog { forgetGivenNames() }
        givenNamesSource = source
        givenNamesReading?.cancel()
        givenNamesReading = Task { [weak self] in
            do {
                guard let given = try await self?.givenNames(of: listed, target), !Task.isCancelled, let self else { return }
                if self.nameSearch.given != given { self.nameSearch.given = given }
            } catch {
                // The next refresh of the list tries it again.
                if !Task.isCancelled { self?.givenNamesSource = nil }
            }
        }
    }

    func forgetGivenNames() {
        givenNamesReading?.cancel()
        givenNamesReading = nil
        givenNamesSource = nil
        if !nameSearch.given.isEmpty { nameSearch.given = [:] }
    }

    private func givenNames(of objects: [SchemaObject], _ target: AnnotationTarget) async throws -> [SchemaObject: ObjectSearch.GivenName] {
        guard let open = await openAnnotations(target, exactly: false, readsCollation: false) else { return [:] }
        let reader = GivenNamesReader(
            store: target.store, profileID: target.profile.id, catalog: target.catalog, engine: open.engine, objects: objects
        )
        return try await reader.names(collation: open.collation) {
            // Nobody asked for a reading, so production is left alone.
            guard !isSchemaReadOff else { return nil }
            return await openAnnotations(target, exactly: false)?.collation
        }
    }
}
