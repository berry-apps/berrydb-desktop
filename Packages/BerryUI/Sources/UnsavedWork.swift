import AppKit
import BerryAppGroup
import BerryCore
import BerryStore

/// What a step that closes tabs or the connection would take with it.
@MainActor
struct UnsavedWork {
    enum Step: Equatable, Sendable {
        case closingTabs
        case closingWindow
        case disconnecting
        case connecting
        case reconnecting
        /// Reading the rows of a table again. The tab stays.
        case rereading
        /// Running a text again, or its plan, in place of the results shown.
        /// The tab stays, and its text.
        case replacingResults
        /// The name of the connection.
        case deletingConnection(String)
        /// Building a sample database again, with the name of its
        /// connection. The connection stays, and so do its texts.
        case resettingSample(String)
        case quitting
        /// Quitting after the store with its saved queries and texts is deleted.
        case resetting

        /// Whether an editor's text comes back from the store when the
        /// connection is opened again. A closed tab's stored text is deleted,
        /// that of a deleted connection is never read again, and a reset
        /// deletes the store itself.
        var keepsStoredText: Bool {
            switch self {
            case .closingTabs, .deletingConnection, .resetting: false
            case .closingWindow, .disconnecting, .connecting, .reconnecting, .rereading, .replacingResults, .resettingSample,
                 .quitting: true
            }
        }

        /// Whether the step is asked about even when nothing is unsaved.
        var alwaysAsks: Bool {
            switch self {
            case .deletingConnection, .resettingSample: true
            default: false
            }
        }

        /// Whether the numbers go too that were read from the rows of the
        /// connection's tables.
        var deletesNumbers: Bool {
            switch self {
            case .deletingConnection, .resettingSample, .resetting: true
            default: false
            }
        }

        /// Whether the saved queries go too, so that saving a text as one
        /// keeps nothing.
        var deletesStore: Bool {
            if case .resetting = self { true } else { false }
        }

        /// Whether it stops what its tabs read, also when the connection goes
        /// on.
        var stopsReads: Bool {
            switch self {
            case .closingTabs, .rereading, .replacingResults: true
            default: false
            }
        }

        /// Whether the server rolls an open transaction back. A tab can close
        /// without ending it.
        var endsTransaction: Bool {
            switch self {
            case .closingTabs, .rereading, .replacingResults: false
            case .closingWindow, .disconnecting, .connecting, .reconnecting, .deletingConnection, .resettingSample, .quitting, .resetting: true
            }
        }
    }

    enum Item: Equatable, Sendable {
        case rowChanges(count: Int, in: String)
        case text(of: String)
        /// A name or a description that is typed on the page of a table, an
        /// answer to a finding, or a text of a `WorkspaceScreen`, in the words
        /// of the page.
        case annotation(String)
        case tableDesign(of: String)
        case newTable
        /// What the diagrams plan for the tables of a database.
        case plannedChanges(count: Int, in: String)
        case document(in: String)
        /// Typed in a cell that has not been left yet.
        case cellText
        case openTransaction
        /// An open transaction on a connection that goes on. A statement in it
        /// is stopped, and may take it along.
        case transactionAtRisk
        /// A backup that is still running. Its unfinished file is removed.
        case runningBackup(of: String)
        /// A restore or an import of the file with this name that is still
        /// running. `isUndone` when stopping it is known to take back all it
        /// did (`Session.undoesAll`).
        case runningRestore(of: String, isUndone: Bool)
        /// A restore that drops a collection before it fills the new one.
        case runningReplace(of: String)
        case runningImport(of: String, isUndone: Bool)
        /// A command-line client with this name that reads the file. It is a
        /// process of its own, which the app cannot stop.
        case runningClient(String, file: String)
        /// The statements that run in the editor or the query tab with this
        /// title. What they did in an open transaction goes with
        /// `openTransaction` or `transactionAtRisk`.
        case runningScript(in: String)
        /// Work of a screen with this title that reads the database and writes
        /// a file (`startWork`). Its unfinished file is removed.
        case runningWork(String)
        /// A reading of the rows of the table with this name. The place to go
        /// on from is not kept, and `keepsNumbers` when the numbers so far are.
        case runningReading(of: String, keepsNumbers: Bool)

        /// Work that the step stops and what depends on how it ends, not
        /// something that the step loses for certain.
        var isRunning: Bool {
            switch self {
            case .rowChanges, .text, .annotation, .tableDesign, .newTable, .plannedChanges, .document, .cellText, .openTransaction: false
            case .transactionAtRisk, .runningBackup, .runningRestore, .runningReplace, .runningImport, .runningClient, .runningScript,
                 .runningWork, .runningReading: true
            }
        }

        /// Whether the question can offer to save it, when nothing else goes.
        fileprivate var hasPlaceToSave: Bool {
            switch self {
            case .text, .annotation: true
            default: false
            }
        }

        var outlivesApp: Bool {
            if case .runningClient = self { true } else { false }
        }

        /// Whether a statement that finishes after all is saved.
        fileprivate var keepsWhatFinishes: Bool {
            switch self {
            case .runningRestore(_, isUndone: false), .runningReplace, .runningImport(_, isUndone: false), .runningScript: true
            default: false
            }
        }
    }

    enum Answer: Sendable {
        case save
        case discard
        /// Writes a file of what goes, and leaves everything as it is.
        case export
        case cancel
    }

    /// Asks in `window`, or without one in front of the app, and passes the
    /// answer on.
    typealias Asker = @MainActor (UnsavedWork, NSWindow?, @escaping @MainActor (Answer) -> Void) -> Void

