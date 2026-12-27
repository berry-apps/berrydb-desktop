import BerryDataSourceKit
import Foundation

/// A statement of the assistant in a tab, to tell it from what the user typed.
struct AssistantProposal {
    let tabID: String
    let conversation: UUID?
    /// Whether the tab was opened for it, so that it may be named after it.
    let isTabNew: Bool
    /// The proposal that stood in the tab before.
    let earlier: String?
    /// What the tab held right after it was put there.
    var text: String
    /// Whether the rest is still to come.
    var isArriving: Bool
}

/// What a tab remembers of its text, so that a proposal takes nothing away
/// that Undo cannot bring back.
struct ProposalPlace {
    /// Whether anything but a proposal changed the text. The editor then has
    /// steps to undo, also while the text is empty, and a text set from
    /// outside ends them.
    private(set) var wasEdited = false
    /// What Undo brings back in place of the proposal shown.
    private(set) var textBefore: String?
    private var isPlacing = false

    fileprivate var isChangedByEdit: Bool { !isPlacing && (!wasEdited || textBefore != nil) }

    fileprivate mutating func noteEdit() {
        wasEdited = true
        textBefore = nil
    }

    fileprivate mutating func begin(before: String?) {
        textBefore = before
        isPlacing = true
    }

    fileprivate mutating func end() { isPlacing = false }
}

/// A tab with one text that the user runs.
@MainActor
protocol ProposalTab: AnyObject {
    var title: String { get set }
    var pendingFocus: Bool { get set }
    /// The text of the tab, nil while it shows something else in its place.
    var proposalText: String? { get }
    /// Whether it is as a new tab is, with nothing of the user in it.
    var isBlank: Bool { get }
    /// Whether Save writes the text to a saved query or a file.
    var isSaved: Bool { get }
    var proposalPlace: ProposalPlace { get set }
    func write(proposal: String)
}

extension ProposalTab {
    /// Called at each change of the text. Writes only at the first one of the
    /// user, since the views observe the value.
    func textChanged() {
        if proposalPlace.isChangedByEdit { proposalPlace.noteEdit() }
    }

    /// `before` is what Undo brings back.
    func show(proposal: String, before: String? = nil) {
        proposalPlace.begin(before: before)
        write(proposal: proposal)
        proposalPlace.end()
    }
}

extension WorkspaceViewModel {
    private var conversation: UUID? { assistant?.aiSession?.threadSwitchID }

    /// The tab of the last proposal, unless the user changed, saved or closed
    /// it, or it is one of another conversation. The assistant links artifacts
    /// itself, so that link says nothing about the user.
    private var untouchedProposal: (tab: any ProposalTab, proposal: AssistantProposal)? {
        guard let proposal, proposal.conversation == conversation, let tab = tab(for: proposal.tabID)?.proposalTab,
              tab.proposalText == proposal.text, !tab.proposalPlace.wasEdited, !tab.isSaved
        else { return nil }
        return (tab, proposal)
    }

    /// Shows a statement that is still being written. This runs up to ten
    /// times a second and compares the text of one tab with the one before.
    func showPart(ofProposal text: String) {
        guard let proposal, proposal.isArriving, proposal.conversation == conversation else {
            return place(text, title: nil, inNewTab: false, isArriving: true)
        }
        // In a tab the user changed meanwhile it goes no further. The whole
        // statement then gets a tab of its own.
        guard let tab = untouchedProposal?.tab else { return }
        tab.show(proposal: text, before: tab.proposalPlace.textBefore)
        self.proposal?.text = tab.proposalText ?? text
    }

    /// Shows a whole statement of the assistant. It takes the place of an
    /// earlier one that nobody changed, and goes into a new tab otherwise: a
    /// text the user typed stays where it is.
    func showProposal(_ text: String, title: String?, inNewTab: Bool = false) {
        guard let (tab, last) = untouchedProposal, last.isArriving else {
            return place(text, title: title, inNewTab: inNewTab, isArriving: false)
        }
        if inNewTab, let earlier = last.earlier {
            tab.show(proposal: earlier)
            return place(text, title: title, inNewTab: true, isArriving: false)
        }
        tab.show(proposal: text, before: tab.proposalPlace.textBefore)
        if last.isTabNew, let title, !title.isEmpty { tab.title = title }
        proposal?.text = tab.proposalText ?? text
        proposal?.isArriving = false
        activeTabID = last.tabID
    }

