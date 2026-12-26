import BerryAI
import BerryCore
import BerryDriverKit
import Foundation

/// The one place that decides what each kind of tab says. None of the
/// switches has a `default`, so a new kind does not compile until it has an
/// answer here.
extension WorkspaceViewModel {
    /// What `tab` shows. It is made of what the app holds: nothing is asked
    /// of the database, and nothing on the screen moves.
    func facts(of tab: WorkspaceTab, _ reader: TabReader) -> TabFacts {
        switch tab {
        case .table(let state): return TabFacts(state, reader)
        case .editor(let document): return TabFacts(document, reader)
        case .tool(let kind): return facts(of: kind, reader)
        case .alterTable(let draft):
            let statements = plannedAlteration(original: draft.original, edited: draft.design).map(\.sql)
            let review = alterReview(original: draft.original, edited: draft.design)
            return TabFacts(draft, statements: statements, review: review, reader)
        case .mermaidDiagram(let state): return TabFacts(state, reader)
        case .diagram(let state): return TabFacts(state, reader)
        case .collection(let state): return TabFacts(state, reader)
        case .mongoShell(let state): return TabFacts(state, reader)
        case .qdrantQuery(let state):
            return TabFacts(
                oneResult: state.buffer, of: state.rawJSON, engine: "Qdrant", wasRun: state.isRunning || !state.ranText.isEmpty,
                refusal: state.lastError, reader
            )
        case .elasticsearchQuery(let state):
            return TabFacts(
                oneResult: state.buffer, of: state.rawJSON, engine: "Elasticsearch", wasRun: state.isRunning || !state.ranText.isEmpty,
                refusal: state.lastError, reader
            )
        }
    }

    private func facts(of tool: WorkspaceToolKind, _ reader: TabReader) -> TabFacts {
        switch tool {
        case .history: return TabFacts(history: historyEntries, hasMore: hasMoreHistory, reader)
        case .savedQueries: return TabFacts(savedQueries: savedQueries, reader)
        case .artifacts: return TabFacts(artifacts: artifacts, reader)
        case .newTable:
            guard let draft = newTableDraft else { return TabFacts(["The designer of a new table.", "Nothing is loaded yet."]) }
            var statements: [String] = []
            if let session {
                // As the review of the new table names it.
                var design = draft.design
                design.catalog = design.catalog ?? listedDatabase
                statements = (try? design.statements(driver: session.config.driver, dialect: session.dialect)) ?? []
            }
            return TabFacts(draft, statements: statements, review: newTableReview(draft.design), reader)
        case .importCSV: return TabFacts(csvImport, reader)
        case .processes: return TabFacts(processes, reader)
        case .backup: return TabFacts(backups: backupFiles)
        case .insights: return TabFacts(toolScreens.insights, reader)
        case .graphExplorer: return TabFacts(toolScreens.graph, reader)
        case .timeline: return TabFacts(toolScreens.history, reader)
        case .users:
            if let message = userManagementInfoMessage { return TabFacts(["The users of the server.", message]) }
            return session == nil ? TabFacts(accounts: toolScreens.accounts, reader) : TabFacts(users: usersBuffer, reader)
        }
    }

    /// Reads names from the objects the sidebar lists, by which a masked text
    /// keeps them.
    func tabReader(_ access: TabAccess = TabAccess()) -> TabReader {
        var names: [String] = collections.map(\.name)
        for object in objects { names += [object.name, object.database, object.catalog].compactMap(\.self) }
        return TabReader(names: names, language: queryLanguage, access: access)
    }

    private var queryLanguage: ValueMask.Language { dataSourceSession == nil ? .sql(session?.config.driver) : .script }

    /// The answer of `read_current_tab`. Nil when no tab is open, or none
    /// with the id that is asked for.
    func read(_ request: TabRequest, _ access: TabAccess) -> TabAnswer? {
        let wanted: WorkspaceTab? = if let id = request.tabID { self.tab(for: id) } else { activeTab }
        guard let tab = wanted else { return nil }
        let reader = tabReader(access)
        let query = snapshot(of: tab).map { given($0, to: reader) }
        let part = facts(of: tab, reader).part(from: request.from, find: request.find, limit: access.limit)
        return TabAnswer(
            tabID: tab.id, kind: tab.kindName, title: tab.title, pane: paneNumber(ofTab: tab.id), query: query,
            facts: reader.finished(part), next: part.next
        )
    }

    /// The whole text, as far as `reader` may see it. The places of the
    /// cursor and the selection are those of the text in the editor.
    private func given(_ query: ActiveTabSnapshot, to reader: TabReader) -> ActiveTabSnapshot {
        let text = reader.own(query.text, limit: .max)
        guard text != query.text else { return query }
        return ActiveTabSnapshot(tabID: query.tabID, tabTitle: query.tabTitle, text: text, cursorLocation: 0, selectedRange: NSRange(), pane: query.pane)
    }

    /// The text of an open query for the list of the panes.
    func withoutSecrets(_ text: String) -> String { TabReader.withoutSecrets(text, queryLanguage) }

    /// The pane that shows a tab, the focused one of several.
    private func paneNumber(ofTab id: String) -> Int? {
        let holding = groups.filter { $0.tabIDs.contains(id) }
        guard let group = holding.first(where: { $0.id == focusedGroupID }) ?? holding.first else { return nil }
        return paneNumber(of: group.id)
    }

    /// The text of a tab that holds a query, nil for any other.
    func snapshot(of tab: WorkspaceTab) -> ActiveTabSnapshot? {
        let text: String, cursor: Int, selection: NSRange
        switch tab {
        case .editor(let document): (text, cursor, selection) = (document.text, document.cursorLocation, document.selectedRange)
        case .mongoShell(let state): (text, cursor, selection) = (state.text, state.text.count, NSRange(location: state.text.count, length: 0))
        case .qdrantQuery(let state): (text, cursor, selection) = (state.rawJSON, state.rawJSON.count, NSRange(location: state.rawJSON.count, length: 0))
        case .elasticsearchQuery(let state):
            (text, cursor, selection) = (state.rawJSON, state.rawJSON.count, NSRange(location: state.rawJSON.count, length: 0))
        case .table, .tool, .alterTable, .mermaidDiagram, .diagram, .collection: return nil
        }
        return ActiveTabSnapshot(
            tabID: tab.id, tabTitle: tab.title, text: text, cursorLocation: cursor, selectedRange: selection, pane: paneNumber(ofTab: tab.id)
        )
    }
}

extension WorkspaceTab {
    /// What the tools of the assistant call the kind of a tab.
    var kindName: String {
        switch self {
        case .editor: "editor"
        case .table: "table"
        case .tool: "tool"
        case .alterTable: "alterTable"
        case .collection: "collection"
        case .mongoShell: "mongoShell"
        case .qdrantQuery: "qdrantQuery"
        case .elasticsearchQuery: "elasticsearchQuery"
        case .mermaidDiagram: "mermaidDiagram"
        case .diagram: "diagram"
        }
    }
}
