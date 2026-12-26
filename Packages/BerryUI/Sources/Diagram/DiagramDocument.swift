import BerryDiagram
import BerryDriverKit
import Foundation
import Observation

/// What undo goes back to.
struct DiagramStepBack {
    let reading: DiagramReading
    let board: DiagramBoard
    let expanded: Set<DiagramNodeID>
    /// What was still to be laid out then.
    let arrangement: DiagramArrangement?
    /// Tells whether it was made before or after a planned schema edit.
    var stamp: Int
}

/// Which tables are laid out again.
enum DiagramArrangement: Equatable {
    case all
    case some(Set<DiagramNodeID>)
}

/// What a person arranged. The tabs of a kept diagram, one in each window,
/// look at the same one, so that there is one writer and one list of steps to
/// undo. A diagram without a name has one of its own.
@MainActor
@Observable
final class DiagramDocument {
    /// False when the diagram is not in the store.
    typealias Save = @MainActor (KeptDiagram) throws -> Bool

    static let undoLimit = 100

    let id: UUID?
    var name: String
    var database: String
    /// It stays on the screen of the windows that show it, and can be saved
    /// again from there.
    var isDeleted = false
    /// What was chosen since counts from these tables, in every window.
    private(set) var subject: DiagramSubject?
    private let save: Save?

    /// Where the tables are, with the last change of a person. Nil for a
    /// diagram that is not kept.
    @ObservationIgnored var board: DiagramBoard?
    /// The tables whose cards a person opened to all of their columns.
    @ObservationIgnored var expanded: Set<DiagramNodeID> = []
    /// Set until a window has laid it out.
    @ObservationIgnored var arrangement: DiagramArrangement?
    /// The tables and the choices of a kept diagram, with the last change.
    /// What it says about the tables is what the window read that made it.
    @ObservationIgnored var reading: DiagramReading?
    /// Counts the changes: what was laid out before the last one is not kept.
    @ObservationIgnored var version = 0
    var known: [String: Set<String>] = [:]
    /// The steps to undo, and those that were undone.
    var done: [DiagramStepBack] = []
    var undone: [DiagramStepBack] = []

    @ObservationIgnored private(set) var written: KeptDiagram?
    @ObservationIgnored private var writing: Task<Void, Never>?

    init(database: String) {
        id = nil
        name = ""
        self.database = database
        subject = nil
        save = nil
    }

    init(id: UUID, name: String, kept: KeptDiagram, save: @escaping Save) {
        self.id = id
        self.name = name
        database = kept.database
        self.save = save
        subject = .saved(id, kept.refs, name: name, catalog: kept.catalog)
        known = kept.known
        (board, expanded, written) = (kept.board, kept.expanded, kept)
    }

    /// The one that the open tabs show, in whichever window.
    static func open(_ id: UUID) -> DiagramDocument? { DiagramTabState.openTabs.allObjects.first { $0.document.id == id }?.document }

    private var tabs: [DiagramTabState] { DiagramTabState.openTabs.allObjects.filter { $0.document === self } }

    var choice: DiagramChoice {
        if let reading { return reading.choice }
        var choice = DiagramChoice()
        if let written { choice.likely = DiagramLikelyChoice(isShown: written.showsLikely, hidden: written.hiddenLikely) }
        return choice
    }

    /// Has to come before each change that can be undone.
    func remember(_ step: DiagramStepBack) {
        undone = []
        done = (done + [step]).suffix(Self.undoLimit)
    }

    /// Keeps where the window that made the last change put the cards, and
    /// shows it in the others.
    func settle(_ board: DiagramBoard, by tab: DiagramTabState) {
        (self.board, arrangement) = (board, nil)
        for other in tabs where other !== tab { other.follow() }
        writeSoon(from: tab)
    }

    /// Has another window lay out what this one cannot.
    func handOver(from tab: DiagramTabState) {
        tabs.first { $0 !== tab && $0.canLayOut }?.layOutAgain()
    }

    /// Tables that have another name now, or were only planned before, keep
    /// their places. The steps to undo name the tables of before, so they go.
    func follow(_ tables: [DiagramNodeID: TableRef], as subject: DiagramSubject) {
        guard !tables.isEmpty else { return }
        let ids = tables.mapValues { DiagramNodeID($0) }
        board?.follow(ids)
        expanded = Set(expanded.map { ids[$0] ?? $0 })
        reading?.choice.follow(tables)
        if self.subject != nil { self.subject = subject }
        (done, undone) = ([], [])
    }

    // MARK: Writing

    /// Soon, and not with every step of a change. Not for a scroll.
    func writeSoon(from tab: DiagramTabState) {
        guard id != nil else { return }
        writing?.cancel()
        writing = Task {
            try? await Task.sleep(nanoseconds: Duration.milliseconds(500).nanoseconds)
            if !Task.isCancelled, tab.kept()?.isArranged(like: written) == false { write(from: tab) }
        }
    }

    /// Now, with the part that a window looks at.
    func write(from tab: DiagramTabState? = nil) {
        writing?.cancel()
        guard let save, !isDeleted, let tab = tab ?? tabs.first, let kept = tab.kept(), kept != written else { return }
        do {
            if try save(kept) { written = kept } else { isDeleted = true }
        } catch {
            tab.announce(DiagramText.notWritten(error.localizedDescription), for: DiagramTabState.errorDuration)
        }
    }

    /// After it was put into the store again.
    func isKeptAgain(as kept: KeptDiagram, named name: String) { (self.name, written, isDeleted) = (name, kept, false) }
}