    let step: Step
    var items: [Item]
    /// Whether the app cannot stop the statement that the server runs now, or
    /// cannot know that it has.
    var mayFinishOnServer = false
    /// What the store keeps for the connection that is to be deleted, nil
    /// when it could not be counted.
    var contents: ConnectionContents? = ConnectionContents()
    /// Saves all of `items` without a further question, when that is possible.
    /// Returns nil when it is done, or what to wait for, which is false when
    /// something could not be saved.
    var save: (@MainActor () -> Task<Bool, Never>?)?
    /// Writes the names and descriptions of the connection to a file, when it
    /// has any.
    var export: (@MainActor () -> Void)?
}

/// A step that comes once a text is saved.
struct WaitingStep {
    let id = UUID()
    let saving: Task<Bool, Never>
    /// Runs when the step does not come.
    let refusal: @MainActor () -> Void
}

extension WorkspaceViewModel {
    /// What `step` would lose of `tabs`, or of the whole workspace.
    func unsavedWork(in tabs: [WorkspaceTab]? = nil, before step: UnsavedWork.Step) -> UnsavedWork {
        let ending = tabsEnding(with: step, closing: tabs)
        let affected = ending.map { (tab: $0, items: unsavedItems(of: $0, before: step, closing: tabs ?? self.tabs)) }
        var work = UnsavedWork(step: step, items: affected.flatMap(\.items))
        work.items += plannedChanges(before: step, closing: ending)
        // The key browser stands in place of the tabs.
        if tabs == nil, let keyBrowser = keyWorkspace?.browser { work.items += keyBrowser.unsavedKeys.map(UnsavedWork.Item.text(of:)) }
        work.items += workInShownAgain(before: step, closing: tabs)
        let isEnd = endsTransaction(step, closing: tabs ?? self.tabs)
        if transaction.isActive {
            if isEnd {
                work.items.append(.openTransaction)
            } else if mayLoseTransaction(with: work.items)
                || step.stopsReads && ending.contains(where: { mayLoseTransactionWithRead(of: $0) }) {
                work.items.append(.transactionAtRisk)
            }
        }
        // It runs on the connection, whichever tab it was started from.
        if isEnd { work.items += runningWork.items }
        work.mayFinishOnServer = session?.capabilities.cancelQuery != true && work.items.contains(where: \.keepsWhatFinishes)
        // Saving into a connection that is about to go keeps nothing.
        let losing = affected.filter { !$0.items.isEmpty }
        if losing.count == 1, losing[0].items == work.items, !step.alwaysAsks, work.items.allSatisfy(\.hasPlaceToSave) {
            work.save = savingText(of: losing[0].tab, before: step)
        }
        return work
    }

    /// A tab in a window of its own stays open, with the connection, when the
    /// workspace's window closes. From then on all that is left of the
    /// workspace is such tabs, and the screens that one of them has opened in
    /// the main window, which comes back for them. The first question of that
    /// window has named its other tabs. Once it is back, a person can go on in
    /// them, so it is asked about like any other.
    func tabsEnding(with step: UnsavedWork.Step) -> [WorkspaceTab] {
        switch step {
        case .closingWindow where isClosed && !isShownAgain: screensOfWindow
        case .closingWindow: tabs.filter { !detachedTabIDs.contains($0.id) }
        case .quitting where isClosed && !isShownAgain, .resetting where isClosed && !isShownAgain:
            tabs.filter { detachedTabIDs.contains($0.id) } + screensOfWindow
        default: tabs
        }
    }

    /// The same when `step` closes `closed`, nil for the whole workspace. The
    /// last tab in a window of its own takes the screens of the main window
    /// with it.
    private func tabsEnding(with step: UnsavedWork.Step, closing closed: [WorkspaceTab]?) -> [WorkspaceTab] {
        guard let closed else { return tabsEnding(with: step) }
        guard endsTransaction(step, closing: closed), closed.contains(where: { detachedTabIDs.contains($0.id) }) else { return closed }
        let ids = Set(closed.map(\.id))
        return closed + screensOfWindow.filter { !ids.contains($0.id) }
    }

    /// The tools and screens that have no window of their own.
    var screensOfWindow: [WorkspaceTab] {
        tabs.filter { tab in
            switch tab {
            case .tool, .screen: !detachedTabIDs.contains(tab.id)
            default: false
            }
        }
    }

    /// The tabs in the panes of a main window that has closed, without its
    /// tools and screens. They are there again when it comes back.
    var tabsOfFirstClosing: [WorkspaceTab] {
        guard isClosed else { return [] }
        let others = Set(screensOfWindow.map(\.id)).union(detachedTabIDs)
        return tabs.filter { !others.contains($0.id) }
    }

    /// What `step` stops in those tabs beside the ones it closes, where a
    /// person can have run something since. Unsaved texts and rows in them were
    /// named when the window closed first, and are not asked about again.
    private func workInShownAgain(before step: UnsavedWork.Step, closing closed: [WorkspaceTab]?) -> [UnsavedWork.Item] {
        let ending = Set(tabsEnding(with: step, closing: closed).map(\.id))
        // A tab that closes for itself leaves the others as they are.
        if let closed, !endsTransaction(step, closing: closed) || !ending.contains(where: detachedTabIDs.contains) { return [] }
        return tabsOfFirstClosing.filter { !ending.contains($0.id) }.flatMap { tab in
            unsavedItems(of: tab, before: step, closing: closed ?? tabs).filter(\.isRunning)
        }
    }

    /// Whether the open transaction ends with `step`, which closes `closed`. A
    /// main window that came back goes on with it, also without a tab in a
    /// window of its own.
    private func endsTransaction(_ step: UnsavedWork.Step, closing closed: [WorkspaceTab]) -> Bool {
        switch step {
        case .closingWindow: detachedTabIDs.isEmpty
        case .closingTabs: isClosed && !isShownAgain && !detachedTabIDs.isEmpty && detachedTabIDs.isSubset(of: closed.map(\.id))
        default: step.endsTransaction
        }
    }

