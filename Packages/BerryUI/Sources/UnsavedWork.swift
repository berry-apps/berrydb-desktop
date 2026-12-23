import AppKit
import BerryCore

/// What a step that closes tabs or the connection would take with it.
@MainActor
struct UnsavedWork {
    enum Step: Sendable {
        case closingTabs
        case closingWindow
        case disconnecting
        case connecting
        case reconnecting
        case deletingConnection
        case quitting

        /// Whether an editor's text comes back from the store when the
        /// connection is opened again. A closed tab's stored text is deleted,
        /// and that of a deleted connection is never read again.
        var keepsStoredText: Bool {
            switch self {
            case .closingTabs, .deletingConnection: false
            case .closingWindow, .disconnecting, .connecting, .reconnecting, .quitting: true
            }
        }

        /// Whether the server rolls an open transaction back. A tab can close
        /// without ending it, and the one of a dead connection is gone.
        var endsTransaction: Bool {
            switch self {
            case .closingTabs, .reconnecting: false
            case .closingWindow, .disconnecting, .connecting, .deletingConnection, .quitting: true
            }
        }
    }

    enum Item: Equatable, Sendable {
        case rowChanges(count: Int, in: String)
        case text(of: String)
        case tableDesign(of: String)
        case newTable
        case document(in: String)
        case openTransaction
    }

    enum Answer: Sendable {
        case save
        case discard
        case cancel
    }

    /// Asks in `window`, or without one in front of the app, and passes the
    /// answer on.
    typealias Asker = @MainActor (UnsavedWork, NSWindow?, @escaping @MainActor (Answer) -> Void) -> Void

    let step: Step
    var items: [Item]
    /// Saves all of `items` without a further question, when that is possible.
    var save: (@MainActor () -> Void)?
}

extension WorkspaceViewModel {
    /// What `step` would lose of `tabs`, or of the whole workspace.
    func unsavedWork(in tabs: [WorkspaceTab]? = nil, before step: UnsavedWork.Step) -> UnsavedWork {
        let affected = (tabs ?? self.tabs).map { (tab: $0, items: unsavedItems(of: $0, before: step)) }
        var work = UnsavedWork(step: step, items: affected.flatMap(\.items))
        if step.endsTransaction, transaction.isActive { work.items.append(.openTransaction) }
        if work.items.count == 1, let only = affected.first(where: { !$0.items.isEmpty }), case .text = work.items[0] {
            work.save = savingText(of: only.tab)
        }
        return work
    }

    public func hasUnsavedChanges(_ tab: WorkspaceTab) -> Bool {
        !unsavedItems(of: tab, before: .closingTabs).isEmpty
    }

    private func unsavedItems(of tab: WorkspaceTab, before step: UnsavedWork.Step) -> [UnsavedWork.Item] {
        switch tab {
        case .table(let state):
            return Self.rowChanges(state.pendingCount, in: tab.title)
        case .editor(let document):
            let rows = document.results.reduce(0) { $0 + $1.editing.pendingCount }
            let losesText = document.isDirty && !(step.keepsStoredText && comesBack(document))
            return Self.rowChanges(rows, in: tab.title) + (losesText ? [.text(of: tab.title)] : [])
        case .alterTable(let draft):
            return draft.hasEdits ? [.tableDesign(of: draft.original.name)] : []
        case .tool(.newTable):
            return newTableDraft?.hasEdits == true ? [.newTable] : []
        case .collection(let state):
            return state.isEditingDocument ? [.document(in: tab.title)] : []
        case .mongoShell(let state):
            return state.isDirty ? [.text(of: tab.title)] : []
        case .qdrantQuery(let state):
            return state.isDirty ? [.text(of: tab.title)] : []
        case .elasticsearchQuery(let state):
            return state.isDirty ? [.text(of: tab.title)] : []
        case .tool, .mermaidDiagram:
            return []
        }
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
    private func savingText(of tab: WorkspaceTab) -> (@MainActor () -> Void)? {
        if case .editor(let document) = tab, document.fileURL != nil {
            return { [weak self] in
                do {
                    try document.saveToFile()
                } catch {
                    self?.fileOpenError = error.localizedDescription
                }
            }
        }
        guard linkedSavedQuery(of: tab) != nil else { return nil }
        return { [weak self] in self?.updateLinkedSavedQuery(of: tab) }
    }

    /// Runs `action`, after a question when `step` would lose something: one
    /// for all of `tabs` together. Without `tabs` the whole workspace is
    /// meant.
    ///
    /// The text of a cell still being edited counts too, so it is staged
    /// first.
    func confirmingUnsavedWork(
        in tabs: [WorkspaceTab]? = nil, before step: UnsavedWork.Step,
        window: NSWindow? = NSApp?.keyWindow ?? NSApp?.mainWindow,
        then action: @escaping @MainActor () -> Void
    ) {
        GridEditStaging.endAnyCellEditing(in: window) { [self] in
            let work = unsavedWork(in: tabs, before: step)
            guard !work.items.isEmpty else { return action() }
            askAboutUnsavedWork(work, window) { [self] answer in
                switch answer {
                case .cancel:
                    return
                case .save:
                    work.save?()
                    // A save that failed has said why, and the text is still
                    // only here.
                    guard unsavedWork(in: tabs, before: step).items.isEmpty else { return }
                case .discard:
                    break
                }
                action()
            }
        }
    }

    /// Connects with `connect` once the open connection may go.
    func confirmingConnect(
        _ step: UnsavedWork.Step = .connecting, _ connect: @escaping @MainActor () async -> Void
    ) {
        // Asking first and refusing afterwards would be a question about
        // nothing.
        guard !isConnecting else { return }
        confirmingUnsavedWork(before: step) { [self] in
            guard beginConnect() else { return }
            Task { await connect() }
        }
    }

    /// Whether the app may quit, after one question for every open window.
    public static func mayQuit() -> Bool {
        mayQuit(openWorkspaces.allObjects, ask: UnsavedWorkAlert.ask)
    }

    static func mayQuit(_ workspaces: [WorkspaceViewModel], ask: UnsavedWork.Asker) -> Bool {
        let each = workspaces.map { $0.unsavedWork(before: .quitting) }
        var work = UnsavedWork(step: .quitting, items: each.flatMap(\.items))
        guard !work.items.isEmpty else { return true }
        if work.items.count == 1 { work.save = each.lazy.compactMap(\.save).first }
        var mayQuit = false
        // Without a window the answer is there when `ask` returns.
        ask(work, nil) { answer in
            switch answer {
            case .cancel:
                mayQuit = false
            case .save:
                work.save?()
                mayQuit = workspaces.allSatisfy { $0.unsavedWork(before: .quitting).items.isEmpty }
            case .discard:
                mayQuit = true
            }
        }
        return mayQuit
    }
}

/// The question about unsaved work.
@MainActor
enum UnsavedWorkAlert {
    static let listedItems = 5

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
        work.save == nil ? [.discard, .cancel] : [.save, .discard, .cancel]
    }

