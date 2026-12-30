import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryStore
import Foundation

extension WorkspaceViewModel {
    func refreshSavedDiagrams() {
        let items = activeProfileID.flatMap { id in session == nil ? nil : try? store?.savedDiagrams(profileID: id) } ?? []
        if items != savedDiagrams { savedDiagrams = items }
    }

    /// Whether a diagram can be kept: only a saved connection has a list.
    var canKeepDiagrams: Bool { store != nil && activeProfileID != nil && activeProfileID == session?.profileID }

    /// Keeps what a tab shows under a name, in a tab that takes its place.
    func keepDiagram(_ state: DiagramTabState, named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canKeepDiagrams, !name.isEmpty, var kept = state.kept() else { return }
        if let id = state.document.id {
            // It was deleted, and goes on in every window that shows it.
            if add(kept, as: id, named: name) != nil { state.document.isKeptAgain(as: kept, named: name) }
            return
        }
        kept.known = [:]
        if let current = activeDatabase(catalog: kept.catalog) { kept.database = current }
        guard let id = add(kept, named: name) else { return }
        openSavedDiagram(id)
        // A window of its own would stay without its tab.
        let earlier = WorkspaceTab.diagram(state).id
        if shownDiagram(WorkspaceTab.diagramID(ofSaved: id)) != nil, !detachedTabIDs.contains(earlier) { closeTab(id: earlier) }
    }

    private func add(_ kept: KeptDiagram, as id: UUID = UUID(), named name: String) -> UUID? {
        guard let profileID = activeProfileID, let store else { return nil }
        // Another window can have deleted the connection. The store would only
        // name the rule that the new row breaks.
        if let profiles = try? store.allProfiles(), !profiles.contains(where: { $0.id == profileID }) {
            quickActionError = DiagramText.connectionDeleted
            return nil
        }
        return changing {
            let diagram = SavedDiagram(id: id, profileID: profileID, name: name, database: kept.database, content: try JSONEncoder().encode(kept))
            try store.addDiagram(diagram)
            return diagram.id
        }
    }

    /// Lists the diagrams again after `change`, in every window, or says why
    /// it failed.
    @discardableResult
    private func changing<Result>(_ change: () throws -> Result) -> Result? {
        defer {
            refreshSavedDiagrams()
            for workspace in Self.openWorkspaces.allObjects where workspace !== self { workspace.refreshSavedDiagrams() }
        }
        do {
            return try change()
        } catch {
            quickActionError = error.localizedDescription
            return nil
        }
    }

    func openSavedDiagram(_ id: UUID) {
        guard let session, let store else { return }
        if let state = shownDiagram(WorkspaceTab.diagramID(ofSaved: id)) {
            state.wantsFocus = true
            activeTabID = WorkspaceTab.diagram(state).id
            return
        }
        DiagramDocument.open(id)?.write()
        guard let document = DiagramDocument.open(id) ?? readDiagram(id, from: store), let subject = document.subject,
              let loader = makeDiagramLoader(for: subject) else { return }
        let state = DiagramTabState(
            loader: loader, database: document.database, driver: session.config.driver, relationships: relationships(onDiagramOf: subject.catalog)
        ) { [weak self] in
            self?.joinReader(for: session)
        }
        // On MySQL the name of a table has its database, and on SQL Server the
        // diagram names the one that is read.
        state.open(document, connectedTo: activeDatabase(catalog: subject.catalog))
        openTab(.diagram(state))
        state.load()
    }

    private func readDiagram(_ id: UUID, from store: BerryStore) -> DiagramDocument? {
        guard let diagram = changing({ try store.savedDiagram(id: id) }) ?? nil else { return nil }
        guard let kept = try? JSONDecoder().decode(KeptDiagram.self, from: diagram.content), kept.format ?? 1 <= KeptDiagram.format else {
            quickActionError = DiagramText.unreadable(diagram.name)
            return nil
        }
        return DiagramDocument(id: id, name: diagram.name, kept: kept) { kept in
            try store.updateDiagram(id: id, database: kept.database, content: try JSONEncoder().encode(kept))
        }
    }

    /// The database that the tables of a diagram would be read from, where
    /// neither they nor the diagram say it. Not the name of the connection,
    /// which can be changed. Nil when it is not known.
    private func activeDatabase(catalog: String?) -> String? {
        catalog == nil && session?.config.driver != .mysql ? sessionDatabase : nil
    }

    var sessionDatabase: String? {
        session.flatMap { $0.config.database ?? $0.config.filePath.map { URL(fileURLWithPath: $0).lastPathComponent } }
    }

    func renameDiagram(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let store, changing({ try store.renameDiagram(id: id, to: name) }) != nil else { return }
        DiagramDocument.open(id)?.name = name
    }

    func duplicateDiagram(_ item: SavedDiagramItem) {
        guard let store else { return }
        DiagramDocument.open(item.id)?.write()
        changing {
            guard var diagram = try store.savedDiagram(id: item.id) else { return }
            let names = Set(savedDiagrams.map(\.name))
            let copy = DiagramText.copy(of: item.name)
            diagram.id = UUID()
            diagram.name = names.contains(copy) ? (2...).lazy.map { "\(copy) \($0)" }.first { !names.contains($0) } ?? copy : copy
            try store.addDiagram(diagram)
        }
    }

    func deleteDiagram(_ id: UUID) {
        guard let store, changing({ try store.deleteDiagram(id: id) }) != nil else { return }
        // The tab of another window stays and offers to save it again.
        DiagramDocument.open(id)?.isDeleted = true
        if let state = shownDiagram(WorkspaceTab.diagramID(ofSaved: id)) { closeWherever(WorkspaceTab.diagram(state).id) }
    }

    /// Before the tabs are dropped: a diagram is written a moment after its
    /// last change.
    func writeDiagrams() {
        for case .diagram(let state) in tabs { state.write() }
    }
}

extension DiagramText {
    static func unreadable(_ name: String) -> String {
        localized("The diagram “\(name)” cannot be read. A newer version of BerryDB may have written it. It was not changed.", berryModuleBundle)
    }

    static func copy(of name: String, bundle: Bundle = berryModuleBundle) -> String { localized("\(name) copy", bundle) }
}