    /// Whether a statement among `items`, which is stopped, can take the open
    /// transaction with it. Another tab can go on with the connection.
    ///
    /// It is certain on no engine. A script is among them when any of its
    /// statements changes something, and SQLite keeps the transaction when it
    /// runs one of the others. PostgreSQL goes back to a savepoint of the user
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html).
    /// The statement can also end before the stop reaches it.
    private func mayLoseTransaction(with items: [UnsavedWork.Item]) -> Bool {
        session?.mayLoseTransactionOnStop == true && items.contains { if case .runningScript = $0 { true } else { false } }
    }

    /// Whether the open transaction can be lost when what `tab` reads is
    /// stopped. A tab that closes or reads again stops it all the same, after a
    /// question. A window leaves it running, for the tab that goes on with the
    /// connection.
    func mayLoseTransactionWithRead(of tab: WorkspaceTab) -> Bool {
        guard transaction.isActive, session?.mayLoseTransactionWithRead == true else { return false }
        return switch tab {
        case .table(let state): state.buffer.isStatementRunning
        case .editor(let document): document.results.contains { $0.buffer.isStatementRunning }
        default: false
        }
    }

    public func hasUnsavedChanges(_ tab: WorkspaceTab) -> Bool {
        !unsavedItems(of: tab, before: .closingTabs).isEmpty
    }

    /// - Parameter closed: what closes with it, or nil for `tab` alone.
    func unsavedItems(of tab: WorkspaceTab, before step: UnsavedWork.Step, closing closed: [WorkspaceTab]? = nil) -> [UnsavedWork.Item] {
        let isNamed = namesReadings(step, closing: closed ?? [tab])
        switch tab {
        case .table(let state):
            return Self.rowChanges(state.pendingCount, in: tab.title)
        case .editor(let document):
            let rows = document.results.reduce(0) { $0 + $1.editing.pendingCount }
            let changes = Self.rowChanges(rows, in: tab.title)
            if case .replacingResults = step { return changes }
            let losesText = document.isDirty && !(step.keepsStoredText && comesBack(document))
            return changes + (losesText ? [.text(of: tab.title)] : []) + runningScript(in: tab, document.isChangingData, before: step)
        case .alterTable(let draft):
            // The diagrams list its edits, and lose them with the last one.
            guard !draft.isHeldByDiagram else { return [] }
            return draft.hasEdits ? [draft.createsTable ? .newTable : .tableDesign(of: draft.original.name)] : []
        case .tool(.newTable):
            return newTableDraft?.hasEdits == true ? [.newTable] : []
        case .tool(.importCSV):
            guard let csvImport, csvImport.isRunning, let url = csvImport.url else { return [] }
            return [.runningImport(of: url.lastPathComponent, isUndone: session?.undoesAll == true)]
        case .collection(let state):
            return state.isEditingDocument ? [.document(in: tab.title)] : []
        case .mongoShell(let state):
            return (state.isDirty ? [.text(of: tab.title)] : []) + runningScript(in: tab, state.isChangingData, before: step)
        case .qdrantQuery(let state):
            return (state.isDirty ? [.text(of: tab.title)] : []) + runningScript(in: tab, state.isChangingData, before: step)
        case .elasticsearchQuery(let state):
            return (state.isDirty ? [.text(of: tab.title)] : []) + runningScript(in: tab, state.isChangingData, before: step)
        case .dynamoDBQuery(let state):
            if case .replacingResults = step { return [] }
            let item: [UnsavedWork.Item] = state.editor?.isDirty == true ? [.document(in: tab.title)] : []
            return item + (state.hasUnsentText ? [.text(of: tab.title)] : [])
        case .object(let state):
            if case .rereading = step { return [] }
            let reading = Self.running(state.rowCount, isNamed: isNamed)
            guard let names = state.names, names.hasUnsavedText, let spot = names.draft?.spot else { return reading }
            let name = [state.object.name, spot.column].compactMap(\.self).joined(separator: ".")
            return [.annotation(AnnotationScreenText.label(spot.field, of: name))] + reading
        case .tool(.insights):
            let texts: [UnsavedWork.Item] = findingsModel.answers.unsaved.map { [.annotation($0)] } ?? []
            return texts + Self.running(relationshipRows.open?.reading, isNamed: isNamed)
        case .diagram(let state):
            return Self.running(state.relationships?.rows.open?.reading, isNamed: isNamed)
        case .screen(let id):
            return WorkspaceScreens.screen(id)?.unsaved(self)?.labels.map(UnsavedWork.Item.annotation) ?? []
        case .tool, .mermaidDiagram, .chart:
            return []
        }
    }

    /// Whether a tab names a reading that `step` ends. One that ends the
    /// connection names it with the other work.
    private func namesReadings(_ step: UnsavedWork.Step, closing closed: [WorkspaceTab]) -> Bool {
        if case .rereading = step { return false }
        return step != .replacingResults && !endsTransaction(step, closing: closed)
    }

    private static func running(_ reading: ReadingModel?, isNamed: Bool) -> [UnsavedWork.Item] {
        guard isNamed, let reading, reading.isRunning else { return [] }
        return [reading.unsavedItem]
    }

    /// Only statements that change something: stopping a read loses nothing
    /// that running it again would not bring back.
    private func runningScript(
        in tab: WorkspaceTab, _ isChangingData: @autoclosure () -> Bool, before step: UnsavedWork.Step
    ) -> [UnsavedWork.Item] {
        let isStopped = if case .closingTabs = step { true } else { step.endsTransaction }
        guard isStopped, isChangingData() else { return [] }
        return [.runningScript(in: tab.title)]
    }

    private static func rowChanges(_ count: Int, in title: String) -> [UnsavedWork.Item] {
        count > 0 ? [.rowChanges(count: count, in: title)] : []
    }

    /// Whether the store holds the document's text as it is now and gives it
    /// back on the next connect, which only the SQL path does
    /// (`restoreEditorSessions`). Saves it to find out: the editor itself
    /// does so 800 ms after the last change.
    private func comesBack(_ document: EditorDocument) -> Bool {
        session != nil && persistEditor(document)
    }

    /// Nil when the text has no place yet, so that saving asks for a name.
    private func savingText(of tab: WorkspaceTab, before step: UnsavedWork.Step) -> (@MainActor () -> Task<Bool, Never>?)? {
        if case .editor(let document) = tab, document.fileURL != nil {
            return { [weak self] in
                do {
                    try document.saveToFile()
                } catch {
                    self?.fileOpenError = error.localizedDescription
                }
                return nil
            }
        }
        if let saveLater = savingLater(tab) {
            switch step {
            // The answer is needed before the text would be saved.
            case .quitting, .resetting: return nil
            default: return { Task { await saveLater() } }
            }
        }
        guard !step.deletesStore, linkedSavedQuery(of: tab) != nil else { return nil }
        return { [weak self] in
            self?.updateLinkedSavedQuery(of: tab)
            return nil
        }
    }

    /// For texts that are written off the main actor.
    private func savingLater(_ tab: WorkspaceTab) -> (@MainActor () async -> Bool)? {
        switch tab {
        case .object(let state):
            return {
                state.names?.save()
                await state.names?.saving?.value
                return true
            }
        case .tool(.insights): return { [answers = findingsModel.answers] in await answers.saveAndWait() }
        case .screen(let id): return WorkspaceScreens.screen(id)?.unsaved(self)?.save
        default: return nil
        }
    }

    /// Runs `action`, after a question when `step` would lose something: one
    /// for all of `tabs` together. Without `tabs` the whole workspace is
    /// meant.
    ///
    /// The text of a cell still being edited counts too, so it is staged
    /// first. `elsewhere` is what the step also ends in other windows.
    /// `refusal` runs in place of `action` when the step is not taken.
    ///
    /// - Parameter discardsTexts: false when the step can still fail to come
    ///   after the answer. `action` discards them itself then.
    func confirmingUnsavedWork(
        in tabs: [WorkspaceTab]? = nil, before step: UnsavedWork.Step, elsewhere: UnsavedWork? = nil, discardsTexts: Bool = true,
        window: NSWindow? = NSApp?.keyWindow ?? NSApp?.mainWindow,
        then action: @escaping @MainActor () -> Void, otherwise refusal: @escaping @MainActor () -> Void = {}
    ) {
        let isTyping = window.map { GridEditStaging.isEditingCell(in: $0) } ?? false
        // An earlier refusal says nothing about this text.
        if isTyping { for grid in editableGrids { grid.staging.editError = nil } }
        GridEditStaging.endAnyCellEditing(in: window) { [self] in
            // A text that its cell refuses is not staged, so no question would
            // name it. The grid says why, and the next attempt goes on.
            guard !isTyping || editableGrids.allSatisfy({ $0.editError == nil }) else { return refusal() }
            var work = unsavedWork(in: tabs, before: step)
            if let elsewhere {
                work.items += elsewhere.items
                work.contents = elsewhere.contents
                work.export = elsewhere.export
                if elsewhere.mayFinishOnServer { work.mayFinishOnServer = true }
            }
            guard !work.items.isEmpty || step.alwaysAsks else { return action() }
            // The person decides anew, so an earlier step does not come after
            // this one.
            stopWaitingForSave()
            askAboutUnsavedWork(work, window) { [self] answer in
                switch answer {
                case .cancel:
                    return refusal()
                case .save:
                    if let saving = work.save?() { return wait(for: saving, before: step, in: tabs, then: action, otherwise: refusal) }
                    // A save that failed has said why, and the text is still
                    // only here.
                    guard unsavedWork(in: tabs, before: step).items.isEmpty else {
                        showUnsavedTab(of: tabs, before: step)
                        return refusal()
                    }
                case .export:
                    work.export?()
                    return refusal()
                case .discard:
                    if discardsTexts { discardTexts(in: tabs, before: step) }
                    discardPlannedChanges(before: step)
                }
                action()
            }
        }
    }

    /// Nothing that the person chose to lose is stored after that, by a view
    /// that saves when it goes away or by a save that has begun.
    private func discardTexts(in tabs: [WorkspaceTab]? = nil, before step: UnsavedWork.Step) {
        for tab in tabsEnding(with: step, closing: tabs) {
            switch tab {
            case .object(let state) where state.names?.hasUnsavedText == true: state.names?.discard()
            case .tool(.insights): findingsModel.answers.discard()
            case .screen(let id): WorkspaceScreens.screen(id)?.unsaved(self)?.discard()
            default: break
            }
        }
    }

    /// Runs `action` once `saving` has ended well, unless the person has given
    /// the step up, answered another question or changed the connection.
    private func wait(
        for saving: Task<Bool, Never>, before step: UnsavedWork.Step, in tabs: [WorkspaceTab]?,
        then action: @escaping @MainActor () -> Void, otherwise refusal: @escaping @MainActor () -> Void
    ) {
        // Two questions can stand in two windows, and both be answered so.
        stopWaitingForSave()
        let waiting = WaitingStep(saving: saving, refusal: refusal), sessions = openSessionIDs
        waitingStep = waiting
        Task {
            let isSaved = await saving.value
            guard waitingStep?.id == waiting.id else { return }
            waitingStep = nil
            guard openSessionIDs == sessions else { return refusal() }
            guard isSaved, unsavedWork(in: tabs, before: step).items.isEmpty else {
                showUnsavedTab(of: tabs, before: step)
                return refusal()
            }
            action()
        }
    }

    /// The step that waits for a save does not come. The save goes on.
    func stopWaitingForSave() {
        guard let waiting = waitingStep else { return }
        waitingStep = nil
        waiting.refusal()
    }

    private var openSessionIDs: [UUID?] { [session?.id, dataSourceSession?.id, keyValueSession?.id] }

    /// Why a text was not saved stands beside it.
    private func showUnsavedTab(of tabs: [WorkspaceTab]?, before step: UnsavedWork.Step) {
        guard let tab = tabsEnding(with: step, closing: tabs).first(where: { !unsavedItems(of: $0, before: step).isEmpty }),
              !groups.contains(where: { $0.activeTabID == tab.id })
        else { return }
        activeTabID = tab.id
    }

    /// Closes `tabs` after the question about what is unsaved in them, those
    /// of the main window in the pane `groupID` or, without it, in every pane.
    /// A tab that is opened while a text is saved was not asked about and
    /// stays.
    func confirmingClose(of tabs: [WorkspaceTab], inGroup groupID: String? = nil) {
        confirmingUnsavedWork(in: tabs, before: .closingTabs) { [self] in
            for id in tabs.map(\.id) {
                if detachedTabIDs.contains(id) { closeDetachedTab(id) } else { closeTab(id: id, inGroup: groupID) }
            }
        }
    }

    /// Runs `read`, which replaces the rows that `tab` shows, after a question
    /// when changes are staged on them, or when it stops a read whose end can
    /// cost the open transaction. Cancel is then to wait for that read, which a
    /// table offers no other way to stop. During a save nothing is read: it
    /// reads the rows it touched itself. During a run `read` does nothing.
    func confirmingReread(of tab: WorkspaceTab, then read: @escaping @MainActor () -> Void) {
        switch tab {
        case .table(let state) where state.isApplying: return
        case .editor(let document) where document.isRunning: return
        default: break
        }
        let step: UnsavedWork.Step = if case .editor = tab { .replacingResults } else { .rereading }
        confirmingUnsavedWork(in: [tab], before: step, then: read)
    }

    private var editableGrids: [any EditableGrid] {
        tabs.flatMap { tab -> [any EditableGrid] in
            switch tab {
            case .table(let state): [state]
            case .editor(let document): document.results.map(\.editing)
            default: []
            }
        }
    }

    /// Deletes `profile` after a question that always comes: its settings and
    /// passwords cannot be brought back. The question names what is unsaved
    /// in every window of the connection, and the texts kept for databases
    /// that no window shows.
    func confirmingDeletion(of profile: ConnectionProfile, window: NSWindow? = NSApp?.keyWindow ?? NSApp?.mainWindow) {
        let step = UnsavedWork.Step.deletingConnection(profile.name)
        let others = Self.openWorkspaces.allObjects.filter { $0 !== self && $0.activeProfileID == profile.id }
        var elsewhere = UnsavedWork(step: step, items: keptTexts(of: profile, notIn: others + [self]).map { .text(of: $0) })
        for work in others.map({ $0.unsavedWork(before: step) }) {
            elsewhere.items += work.items
            if work.mayFinishOnServer { elsewhere.mayFinishOnServer = true }
        }
        elsewhere.contents = try? store?.contents(ofConnection: profile.id)
        if (elsewhere.contents?.annotations ?? 0) > 0 {
            elsewhere.export = { [weak self] in
                Task {
                    // The question comes again, since only its Delete deletes.
                    // Who stopped the export wanted no deletion without it.
                    guard let self, await self.exportAllAnnotations(of: profile) else { return }
                    self.confirmingDeletion(of: profile, window: window)
                }
            }
        }
        let deleteProfile: @MainActor () -> Void = { [self] in
            for other in others { other.discardTexts(before: step) }
            delete(profile: profile)
        }
        guard activeProfileID != profile.id else {
            return confirmingUnsavedWork(before: step, elsewhere: elsewhere, window: window, then: deleteProfile)
        }
        askAboutUnsavedWork(elsewhere, window) { answer in
            switch answer {
            case .discard: deleteProfile()
            case .export: elsewhere.export?()
            case .save, .cancel: break
            }
        }
    }

    /// The titles of the texts kept for `profile` that no tab holds.
    private func keptTexts(of profile: ConnectionProfile, notIn workspaces: [WorkspaceViewModel]) -> [String] {
        let open = Set(workspaces.flatMap(\.tabs).map(\.id))
        let kept = (try? store?.editorSessions(profileID: profile.id)) ?? []
        return kept.filter { text in
            (text.sealedText != nil || !text.text.allSatisfy(\.isWhitespace)) && !open.contains("editor:\(text.id.uuidString)")
        }.map(\.title)
    }

    /// Builds the sample database of `profile` again after a question that
    /// always comes: the changes made in the sample cannot be brought back.
    /// Unsaved work is named only when this window's connection reads the
    /// sample file, under whichever profile, since no other connection is
    /// touched.
    func confirmingSampleReset(
        of profile: ConnectionProfile, dataDirectory: URL = DataDirectory.current(),
        window: NSWindow? = NSApp?.keyWindow ?? NSApp?.mainWindow
    ) {
        guard let edition = SampleDatabase.edition(of: profile, in: dataDirectory) else { return }
        let url = SampleDatabase.fileURL(edition, in: dataDirectory)
        // Asking first and refusing afterwards would be a question about
        // nothing.
        if let refusal = sampleResetRefusal(for: url) {
            quickActionError = refusal
            return
        }
        let step = UnsavedWork.Step.resettingSample(profile.name)
        let reset: @MainActor () -> Void = { [self] in
            sampleReset = beginSampleReset(of: profile, dataDirectory: dataDirectory)
        }
        guard holdsFile(at: url) else {
            return askAboutUnsavedWork(UnsavedWork(step: step, items: []), window) { answer in
                if case .discard = answer { reset() }
            }
        }
        confirmingUnsavedWork(before: step, window: window, then: reset)
    }

    /// Connects with `connect` once the open connection may go. `place` is
    /// the window that asks for it, as `sshPlace`.
    func confirmingConnect(
        _ step: UnsavedWork.Step = .connecting, from place: String? = nil, _ connect: @escaping @MainActor () async -> Void
    ) {
        // Asking first and refusing afterwards would be a question about
        // nothing.
        guard !isConnecting, !isResettingSample else { return }
        confirmingUnsavedWork(before: step) { [self] in
            guard beginConnect() else { return }
            chosenSSHPlace = place
            Task { await connect() }
        }
    }

    /// Whether the app may quit, after one question for every open window.
    public static func mayQuit() -> Bool {
        quitIsApproved || mayQuit(openWorkspaces.allObjects, windows: NSApp?.windows ?? [], ask: UnsavedWorkAlert.ask)
    }

    /// The same before the store is deleted, which also takes the texts that
    /// quitting keeps.
    static func mayReset() -> Bool {
        mayQuit(openWorkspaces.allObjects, step: .resetting, windows: NSApp?.windows ?? [], ask: UnsavedWorkAlert.ask)
    }

    /// The text of a cell still being edited is named as such: staging it
    /// takes another turn of the main queue, and the app has to know now.
    static func mayQuit(
        _ workspaces: [WorkspaceViewModel], step: UnsavedWork.Step = .quitting, windows: [NSWindow] = [],
        ask: UnsavedWork.Asker
    ) -> Bool {
        let each = workspaces.map { $0.unsavedWork(before: step) }
        var work = UnsavedWork(
            step: step, items: each.flatMap(\.items), mayFinishOnServer: each.contains(where: \.mayFinishOnServer)
        )
        if windows.contains(where: { GridEditStaging.hasUnstagedCellText(in: $0) }) { work.items.append(.cellText) }
        guard !work.items.isEmpty else { return true }
        if work.items.count == 1 { work.save = each.lazy.compactMap(\.save).first }
        var mayQuit = false
        // Without a window the answer is there when `ask` returns.
        ask(work, nil) { answer in
            switch answer {
            case .cancel, .export:
                mayQuit = false
            case .save:
                // Nothing that takes longer is offered here.
                _ = work.save?()
                mayQuit = workspaces.allSatisfy { $0.unsavedWork(before: step).items.isEmpty }
            case .discard:
                for workspace in workspaces { workspace.discardTexts(before: step) }
                mayQuit = true
            }
        }
        return mayQuit
    }
}