    static func make(for work: UnsavedWork, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title(for: work.step, bundle: bundle)
        alert.informativeText = text(for: work.items, bundle: bundle)
        for answer in answers(for: work) {
            let button = alert.addButton(withTitle: title(for: answer, bundle: bundle))
            // AppKit gives Return to the first button, and Escape to one
            // titled "Cancel" in English only.
            switch answer {
            case .save: button.keyEquivalent = "\r"
            case .discard:
                button.keyEquivalent = ""
                button.hasDestructiveAction = true
            case .cancel: button.keyEquivalent = work.save == nil ? "\r" : "\u{1b}"
            }
        }
        if work.save == nil, let cancel = alert.buttons.last { addEscape(for: cancel, to: alert) }
        return alert
    }

    /// A button has one key equivalent, so a Cancel that answers Return
    /// needs a second, invisible one for Escape.
    private static func addEscape(for cancel: NSButton, to alert: NSAlert) {
        let escape = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
        escape.keyEquivalent = "\u{1b}"
        escape.frame = .zero
        escape.isBordered = false
        escape.refusesFirstResponder = true
        escape.setAccessibilityElement(false)
        alert.layout()
        alert.window.contentView?.addSubview(escape)
    }

    private static func title(for step: UnsavedWork.Step, bundle: Bundle) -> String {
        switch step {
        case .closingTabs: String(localized: "Close without saving?", bundle: bundle)
        case .closingWindow: String(localized: "Close the window without saving?", bundle: bundle)
        case .disconnecting: String(localized: "Disconnect without saving?", bundle: bundle)
        case .connecting: String(localized: "Connect without saving?", bundle: bundle)
        case .reconnecting: String(localized: "Reconnect without saving?", bundle: bundle)
        case .deletingConnection: String(localized: "Delete the connection without saving?", bundle: bundle)
        case .quitting: String(localized: "Quit BerryDB without saving?", bundle: bundle)
        }
    }

    private static func title(for answer: UnsavedWork.Answer, bundle: Bundle) -> String {
        switch answer {
        case .save: String(localized: "Save", bundle: bundle)
        case .discard: String(localized: "Discard Changes", bundle: bundle)
        case .cancel: String(localized: "Cancel", bundle: bundle)
        }
    }

    private static func text(for items: [UnsavedWork.Item], bundle: Bundle) -> String {
        var lines = [String(localized: "This would be lost:", bundle: bundle)]
        // A list of one more than fits shows that one instead of counting it.
        let listed = items.count <= listedItems + 1 ? items[...] : items.prefix(listedItems)
        lines += listed.map { "• " + line(for: $0, bundle: bundle) }
        if listed.count < items.count {
            lines.append(String(localized: "And \(items.count - listed.count) more", bundle: bundle))
        }
        return lines.joined(separator: "\n")
    }

    private static func line(for item: UnsavedWork.Item, bundle: Bundle) -> String {
        switch item {
        case .rowChanges(let count, let title):
            String(localized: "Row changes in “\(title)”: \(count)", bundle: bundle)
        case .text(let title):
            String(localized: "Text of “\(title)”", bundle: bundle)
        case .tableDesign(let table):
            String(localized: "Edited structure of “\(table)”", bundle: bundle)
        case .newTable:
            String(localized: "New table, not created yet", bundle: bundle)
        case .document(let title):
            String(localized: "Edited document in “\(title)”", bundle: bundle)
        case .openTransaction:
            String(localized: "Open transaction, to be rolled back", bundle: bundle)
        }
    }
}
