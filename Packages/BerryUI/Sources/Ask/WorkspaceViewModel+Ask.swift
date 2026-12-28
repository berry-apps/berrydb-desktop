import AppKit
import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What Ask shows for a screen.
enum AskOffer {
    case ready(ScreenQuestion)
    /// Why nothing can be asked now.
    case notNow(String)
    /// The assistant is not on for this connection, and what its panel is
    /// needed for.
    case off(String)
}

/// Something a view has to select once it has loaded.
struct ScreenTarget: Equatable {
    let item: ScreenItem
    /// As the user is told of it when it is gone.
    let name: String
}

extension WorkspaceViewModel {
    // MARK: Asking

    /// What the assistant can be asked about `screen`. Made of what is on it
    /// now, and only when Ask is opened. Nothing is sent, and nothing is asked
    /// of the database.
    func askOffer(for screen: AskScreen) -> AskOffer {
        guard let assistant else { return .notNow(L("Connect to a database first.")) }
        switch assistant.availability {
        case .ready: break
        case .noConnection: return .notNow(L("Connect to a database first."))
        case .unlicensed: return .off(L("The assistant needs a trial, a license or Apple Intelligence. Its panel shows how to start."))
        case .disabledForConnection:
            return .off(L("The assistant is off for this connection, so nothing about it is sent. You can turn it on in its panel."))
        case .needsConsent:
            return .off(L("The assistant asks for your consent once for each connection. Its panel says what is sent and turns it on."))
        }
        guard assistant.canAskAlone else { return .notNow(L("The assistant is still answering.")) }
        // A long question leaves the small model of the Mac no room for the
        // answer.
        let limit = assistant.sendRoute == .onDevice ? 3_000 : 12_000
        switch subject(of: screen) {
        case .failure(let reason): return .notNow(reason.text)
        case .success(let subject): return .ready(question(about: subject, on: screen, limit: limit))
        }
    }

    /// Opens Ask on the screen in front, for the menu and the palette.
    func askAboutScreen() {
        guard assistant != nil, let screen = askableScreen else { return NSSound.beep() }
        // Without a plan the view of a session's plan has no button that
        // could take the request, which would then open Ask later by itself.
        if screen == .activity, let plan = processes?.plan {
            guard plan.buffer.state == .complete, case .plan? = plan.result.reading else {
                quickActionError = Nothing().text
                return
            }
        }
        askRequest = screen
    }

    /// Whether the kind of tab in front has an Ask button. The menu reads it
    /// on every change of the window, so it looks at nothing that changes
    /// while rows arrive.
    var hasAskableTab: Bool {
        switch activeTab {
        case .tool(let kind)?: Self.askScreen(of: kind) != nil
        case .editor(let document)?: document.results.contains { $0.plan != nil }
        case .screen?, .table?, .alterTable?, .collection?, .mongoShell?, .qdrantQuery?, .elasticsearchQuery?, .dynamoDBQuery?, .mermaidDiagram?, .diagram?,
             .object?, .chart?, nil: false
        }
    }

    private var askableScreen: AskScreen? {
        switch activeTab {
        case .tool(let kind)?: return Self.askScreen(of: kind)
        case .editor(let document)?:
            guard case .result(let id) = document.shownTab, let plan = document.results.first(where: { $0.id == id })?.plan,
                  case .plan? = plan.reading
            else { return nil }
            document.pane.isCollapsed = false
            return .plan(id)
        case .screen?, .table?, .alterTable?, .collection?, .mongoShell?, .qdrantQuery?, .elasticsearchQuery?, .dynamoDBQuery?, .mermaidDiagram?, .diagram?,
             .object?, .chart?, nil: return nil
        }
    }

    private static func askScreen(of kind: WorkspaceToolKind) -> AskScreen? {
        switch kind {
        case .insights: .insights
        case .graphExplorer: .graphExplorer
        case .timeline: .schemaHistory
        case .processes: .activity
        case .history, .savedQueries, .artifacts, .newTable, .importCSV, .statements, .compareSchemas, .users, .backup: nil
        }
    }