extension Session {
    /// Whether a transaction takes back everything that runs in it. A server
    /// that commits at a schema change keeps what came before one, and MySQL
    /// also the rows of a table whose engine has no transactions
    /// (https://dev.mysql.com/doc/refman/8.4/en/nontransactional-tables.html).
    var undoesAll: Bool { supportsTransactions && dialect.transactions.ddl != .implicitCommit }
}

/// The question about unsaved work.
@MainActor
enum UnsavedWorkAlert {
    nonisolated static let listedItems = 5

    static func ask(
        _ work: UnsavedWork, in window: NSWindow?, answer: @escaping @MainActor (UnsavedWork.Answer) -> Void
    ) {
        let alert = make(for: work)
        let answers = answers(for: work)
        let reply = { (response: NSApplication.ModalResponse) in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            answer(answers.indices.contains(index) ? answers[index] : .cancel)
        }
        guard var window else {
            NSApp.activate()
            return reply(alert.runModal())
        }
        // A window that shows a sheet holds back the next one until the first
        // is gone, so the question goes on top of it.
        while let sheet = window.attachedSheet { window = sheet }
        alert.beginSheetModal(for: window) { reply($0) }
    }

    private static func answers(for work: UnsavedWork) -> [UnsavedWork.Answer] {
        let export: [UnsavedWork.Answer] = work.export == nil ? [] : [.export]
        return (work.save == nil ? [.discard] : [.save, .discard]) + export + [.cancel]
    }