    private func place(_ text: String, title: String?, inNewTab: Bool, isArriving: Bool) {
        let front = inNewTab ? nil : tabInFrontForProposal
        if let front {
            front.tab.show(proposal: text, before: front.tab.proposalText)
        } else {
            if dataSourceSession == nil { newEditorTab(text: text, title: title) } else { newQueryTab(text: text, title: title) }
            // Who is typing the next question keeps the keyboard.
            activeTab?.proposalTab?.pendingFocus = false
        }
        guard let activeTab, let tab = activeTab.proposalTab else { return }
        // A new tab for points opens with the form, which has no writes.
        if front == nil, tab.proposalText == nil { tab.show(proposal: text) }
        proposal = AssistantProposal(
            tabID: activeTab.id, conversation: conversation, isTabNew: front == nil, earlier: front?.earlier,
            text: tab.proposalText ?? text, isArriving: isArriving
        )
    }

    /// Only the tab in front: another one would change unseen. One that was
    /// typed in is not taken, even when it is empty again: Undo still brings
    /// back what stood there.
    private var tabInFrontForProposal: (tab: any ProposalTab, earlier: String?)? {
        guard let activeTab, let tab = activeTab.proposalTab, activeTab.takesQueries(of: dataSourceSession?.kind) else { return nil }
        if let last = untouchedProposal, last.proposal.tabID == activeTab.id { return (tab, last.proposal.text) }
        return tab.isBlank && !tab.proposalPlace.wasEdited ? (tab, nil) : nil
    }
}

// MARK: - Tabs

extension WorkspaceTab {
    var proposalTab: (any ProposalTab)? {
        switch self {
        case .editor(let document): document
        case .mongoShell(let state): state
        case .qdrantQuery(let state): state
        case .elasticsearchQuery(let state): state
        default: nil
        }
    }

    /// Whether the tab is of the kind the connected store runs, nil for SQL.
    func takesQueries(of kind: DataSourceKind?) -> Bool {
        switch self {
        case .editor: kind == nil
        case .mongoShell: kind == .document
        case .qdrantQuery: kind == .vector
        case .elasticsearchQuery: kind == .search
        default: false
        }
    }
}

extension EditorDocument: ProposalTab {
    var proposalText: String? { text }
    var isBlank: Bool {
        text.allSatisfy(\.isWhitespace) && !isSaved && artifactID == nil && !isDetached
    }
    var isSaved: Bool { savedQueryID != nil || fileURL != nil }
    func write(proposal: String) { text = proposal }
}

extension MongoShellTabState: ProposalTab {
    var proposalText: String? { text }
    var isBlank: Bool { text.allSatisfy(\.isWhitespace) && !isSaved && artifactID == nil }
    var isSaved: Bool { savedQueryID != nil }
    func write(proposal: String) { text = proposal }
}

extension QdrantQueryTabState: ProposalTab {
    var proposalText: String? { mode == .json ? rawJSON : nil }
    var isBlank: Bool { rawJSON == Self.blankText && !isDirty && !isSaved && artifactID == nil }
    var isSaved: Bool { savedQueryID != nil }
    /// The form cannot show every query, and half of one not at all.
    func write(proposal: String) {
        mode = .json
        rawJSON = proposal
    }
}

extension ElasticsearchQueryTabState: ProposalTab {
    var proposalText: String? { rawJSON }
    var isBlank: Bool {
        (rawJSON == Self.blankText || rawJSON.allSatisfy(\.isWhitespace)) && !isSaved && artifactID == nil
    }
    var isSaved: Bool { savedQueryID != nil }
    func write(proposal: String) { rawJSON = proposal }
}