    private var askOrigin: ScreenLinks.Origin {
        ScreenLinks.Origin(
            profileID: activeProfileID, sessionID: session?.id ?? dataSourceSession?.id,
            name: openProfile?.name ?? session?.displayName ?? dataSourceSession?.displayName ?? ""
        )
    }

    private func question(about subject: Subject, on screen: AskScreen, limit: Int) -> ScreenQuestion {
        let part = subject.facts.aboutSelected().part(limit: limit)
        return ScreenQuestion(
            screen: screen, about: subject.about, topic: subject.topic ?? subject.about, prepared: subject.prepared,
            facts: ScreenQuestion.heading + "\n\n" + subject.reader.finished(part), listed: part.listed, total: part.total,
            names: subject.names, links: ScreenLinks(subject.links(part.listed), origin: askOrigin)
        )
    }

    // MARK: What a screen is about

    private struct Subject {
        let about: String
        /// For the title of the conversation, which is kept on this Mac and
        /// not sent. Nil for `about`.
        var topic: String?
        let prepared: [PreparedQuestion]
        let facts: TabFacts
        let reader: TabReader
        var names: [String] = []
        /// The names in the first so many entries of the facts.
        let links: (Int) -> [ScreenLinks.Name]
    }

    private struct Nothing: Error {
        var text = L("There is nothing here to ask about yet.")
    }

    private func subject(of screen: AskScreen) -> Result<Subject, Nothing> {
        // With `TabAccess()` neither rows nor the user's own words are given.
        let reader = tabReader()
        switch screen {
        case .insights: return subject(toolScreens.insights, reader)
        case .graphExplorer: return subject(toolScreens.graph, reader)
        case .schemaHistory: return subject(toolScreens.history, reader)
        case .activity: return subject(processes, reader)
        case .plan(let id):
            for case .editor(let document) in tabs {
                guard let result = document.results.first(where: { $0.id == id }), let plan = result.plan else { continue }
                return subject(
                    plan, result.buffer, id: id, step: document.pane.selectedSteps[id], reader, knowing: document.knownColumns
                )
            }
            return .failure(Nothing())
        }
    }

    private func subject(_ shown: ToolScreens.Insights?, _ reader: TabReader) -> Result<Subject, Nothing> {
        guard let shown, !shown.list.isEmpty else { return .failure(Nothing()) }
        let ordered = shown.ordered
        let about: String = shown.selected.map { L("The finding “\($0.title)”") } ?? L("All findings (\(shown.list.count))")
        let prepared: [PreparedQuestion] = shown.selected == nil
            ? [.firstFinding, .findingsSummary] : [.findingMeaning, .findingCheck, .findingFix]
        return .success(Subject(about: about, prepared: prepared, facts: TabFacts(shown, reader), reader: reader) { count in
            (ordered.near + ordered.others).prefix(count).flatMap { insight -> [ScreenLinks.Name] in
                let item = ScreenItem.finding(insight.place), schema = insight.targetSchema
                return [insight.targetName, insight.targetIndex].compactMap(\.self).map { ScreenLinks.Name(schema: schema, name: $0, item: item) }
            }
        })
    }

    private func subject(_ shown: ToolScreens.GraphExplorer?, _ reader: TabReader) -> Result<Subject, Nothing> {
        guard let shown, let objects = shown.objects, !objects.isEmpty else { return .failure(Nothing()) }
        func names(_ objects: [GraphObject]) -> [ScreenLinks.Name] {
            objects.map { ScreenLinks.Name(schema: $0.database, name: $0.name, item: .table($0.key)) }
        }
        let facts = TabFacts(shown, reader)
        guard shown.selected != nil else {
            let about = L("All tables and views (\(objects.count))")
            return .success(Subject(about: about, prepared: [.schemaSubject, .tableGroups], facts: facts, reader: reader) { count in
                names(Array(objects.prefix(count)))
            })
        }
        guard let overview = shown.shown else { return .failure(Nothing(text: L("What depends on it is still being read."))) }
        let object = overview.object
        let around = [object] + (overview.dependsOn + overview.dependents).map(\.object) + overview.blastRadius
        let about = object.isView ? L("The view “\(object.key.qualifiedName)”") : L("The table “\(object.key.qualifiedName)”")
        return .success(Subject(about: about, prepared: [.tableChange, .tableOrder, .tableRole], facts: facts, reader: reader) { _ in
            names(around)
        })
    }