    static func make(for work: UnsavedWork, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let running = work.items.filter(\.isRunning)
        alert.messageText = title(for: work.step, stopsWork: !running.isEmpty, bundle: bundle)
        alert.informativeText = [
            consequence(of: work, bundle: bundle),
            text(for: work.items.filter { !$0.isRunning }, before: work.step, bundle: bundle),
            text(forRunning: running, before: work.step, bundle: bundle),
            work.mayFinishOnServer
                ? String(localized: "The server may still finish what it is working on now.", bundle: bundle) : nil,
        ].compactMap(\.self).joined(separator: "\n\n")
        for answer in answers(for: work) {
            let button = alert.addButton(
                withTitle: title(for: answer, to: work.step, stopsWork: !running.isEmpty, bundle: bundle)
            )
            // AppKit gives Return to the first button, and Escape to one
            // titled "Cancel" in English only.
            switch answer {
            case .save: button.keyEquivalent = "\r"
            case .discard:
                // The key AppKit gives a button titled "Don't Save".
                button.keyEquivalent = work.save == nil ? "" : "d"
                button.keyEquivalentModifierMask = work.save == nil ? [] : .command
                button.hasDestructiveAction = true
            // AppKit gives keys to some titles by itself.
            case .export: button.keyEquivalent = ""
            case .cancel: button.keyEquivalent = work.save == nil ? "\r" : "\u{1b}"
            }
        }
        if work.save == nil, let cancel = alert.buttons.last { alert.answerEscape(with: cancel) }
        return alert
    }

