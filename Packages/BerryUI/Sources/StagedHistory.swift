import BerryCore

/// Everything that is staged on a grid, by the key of a stored row or the
/// number of a new one, so that it holds wherever the grid shows the row.
struct Staged: UndoState {
    var changeSet: ChangeSet?
    var newRows: [NewRow] = []

    var size: Int { (changeSet?.count ?? 0) + newRows.count }

    static func == (left: Staged, right: Staged) -> Bool {
        left.changeSet?.changes == right.changeSet?.changes && left.newRows == right.newRows
    }
}

/// What a step of undo brings back.
protocol UndoState: Equatable {
    /// How much a copy of it takes, in entries.
    var size: Int { get }
}

typealias StagedHistory = UndoHistory<Staged>

/// The steps that led to what is staged on a grid, or to an edited document,
/// and those taken back.
/// Each holds everything that was staged before it or after it: the order of
/// the changes is that of the statements, and undoing one change in it by
/// another would not bring the order back. The copies share their rows.
struct UndoHistory<State: UndoState> {
    private struct Step {
        let name: String
        var staged: State
    }

    /// The oldest steps go beyond these limits, the second of which counts
    /// changed and new rows over all steps: a step copies the list of them, so
    /// a thousand edits after ten thousand pasted rows would hold ten million
    /// entries.
    static var maxSteps: Int { 200 }
    static var maxSize: Int { 400_000 }

    private var undone: [Step] = []
    private var done: [Step] = []

    var undoName: String? { done.last?.name }
    var redoName: String? { undone.last?.name }

    mutating func add(_ name: String, from before: State, to after: State) {
        guard before != after else { return }
        undone = []
        done.append(Step(name: name, staged: before))
        var size = done.reduce(0) { $0 + $1.staged.size }
        while done.count > Self.maxSteps || (size > Self.maxSize && done.count > 1) {
            size -= done.removeFirst().staged.size
        }
    }

    mutating func undo(from current: State) -> State? { Self.move(from: &done, to: &undone, current) }
    mutating func redo(from current: State) -> State? { Self.move(from: &undone, to: &done, current) }

    private static func move(from: inout [Step], to: inout [Step], _ current: State) -> State? {
        guard let step = from.popLast() else { return nil }
        to.append(Step(name: step.name, staged: current))
        return step.staged
    }

    /// Makes `change`, which `current` already has, in every step. A step it
    /// leaves without an effect goes.
    mutating func change(_ change: (inout State) -> Void, current: State) {
        for list in [\Self.done, \Self.undone] {
            var next = current
            var kept: [Step] = []
            for var step in self[keyPath: list].reversed() {
                change(&step.staged)
                if step.staged != next { kept.append(step) }
                next = step.staged
            }
            self[keyPath: list] = kept.reversed()
        }
    }
}