    private func subject(_ shown: ToolScreens.SchemaHistory?, _ reader: TabReader) -> Result<Subject, Nothing> {
        guard let shown, !shown.shown.isEmpty else { return .failure(Nothing()) }
        let facts = TabFacts(shown, reader)
        guard let detail = shown.detail, !detail.groups.groups.isEmpty, let mark = shown.shown.first(where: { $0.id == detail.markID }) else {
            if shown.detail?.isLoading == true { return .failure(Nothing(text: L("The changes are still being read."))) }
            let about = L("All recorded changes (\(shown.shown.count))")
            return .success(Subject(about: about, prepared: [.historySummary, .historyPeak], facts: facts, reader: reader) { _ in [] })
        }
        let time = mark.at.formatted(date: .abbreviated, time: .shortened)
        let groups = detail.groups.groups
        return .success(Subject(
            about: L("The change of \(time)"), prepared: [.changeNote, .changeRisk, .changePurpose], facts: facts, reader: reader
        ) { count in
            groups.prefix(count).map { group in
                ScreenLinks.Name(schema: group.id.database, name: group.id.name, item: .change(detail.markID, group.id))
            }
        })
    }

    private func subject(_ model: ProcessListModel?, _ reader: TabReader) -> Result<Subject, Nothing> {
        guard let model else { return .failure(Nothing()) }
        if let plan = model.plan {
            return subject(plan.result, plan.buffer, id: plan.id, step: plan.selectedStep, isOwn: false, reader)
        }
        let sessions = model.sessions
        guard !sessions.isEmpty else { return .failure(Nothing()) }
        let about: String, prepared: [PreparedQuestion]
        if let selected = model.selected {
            about = model.listsOperations ? L("Operation \(selected.session.id.text)") : L("Session \(selected.session.id.text)")
            let waits = model.blocking.rows.contains { $0.subject.sessionID == selected.session.id && $0.parent != nil }
            prepared = waits ? [.sessionBlockers, .sessionWork, .sessionEnd] : [.sessionWork, .sessionEnd]
        } else {
            about = model.listsOperations ? L("All operations (\(sessions.count))") : L("All sessions (\(sessions.count))")
            prepared = model.blocking.blockedCount > 0 ? [.rootBlocker, .serverWork, .serverAttention] : [.serverWork, .serverAttention]
        }
        let word = model.listsOperations ? "operation" : "session"
        return .success(Subject(about: about, prepared: prepared, facts: TabFacts(model, reader), reader: reader) { _ in
            sessions.map { ScreenLinks.Name(name: "\(word) \($0.id.text)", item: .session($0.key), isPhrase: true) }
        })
    }