    private static func title(for step: UnsavedWork.Step, stopsWork: Bool, bundle: Bundle) -> String {
        switch step {
        case .closingTabs where stopsWork: String(localized: "Close while work is running?", bundle: bundle)
        case .closingWindow where stopsWork: String(localized: "Close the window while work is running?", bundle: bundle)
        case .disconnecting where stopsWork: String(localized: "Disconnect while work is running?", bundle: bundle)
        case .connecting where stopsWork: String(localized: "Connect while work is running?", bundle: bundle)
        case .quitting where stopsWork: String(localized: "Quit BerryDB while work is running?", bundle: bundle)
        case .rereading where stopsWork: String(localized: "Reload the rows while a statement is running?", bundle: bundle)
        case .replacingResults where stopsWork: String(localized: "Replace the results while a statement is running?", bundle: bundle)
        case .closingTabs: String(localized: "Close without saving?", bundle: bundle)
        case .closingWindow: String(localized: "Close the window without saving?", bundle: bundle)
        case .disconnecting: String(localized: "Disconnect without saving?", bundle: bundle)
        case .connecting: String(localized: "Connect without saving?", bundle: bundle)
        case .reconnecting: String(localized: "Reconnect without saving?", bundle: bundle)
        case .rereading: String(localized: "Reload the rows without saving?", bundle: bundle)
        case .replacingResults: String(localized: "Replace the results without saving?", bundle: bundle)
        case .deletingConnection(let name): String(localized: "Delete the connection “\(name)”?", bundle: bundle)
        case .resettingSample(let name): String(localized: "Reset the sample “\(name)”?", bundle: bundle)
        case .quitting: String(localized: "Quit BerryDB without saving?", bundle: bundle)
        case .resetting: String(localized: "Delete all local data and quit?", bundle: bundle)
        }
    }

