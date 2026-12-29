import BerryCore
import BerryDriverKit
import Foundation

/// Something that was written in a transaction that is still open. The names
/// and descriptions follow it once it is permanent.
struct UncommittedChange {
    enum Kind {
        case comments([CommentEdit])
        case renames(UncommittedRenames)
    }

    let session: Session
    let names: AnnotationTarget
    let kind: Kind
    /// The transaction is over, and the server gave no answer about it.
    var isUnanswered = false
}

/// How much was undone on a session by the time it was looked at.
struct UndoneWork: Equatable {
    private let rollbacks: Int
    /// Another one means that the former was lost, and its transaction too.
    private let connection: UUID

    init(on session: Session) {
        rollbacks = SessionStateTracker.shared.rollbackCount(for: session.id)
        connection = session.connection.id
    }
}

extension SchemaChange {
    /// Whether it gives a table, or what is in it, another name.
    var isRename: Bool {
        switch self {
        case .renameTable, .renameColumn, .renameIndex, .renameConstraint: true
        case .alterColumn(_, let old, let new): old.name != new.name
        default: false
        }
    }
}

/// The changes of one run that gave tables, or what is in them, other names.
struct UncommittedRenames {
    let changes: [SchemaChange]
    /// The database of the tables, as in `TableRef.catalog`.
    let database: String?
    /// As it was before the run.
    let undone: UndoneWork

    private func place(_ table: TableRef, named name: String? = nil) -> TableRef {
        TableRef(database: table.database, name: name ?? table.name, catalog: database)
    }

    /// Every name that a table had or got, also one in which something else
    /// was renamed.
    var tables: [TableRef] {
        changes.filter(\.isRename).flatMap { change -> [TableRef] in
            if case .renameTable(let table, let name) = change { return [place(table), place(table, named: name)] }
            return [place(change.table)]
        }
    }

    /// Whether an index or a constraint got another name.
    var namesConstraints: Bool {
        changes.contains { change in
            switch change {
            case .renameIndex, .renameConstraint: true
            default: false
            }
        }
    }

    /// A table on its way back to the name that it had first.
    private struct Followed {
        /// Its name on the server now.
        let name: TableRef
        var names: SchemaCatalog.Names
        /// Whether something was undone since one of its changes.
        var mayBeUndone = false
        /// Those that were followed, by the number of the run and of the
        /// change in it.
        var changes: [[Int]] = []
    }

    /// Of each of `runs`, the changes whose new names are there, given the
    /// names that the server has now.
    ///
    /// A table can have got several names in one transaction, and a ROLLBACK
    /// TO can have undone only the last ones. So the names are followed back
    /// from those of now, the last change first.
    ///
    /// A new name can also be one that was there before, as when a table was
    /// removed and another one got its name, or two exchanged theirs. Where
    /// something was undone since the run, the name that a table had first has
    /// to be gone too, or none of its changes counts. Nor do they when it has
    /// the same names in it as before them, as after an exchange.
    static func kept(of runs: [UncommittedRenames], in tables: [TableRef: SchemaCatalog.Names], now: UndoneWork) -> [[SchemaChange]] {
        var before: [TableRef: Followed] = [:]
        for (name, names) in tables { before[name] = Followed(name: name, names: names) }
        var kept: Set<[Int]> = []
        for (number, run) in runs.enumerated().reversed() {
            for (place, change) in run.changes.enumerated().reversed() {
                guard let table = run.takeBack(change, in: &before, mayBeUndone: run.undone != now) else { continue }
                kept.insert([number, place])
                before[table]?.changes.append([number, place])
                if run.undone != now { before[table]?.mayBeUndone = true }
            }
        }
        for (first, table) in before where table.mayBeUndone {
            let isAsBefore = first == table.name ? table.names == tables[first] : tables[first] != nil
            if isAsBefore { kept.subtract(table.changes) }
        }
        return runs.enumerated().map { number, run in
            run.changes.enumerated().filter { kept.contains([number, $0.offset]) }.map(\.element)
        }
    }