    private func subject(
        _ plan: PlanResult, _ buffer: ResultBuffer, id: UUID, step: Int?, isOwn: Bool = true, _ reader: TabReader, knowing known: [String] = []
    ) -> Result<Subject, Nothing> {
        guard case .plan(_, let outline)? = plan.reading else { return .failure(Nothing()) }
        // As for a statement that failed: nothing tells for sure what in it
        // is the secret.
        guard !ValueMask.isAboutSecrets(plan.statement) else {
            return .failure(Nothing(text: L("Statements about accounts, passwords, keys, tokens or attached files are never sent to the assistant.")))
        }
        guard TabFacts.canLeaveOutValues(of: outline, reader) else {
            return .failure(Nothing(text: L("BerryDB cannot tell where the values in this plan end, so it is not sent to the assistant. Ask about the statement in a new chat instead.")))
        }
        let facts = TabFacts(plan, buffer, step: step, isOwn: isOwn, reader, knowing: known)
        let selected = step.flatMap { outline.items.indices.contains($0) ? outline.items[$0] : nil }
        let about: String, topic: String, prepared: [PreparedQuestion]
        if let selected {
            // The words of a step can repeat a condition with its values, so
            // they are for the screen alone.
            topic = L("Step \(selected.step.id + 1)")
            let words = [selected.text.action, selected.text.target].filter { !$0.isEmpty }.joined(separator: " · ")
            about = L("Step \(selected.step.id + 1) of the plan: \(words)")
            prepared = [.stepSlow, .stepFaster, .planExplained, .planFaster]
        } else {
            about = L("The whole plan")
            topic = about
            prepared = [.planExplained, .planFaster]
        }
        // A table that several steps read leads to the selected one of them.
        let items = [selected].compactMap(\.self) + outline.items
        return .success(Subject(about: about, topic: topic, prepared: prepared, facts: facts, reader: reader, names: known) { _ in
            items.flatMap { item -> [ScreenLinks.Name] in
                let place = ScreenItem.step(plan: id, item.step.id)
                var names = [ScreenLinks.Name(name: "step \(item.step.id + 1)", item: place, isPhrase: true)]
                if let object = item.step.object, object.kind != .derived {
                    names.append(ScreenLinks.Name(schema: object.schema, name: object.name, item: place))
                    if case .named(let index, _)? = object.index {
                        names.append(ScreenLinks.Name(schema: object.schema, name: index, item: place))
                    }
                }
                return names
            }
        })
    }

    // MARK: Links of an answer

    /// Selects what an answer names on the screen the question came from, or
    /// says why it cannot.
    func go(to link: ScreenLinks.Link, from origin: ScreenLinks.Origin) {
        // A plan is found by an identity of its own, whatever is connected.
        if case .step(let plan, _) = link.item {
            guard bringPlanToFront(plan) else { return sayIsGone(link.name) }
            screenTarget = ScreenTarget(item: link.item, name: link.name)
            return
        }
        guard askOrigin.isSame(as: origin) else {
            quickActionError = L("This answer is about the connection “\(origin.name)”. Open it again to go to “\(link.name)”.")
            return
        }
        switch link.item {
        case .finding: bringToFront(.insights)
        case .table: bringToFront(.graphExplorer)
        case .change: bringToFront(.timeline)
        case .session(let key):
            // A list read anew has other sessions, so the tab is not opened
            // for one.
            guard let model = processes, model.sessions.contains(where: { $0.key == key }) else { return sayIsGone(link.name) }
            model.closePlan()
            bringToFront(.processes)
            return model.select(key)
        case .step: return
        }
        screenTarget = ScreenTarget(item: link.item, name: link.name)
    }

    private func bringToFront(_ kind: WorkspaceToolKind) {
        let id = WorkspaceTab.tool(kind).id
        if detachedTabIDs.contains(id) {
            showDetachedTab?(id)
        } else {
            openTool(kind)
            window?.makeKeyAndOrderFront(nil)
        }
    }

    /// False when the plan was closed or replaced by another one.
    private func bringPlanToFront(_ id: UUID) -> Bool {
        for tab in tabs {
            guard case .editor(let document) = tab, document.results.contains(where: { $0.id == id }) else { continue }
            document.pane.open(.result(id))
            document.pane.showsPlanGrid = false
            if detachedTabIDs.contains(tab.id) { showDetachedTab?(tab.id) } else {
                activeTabID = tab.id
                window?.makeKeyAndOrderFront(nil)
            }
            return true
        }
        guard let plan = processes?.plan, plan.id == id else { return false }
        plan.showsOriginal = false
        bringToFront(.processes)
        return true
    }

    /// A view has looked for `screenTarget`.
    func arrive(isThere: Bool) {
        guard let target = screenTarget else { return }
        screenTarget = nil
        if !isThere { sayIsGone(target.name) }
    }

    private func sayIsGone(_ name: String) {
        quickActionError = L("“\(name)” is not there any more. It was on the screen when the question was asked.")
    }
}