    /// What the step itself takes, beside unsaved work.
    private static func consequence(of work: UnsavedWork, bundle: Bundle) -> String? {
        switch work.step {
        case .deletingConnection:
            text(forDeleting: work.contents, bundle: bundle)
        case .resettingSample:
            String(
                localized: "The sample gets its original tables and rows back. Every change made in it is lost. No other connection or file is touched.",
                bundle: bundle
            )
        default: nil
        }
    }

    private static func title(
        for answer: UnsavedWork.Answer, to step: UnsavedWork.Step, stopsWork: Bool, bundle: Bundle
    ) -> String {
        switch answer {
        case .save: String(localized: "Save", bundle: bundle)
        case .discard where step.alwaysAsks:
            if case .resettingSample = step {
                String(localized: "Reset Sample", bundle: bundle)
            } else {
                String(localized: "Delete", bundle: bundle)
            }
        case .discard where step.deletesStore: String(localized: "Reset & Quit", bundle: bundle)
        case .discard where stopsWork:
            switch step {
            case .quitting: String(localized: "Quit Anyway", bundle: bundle)
            case .disconnecting: String(localized: "Disconnect Anyway", bundle: bundle)
            case .connecting: String(localized: "Connect Anyway", bundle: bundle)
            case .rereading: String(localized: "Reload Anyway", bundle: bundle)
            case .replacingResults: String(localized: "Replace Anyway", bundle: bundle)
            default: String(localized: "Close Anyway", bundle: bundle)
            }
        case .discard: String(localized: "Discard Changes", bundle: bundle)
        case .export: String(localized: "Export Names…", bundle: bundle)
        case .cancel: String(localized: "Cancel", bundle: bundle)
        }
    }

    /// What goes with a connection and what stays. A count of nothing is left
    /// out, and without counts the question still names every kind.
    private static func text(forDeleting contents: ConnectionContents?, bundle: Bundle) -> String {
        var gone = [
            String(localized: "Settings, saved passwords and MCP access", bundle: bundle),
            String(localized: "Editor texts and the stored schema with its changes", bundle: bundle),
        ]
        if let contents {
            gone += counts(of: contents, bundle: bundle)
        } else {
            gone.append(String(
                localized: "Statement history, artifacts, saved plans and diagrams, named points of the schema, names, descriptions and answers about tables and columns, conversations with the assistant", bundle: bundle
            ))
        }
        let title = String(localized: "What BerryDB keeps for this connection goes with it:", bundle: bundle)
        let list = ([title] + gone.map { "• " + $0 }).joined(separator: "\n")
        let savedQueries = contents?.savedQueries ?? 0
        let queries = savedQueries > 0
            ? String(localized: "Saved queries stay, in folders with the name of the connection, and can be used from every connection: \(savedQueries)", bundle: bundle)
            : String(localized: "Saved queries stay, in folders with the name of the connection, and can be used from every connection.", bundle: bundle)
        let rest = String(localized: "Backup files stay too. The database itself is not changed.", bundle: bundle)
        return [list, queries + "\n" + rest].joined(separator: "\n\n")
    }

    /// The question before the data of connections deleted earlier goes.
    static func text(forDeletingLeftovers contents: ConnectionContents, bundle: Bundle = berryModuleBundle) -> String {
        let gone = [String(localized: "Editor texts, stored schemas and settings", bundle: bundle)] + counts(of: contents, bundle: bundle)
        let title = String(localized: "This goes from this Mac:", bundle: bundle)
        let list = ([title] + gone.map { "• " + $0 }).joined(separator: "\n")
        let rest = String(localized: "Saved queries, backup files and the connections in the list stay. This cannot be undone.", bundle: bundle)
        return list + "\n\n" + rest
    }

