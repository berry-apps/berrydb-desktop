import BerryDiagram
import BerryDriverKit

/// A chain of foreign keys between two tables, with the others of the same
/// length.
struct DiagramShownPath: Equatable {
    let start: TableRef
    let end: TableRef
    let paths: DiagramPaths
    fileprivate(set) var index = 0
    /// What was on the diagram before the first path was shown, so that the
    /// tables of one path go when the next one is shown.
    fileprivate var choice: DiagramChoice
    fileprivate var tables: Set<DiagramNodeID>
    /// What the diagram had once the path was added. A person can change it
    /// in between, and that change stays.
    fileprivate var choiceWithPath: DiagramChoice?

    var keys: [ForeignKeyConstraint] { paths.paths[index] }
    var names: [String] { DiagramPaths.tables(of: keys, from: start).map(\.name) }
}

extension DiagramTabState {
    /// Shows the shortest chain of foreign keys between two tables. Without
    /// one a message says so, and the diagram stays as it is.
    func showPath(from start: DiagramNodeID, to end: TableRef) {
        guard canChange, let reading, let first = reading.model.tables.first(where: { $0.id == start })?.ref else { return }
        searching?.cancel()
        announce(DiagramText.lookingForPath(from: first, to: end), for: .seconds(60))
        let around = reading.model.tables.map(\.ref) + [end]
        searching = Task {
            do {
                let keys = try await loader.keys(around: around)
                let paths = try await Self.paths(from: first, to: end, in: keys)
                guard !Task.isCancelled else { return }
                guard !paths.paths.isEmpty else {
                    return announce(DiagramText.noPath(from: first, to: end, on: driver), for: Self.errorDuration)
                }
                guard canChange, let reading = self.reading else { return }
                path = DiagramShownPath(
                    start: first, end: end, paths: paths, choice: reading.choice, tables: Set(reading.model.tables.map(\.id))
                )
                showPath(at: 0)
            } catch {
                guard !Task.isCancelled else { return }
                announce(DiagramText.pathNotRead(DiagramText.reason(for: error)), for: Self.errorDuration)
            }
        }
    }

    private nonisolated static func paths(
        from start: TableRef, to end: TableRef, in keys: [ForeignKeyConstraint]
    ) async throws -> DiagramPaths {
        try DiagramPaths(from: start, to: end, in: keys)
    }

    func stepPath(isBack: Bool) {
        guard let path, canChange else { return }
        let count = path.paths.paths.count
        showPath(at: (path.index + (isBack ? count - 1 : 1)) % count)
    }

    private func showPath(at index: Int) {
        guard var path, let reading, let drawing else { return }
        if let earlier = path.choiceWithPath, earlier != reading.choice {
            (path.choice, path.tables) = (reading.choice, Set(reading.model.tables.map(\.id)))
        }
        path.index = index
        let missing = DiagramModelBuilder.tables(DiagramPaths.tables(of: path.keys, from: path.start), besides: [])
            .filter { !path.tables.contains(DiagramNodeID($0)) }
        var choice = path.choice
        if !missing.isEmpty { choice.add(missing) }
        path.choiceWithPath = choice
        self.path = path
        let target = DiagramTarget.keys(path.keys.map(DiagramRelationship.id(of:)))
        if choice == reading.choice, drawing.contains(target) {
            wanted = target
            announce(DiagramText.shown(path), for: Self.messageDuration)
        } else {
            add(.path(missing, keys: path.keys.map(DiagramRelationship.id(of:)), choice: path.choice))
        }
    }

    func closePath() { path = nil }

    /// Nil when the server did not say which columns a key joins.
    var pathJoin: String? {
        path.flatMap { DiagramPaths.join($0.keys, from: $0.start, dialect: loader.dialect) }
    }

    func copyPathJoin() {
        guard let path, let join = pathJoin else { return }
        GridCopy.write(join, formulaProtected: false, to: pasteboard)
        announce(DiagramText.joinCopied(tableCount: path.keys.count + 1), for: Self.messageDuration)
    }
}
