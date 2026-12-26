import BerryAI
import BerryCore
import BerryDriverKit
import BerryStore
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
            let statements = draft.createsTable
                ? creation(of: draft.design) : plannedAlteration(original: draft.original, edited: draft.design).map(\.sql)
            return TabFacts(draft, statements: statements, review: review(of: draft), reader)
        case .mermaidDiagram(let state): return TabFacts(state, reader)
        case .diagram(let state): return TabFacts(state, reader)
        case .collection(let state): return TabFacts(state, reader)
        case .mongoShell(let state): return TabFacts(state, reader)
        case .qdrantQuery(let state):
            return TabFacts(
                oneResult: state.buffer, of: state.rawJSON, ran: state.ranText, engine: "Qdrant",
                wasRun: state.isRunning || !state.ranText.isEmpty, refusal: state.lastError, reader
            )
        case .elasticsearchQuery(let state):
            return TabFacts(state, reader)
        case .dynamoDBQuery(let state): return TabFacts(state, reader)
        case .object(let state): return TabFacts(state, reader)
        case .chart(let state): return TabFacts(state, reader)
        }
    }

    private func facts(of tool: WorkspaceToolKind, _ reader: TabReader) -> TabFacts {
        switch tool {
        case .history:
            let own = historyEntries.filter(isOfThisConnection)
            return TabFacts(history: own, ofOthers: historyEntries.count - own.count, hasMore: hasMoreHistory, reader)
        case .savedQueries: 
            return TabFacts(savedQueries: savedQueries, driver: { query in profiles.first { $0.id == query.profileID }?.driver }, reader)
        case .artifacts: return TabFacts(artifacts: artifacts, reader)
        case .newTable:
            guard let draft = newTableDraft else { return TabFacts(["The designer of a new table.", "Nothing is loaded yet."]) }
            return TabFacts(draft, statements: creation(of: draft.design), review: review(of: draft), reader)
        case .importCSV: return TabFacts(csvImport, reader)
        case .processes: return TabFacts(processes, reader)
        case .statements:
            return TabFacts(["The costly statements: what the server counted of the statements it ran, those of others among them.", "They are not given here."])
        case .compareSchemas:
            // The other side can be a connection the assistant is off for.
            return TabFacts(["The comparison of the schemas of two connections.", "Neither they nor what differs is given here."])
        case .schemaBaseline:
            // The baseline can be the schema of a connection the assistant is
            // off for.
            return TabFacts(["The baseline of the schema of this connection.", "Neither it nor what differs from it is given here."])
        case .backup: return TabFacts(backups: backupFiles)
        case .insights: return TabFacts(toolScreens.insights, reader)
        case .graphExplorer: return TabFacts(toolScreens.graph, reader)
        case .timeline: return TabFacts(toolScreens.history, reader)
        case .users:
            if let message = userManagementInfoMessage { return TabFacts(["The users of the server.", message]) }
            return session == nil ? TabFacts(accounts: toolScreens.accounts, reader) : TabFacts(users: usersModel, reader)
        }
    }

    /// The statements for a new table, named as in the review of it.
    private func creation(of design: TableDesign) -> [String] {
        guard let session else { return [] }
        return (try? placed(design).statements(driver: session.config.driver, dialect: session.dialect)) ?? []
    }

    /// Without a saved profile the list shows the statements of every
    /// connection, those the assistant is off for among them.
    private func isOfThisConnection(_ entry: QueryHistoryEntry) -> Bool {
        guard entry.profileID == activeProfileID else { return false }
        guard activeProfileID == nil else { return true }
        guard let session, let ranIn = entry.sessionID else { return false }
        return ranIn == session.id
    }

    /// Reads names from the objects the sidebar lists, by which a masked text
    /// keeps them.
    func tabReader(_ access: TabAccess = TabAccess(), for tab: WorkspaceTab? = nil) -> TabReader {
        var names: [String] = collections.map(\.name)
        for object in objects { names += [object.name, object.database, object.catalog].compactMap(\.self) }
        // The requests of such a tab are JSON on a connection that takes SQL.
        let language: ValueMask.Language = if case .dynamoDBQuery? = tab { .script } else { queryLanguage }
        return TabReader(names: names, language: language, access: access)
    }

    private var queryLanguage: ValueMask.Language { dataSourceSession == nil ? .sql(session?.config.driver) : .script }

    /// The answer of `read_current_tab`. Nil when no tab is open, or none
    /// with the id that is asked for.
    func read(_ request: TabRequest, _ access: TabAccess) -> TabAnswer? {
        let wanted: WorkspaceTab? = if let id = request.tabID { self.tab(for: id) } else { activeTab }
        guard let tab = wanted else { return nil }
        var access = access
        if showsServerText(tab) { access.keepsOwnText = false }
        let reader = tabReader(access, for: tab)
        let query = snapshot(of: tab).map { given($0, to: reader) }
        let part = facts(of: tab, reader).part(from: request.from, find: request.find, limit: access.limit)
        let title = access.keepsOwnText ? tab.title : KeptTitle.of(tab.title, kind: tab.kindName)
        return TabAnswer(
            tabID: tab.id, kind: tab.kindName, title: title, pane: paneNumber(ofTab: tab.id), query: query,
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

    /// The text of a query tab for the tools that list and change tabs. One
    /// that the server gave is somebody else's statement until the user
    /// changes it, so its values are left out.
    func givenSnapshot(of tab: WorkspaceTab) -> ActiveTabSnapshot? {
        guard let query = snapshot(of: tab) else { return nil }
        return showsServerText(tab) ? given(query, to: tabReader()) : query
    }

    private func showsServerText(_ tab: WorkspaceTab) -> Bool {
        if case .editor(let document) = tab { return document.showsServerText }
        return false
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
        // The text of a DynamoDB request is among the facts of its tab: the
        // tools that write into a query tab know no form.
        case .table, .tool, .alterTable, .mermaidDiagram, .diagram, .object, .chart, .collection, .dynamoDBQuery: return nil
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
        case .dynamoDBQuery: "dynamoDBQuery"
        case .mermaidDiagram: "mermaidDiagram"
        case .diagram: "diagram"
        case .object: "object"
        case .chart: "chart"
        }
    }
}