    private static func counts(of contents: ConnectionContents, bundle: Bundle) -> [String] {
        var gone: [String] = []
        if contents.statements > 0 {
            gone.append(String(localized: "Statements in the history: \(contents.statements)", bundle: bundle))
        }
        if contents.results > 0 { gone.append(String(localized: "Artifacts: \(contents.results)", bundle: bundle)) }
        if contents.plans > 0 { gone.append(String(localized: "Saved plans: \(contents.plans)", bundle: bundle)) }
        if contents.diagrams > 0 { gone.append(String(localized: "Saved diagrams: \(contents.diagrams)", bundle: bundle)) }
        if contents.schemaPoints > 0 {
            gone.append(String(localized: "Named points of the schema: \(contents.schemaPoints)", bundle: bundle))
        }
        if contents.annotations > 0 {
            gone.append(String(localized: "Names, descriptions and answers about tables and columns: \(contents.annotations)", bundle: bundle))
        }
        if contents.conversations > 0 {
            gone.append(String(localized: "Conversations with the assistant: \(contents.conversations)", bundle: bundle))
        }
        return gone
    }

    private static func text(for items: [UnsavedWork.Item], before step: UnsavedWork.Step, bundle: Bundle) -> String? {
        guard !items.isEmpty else { return nil }
        let lines = items.map { line(for: $0, before: step, bundle: bundle) }
        return ([String(localized: "This would be lost:", bundle: bundle)] + list(lines, bundle: bundle)).joined(separator: "\n")
    }

    /// The first of `lines` as a list, and how many more there are.
    nonisolated static func list(_ lines: [String], bundle: Bundle = berryModuleBundle) -> [String] {
        // A list of one more than fits shows that one instead of counting it.
        let listed = lines.count <= listedItems + 1 ? lines[...] : lines.prefix(listedItems)
        let more = lines.count - listed.count
        return listed.map { "• " + $0 } + (more > 0 ? [String(localized: "And \(more) more", bundle: bundle)] : [])
    }

    /// Never cut: each line says what stays behind.
    private static func text(forRunning items: [UnsavedWork.Item], before step: UnsavedWork.Step, bundle: Bundle) -> String? {
        guard !items.isEmpty else { return nil }
        return ([String(localized: "Still running:", bundle: bundle)] + items.map { "• " + line(for: $0, before: step, bundle: bundle) })
            .joined(separator: "\n")
    }

    private static func line(for item: UnsavedWork.Item, before step: UnsavedWork.Step, bundle: Bundle) -> String {
        switch item {
        case .rowChanges(let count, let title):
            String(localized: "Row changes in “\(title)”: \(count)", bundle: bundle)
        case .text(let title):
            String(localized: "Text of “\(title)”", bundle: bundle)
        case .annotation(let label):
            label
        case .tableDesign(let table):
            String(localized: "Edited structure of “\(table)”", bundle: bundle)
        case .newTable:
            String(localized: "New table, not created yet", bundle: bundle)
        case .plannedChanges(let count, let database):
            String(localized: "Changes planned on the diagrams of “\(database)”: \(count)", bundle: bundle)
        case .document(let title):
            String(localized: "Edited document in “\(title)”", bundle: bundle)
        case .cellText:
            String(localized: "Text being typed in a cell", bundle: bundle)
        case .openTransaction:
            String(localized: "Open transaction, to be rolled back", bundle: bundle)
        case .transactionAtRisk:
            String(localized: "Open transaction: it may be rolled back when its running statement stops", bundle: bundle)
        case .runningBackup(let name):
            String(localized: "Backup “\(name)”: it stops, and no backup is saved", bundle: bundle)
        case .runningRestore(let file, isUndone: true):
            String(localized: "Restore of “\(file)”: it stops and is undone", bundle: bundle)
        case .runningRestore(let file, isUndone: false):
            String(localized: "Restore of “\(file)”: it stops, and what is already committed stays", bundle: bundle)
        case .runningReplace(let file):
            String(localized: "Restore of “\(file)”: it stops, and a collection that was dropped to be replaced stays empty or incomplete", bundle: bundle)
        case .runningImport(let file, isUndone: true):
            String(localized: "Import of “\(file)”: it stops and is undone", bundle: bundle)
        case .runningImport(let file, isUndone: false):
            String(localized: "Import of “\(file)”: it stops, and what is already committed stays", bundle: bundle)
        case .runningClient(let client, let file):
            String(localized: "\(client) with “\(file)”: BerryDB cannot stop it, so it may go on by itself", bundle: bundle)
        case .runningScript(let title):
            String(localized: "Statements in “\(title)”: they stop, and what is already committed stays", bundle: bundle)
        case .runningWork(let title):
            String(localized: "“\(title)”: it stops, and no file is saved", bundle: bundle)
        case .runningReading(let table, let keepsNumbers) where !keepsNumbers || step.deletesNumbers:
            String(localized: "Reading of the rows of “\(table)”: it stops, and no number of it is kept", bundle: bundle)
        case .runningReading(let table, _):
            String(localized: "Reading of the rows of “\(table)”: it stops and cannot go on later, and the numbers so far are kept", bundle: bundle)
        }
    }
}

extension NSAlert {
    /// Whether the first button was pressed. Without a window the question
    /// stands in front of the app.
    func isConfirmed(over window: NSWindow?) async -> Bool {
        guard var window else {
            NSApp.activate()
            return runModal() == .alertFirstButtonReturn
        }
        while let sheet = window.attachedSheet { window = sheet }
        return await beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    /// A button has one key equivalent, so a Cancel that answers Return
    /// needs a second, invisible one for Escape.
    func answerEscape(with cancel: NSButton) {
        let escape = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
        escape.keyEquivalent = "\u{1b}"
        escape.frame = .zero
        escape.isBordered = false
        escape.refusesFirstResponder = true
        escape.setAccessibilityElement(false)
        layout()
        window.contentView?.addSubview(escape)
    }
}