    /// Gives what `change` renamed its old name in `tables`, and returns the
    /// table under the name it had before. Nil when the new name is not
    /// there, and for a change of something else.
    private func takeBack(_ change: SchemaChange, in tables: inout [TableRef: Followed], mayBeUndone: Bool) -> TableRef? {
        if case .renameTable(let table, let name) = change {
            let (old, new) = (place(table), place(table, named: name))
            guard let found = tables[new], !mayBeUndone || tables[old] == nil else { return nil }
            tables[new] = nil
            tables[old] = found
            return old
        }
        let table = place(change.table)
        guard var names = tables[table]?.names else { return nil }
        func takeBack(_ old: String, _ new: String, _ kind: WritableKeyPath<SchemaCatalog.Names, Set<String>>) -> Bool {
            guard names[keyPath: kind].contains(new), !mayBeUndone || !names[keyPath: kind].contains(old) else { return false }
            names[keyPath: kind].remove(new)
            names[keyPath: kind].insert(old)
            return true
        }
        let isThere: Bool
        switch change {
        case .renameColumn(_, let from, let to): isThere = takeBack(from, to, \.columns)
        case .alterColumn(_, let from, let to) where from.name != to.name: isThere = takeBack(from.name, to.name, \.columns)
        case .renameIndex(_, let from, let to): isThere = takeBack(from, to, \.indexes)
        case .renameConstraint(_, let from, let to) where names.keys.contains(to):
            isThere = takeBack(from, to, \.keys)
            // Its index had the old name too.
            if isThere { _ = takeBack(from, to, \.indexes) }
        case .renameConstraint(_, let from, let to): isThere = takeBack(from, to, \.checks)
        default: isThere = false
        }
        guard isThere else { return nil }
        tables[table]?.names = names
        return table
    }
}

extension WorkspaceViewModel {
    /// Whether the names of a table wait for the end of a transaction in which
    /// it, or a column of it, was renamed.
    func namesWait(for object: SchemaObject) -> Bool {
        let renames = uncommittedChanges.compactMap { change -> UncommittedRenames? in
            guard change.session.id == session?.id, change.names.catalog == annotationTarget(in: object.catalog)?.catalog,
                  !change.isUnanswered, case .renames(let run) = change.kind
            else { return nil }
            return run
        }
        return renames.flatMap(\.tables).contains { $0.database == object.database && $0.name == object.name }
    }

    /// The person's transaction may be over. A ROLLBACK, also one to a
    /// savepoint, takes back what was written in it, so the server is asked
    /// what is there.
    func noteCommittedChanges() {
        guard !transaction.isActive else { return }
        // Closing a session rolls back.
        uncommittedChanges.removeAll { $0.session.id != session?.id }
        guard let session, !uncommittedChanges.isEmpty else { return }
        let former = notingChanges
        notingChanges = Task {
            await former?.value
            // The end of a transaction that was opened meanwhile asks again.
            guard self.session?.id == session.id, !transaction.isActive else { return }
            // They stay in the list until the names have followed, so that
            // nobody types one in between.
            let written = uncommittedChanges
            var unread = await note(written, on: session)
            guard self.session?.id == session.id else { return }
            // Asked again after the next transaction, or once a lost
            // connection is back.
            for index in unread.indices { unread[index].isUnanswered = true }
            uncommittedChanges = unread + uncommittedChanges.dropFirst(written.count)
        }
    }

    /// In the order they were written: a comment can be at a new name. Returns
    /// those for which the server gave no answer.
    private func note(_ written: [UncommittedChange], on session: Session) async -> [UncommittedChange] {
        let runs = written.compactMap { change -> UncommittedRenames? in
            if case .renames(let run) = change.kind { run } else { nil }
        }
        var kept: [[SchemaChange]] = []
        if !runs.isEmpty {
            let catalog = SchemaCatalog(session: session), tables = Set(runs.flatMap(\.tables))
            let withConstraints = runs.contains(where: \.namesConstraints)
            guard let found = try? await catalog.keepingTransaction({
                try await catalog.names(in: tables, withConstraints: withConstraints)
            }) else { return written }
            kept = UncommittedRenames.kept(of: runs, in: found, now: UndoneWork(on: session))
        }
        var unread: [UncommittedChange] = []
        for change in written {
            switch change.kind {
            case .renames: await follow(kept.removeFirst(), change.names)
            case .comments(let edits):
                guard let now = try? await CommentPlan.read(edits, on: change.session) else {
                    unread.append(change)
                    continue
                }
                let others = (now.edits + now.refused.map(\.edit)).map(\.place)
                await note(edits.filter { !others.contains($0.place) }, change.names)
            }
        }
        return unread
    }
}
