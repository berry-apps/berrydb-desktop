import BerryCore
import BerryDriverKit
import Foundation

extension TabFacts {
    /// The sessions of a server as the list shows them, with who waits for
    /// whom. All the statements here are of other people, so they are masked
    /// for every reader.
    init(_ model: ProcessListModel?, _ reader: TabReader) {
        guard let model else {
            self.init(["The activity of the server.", "Nothing is loaded yet."])
            return
        }
        var lines = ["The activity of the server: the sessions it lists."]
        if case .failed(let reason) = model.state { lines.append("Reading the list failed: \(reader.error(reason))") }
        guard let listing = model.listing else {
            if case .loading = model.state { lines.append("Nothing is loaded yet: it is still being read.") }
            self.init(lines)
            return
        }
        lines.append("Read \(Self.time(listing.readAt)).")
        if model.past != nil { lines.append("This is a list of the last minutes that the person went back to, not the present one.") }
        lines.append(Self.counts(model.arrangement, model.options))
        if let privilege = listing.access.missingViewPrivilege {
            lines.append("The login lacks \(privilege), so the server leaves out other sessions or what they do.")
        }
        if listing.access.listFailure != nil { lines.append("The server failed the full list. This shorter one has no transactions and no waits for a row.") }
        if let error = model.actionError { lines.append("The last action on a session failed: \(reader.error(error))") }

        if let plan = model.plan {
            let facts = TabFacts(plan.result, plan.buffer, step: plan.selectedStep, isOwn: false, reader)
            lines.append("On the screen now: the plan of session \(plan.session.id.text).")
            self.init(lines + facts.summary, facts.entries)
            return
        }
        let tree = model.blocking
        lines += Self.notes(on: tree, listing.lockWaits)

        let selected = model.selected
        if let selected { lines.append("Selected: session \(selected.session.id.text)" + (model.ended == nil ? "." : ", which the server lists no more.")) }
        // With a session selected, those that block it and those it blocks
        // come next.
        let near = selected.map { Self.neighbours(of: $0.session.id, in: tree) } ?? []
        var entries: [Entry] = [], seen: Set<ServerSessionKey> = []
        func add(_ entry: SessionEntry) {
            guard seen.insert(entry.session.key).inserted else { return }
            entries.append(Self.entry(of: entry, in: tree, reader))
        }
        if let selected { add(selected) }
        for id in near {
            if let entry = model.entriesByID[id] { add(entry) }
        }
        let own = entries.count
        for id in tree.rows.compactMap(\.subject.sessionID) {
            if let entry = model.entriesByID[id] { add(entry) }
        }
        for group in model.arrangement.groups {
            for entry in group.entries { add(entry) }
        }
        self.init(lines, entries)
        self.near = own == 0 ? nil : own
    }

    private static func counts(_ arrangement: SessionArrangement, _ options: SessionArrangement.Options) -> String {
        let hidden = arrangement.hidden
        let reasons = [
            (hidden.idle, "idle"), (hidden.serverProcesses, "processes of the server"), (hidden.own, "of BerryDB itself"),
            (hidden.concealed, "hidden by missing privileges"), (hidden.unmatched, "not matching the search"),
        ]
        let words = reasons.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        var line = "The list shows \(arrangement.shownCount) of \(Kind.session.count(arrangement.total))."
        if !words.isEmpty { line += " Not shown: \(words.joined(separator: ", "))." }
        if options.scope == .blocking { line += " It is reduced to sessions that block others or wait for them." }
        return line
    }

    // MARK: Blocking

    private static func notes(on tree: BlockingTree, _ waits: LockWaits?) -> [String] {
        if let waits, !waits.isRead { return ["The server did not say who waits for whom."] }
        guard tree.blockedCount > 0 else { return ["No session is known to wait for another one."] }
        var lines = ["\(tree.blockedCount) sessions wait for others. Who waits for whom, each below the one it waits for:"]
        var level: [Int] = []
        // A tree can be as long as the list.
        for (index, row) in tree.rows.enumerated() {
            level.append(row.parent.map { level[$0] + 1 } ?? 0)
            guard index < 200 else { continue }
            var line = String(repeating: "  ", count: level[index] + 1) + name(of: row.subject)
            if !row.waits.isEmpty { line += " waits for \(row.waits.map { words($0) }.joined(separator: " and "))" }
            if row.behind > 0 { line += ", \(row.behind) behind it" + (row.longestWait.map { " for up to \(seconds($0))" } ?? "") }
            if row.isRepeated { line += " (also listed above or below)" }
            lines.append(line)
        }
        if tree.rows.count > 200 { lines.append("(200 of \(tree.rows.count) lines of the tree)") }
        return lines
    }

    private static func words(_ wait: LockWait) -> String {
        let lock = wait.lock.isEmpty ? "a lock" : "a \(wait.lock) lock"
        let object = wait.object.map { " on \(name($0))" } ?? ""
        let age = wait.age.map { " for \(seconds($0))" } ?? ""
        return lock + object + age
    }

    private static func name(of subject: BlockingTree.Subject) -> String {
        switch subject {
        case .session(let id): "session \(id.text)"
        case .concealed(let id): "session \(id.text), of which the login may see nothing"
        case .prepared: "a prepared transaction, which belongs to no session"
        case .other: "something that is no session"
        case .deadlock(let count): "a deadlock of \(count) sessions"
        case .hidden: "a session the login may not see"
        case .unreported: "a session the server does not name"
        }
    }

    private static func neighbours(of id: ServerSessionID, in tree: BlockingTree) -> [ServerSessionID] {
        var above: [ServerSessionID] = [], below: [ServerSessionID] = []
        for row in tree.rows {
            let parent = row.parent.flatMap { tree.rows[$0].subject.sessionID }
            if row.subject.sessionID == id, let parent { above.append(parent) }
            if parent == id, let child = row.subject.sessionID { below.append(child) }
        }
        return above + below
    }

    // MARK: A session

    private static func entry(of entry: SessionEntry, in tree: BlockingTree, _ reader: TabReader) -> Entry {
        let session = entry.session
        // The name of the application and the address tell who somebody is,
        // and nothing about what the server does.
        return Entry(.session, "session \(session.id.text) \(session.user) \(session.database)") {
            let word = session.operation == nil ? "Session" : "Operation"
            var head = "\(word) \(session.id.text): \(Self.words(session.state))"
            if !session.user.isEmpty { head += ", user \(name(session.user))" }
            if !session.database.isEmpty { head += ", database \(name(session.database))" }
            if session.ownRole != nil { head += ", opened by BerryDB" }
            var lines = [head]
            if entry.isConcealed { lines.append("  The login may not see what it does.") }
            var ages: [String] = []
            if let age = session.statementAge { ages.append("statement began \(seconds(age)) ago") }
            if let age = session.transactionAge { ages.append("transaction open for \(seconds(age))") }
            if let wait = session.wait, !wait.isEmpty { ages.append("waits: \(TabReader.shortened(wait))" + (session.waitsForLock ? " (a lock)" : "")) }
            if let progress = session.progress { ages.append("\(Int((progress.fraction * 100).rounded()))% done") }
            if !ages.isEmpty { lines.append("  " + ages.joined(separator: "; ")) }
            if let operation = session.operation, operation.readsWholeCollection == true { lines.append("  reads the whole collection \(name(operation.collection))") }
            let blockers = tree.rows.filter { $0.subject.sessionID == session.id }.compactMap(\.parent).map { name(of: tree.rows[$0].subject) }
            if !blockers.isEmpty { lines.append("  waits for \(blockers.joined(separator: ", "))") }
            if !session.query.isEmpty {
                let title = session.state == .idle || session.state == .idleInTransaction ? "last statement" : "statement"
                lines.append("  \(title): \(cut(reader.statement(session.query), to: 2_000))")
            }
            return lines.joined(separator: "\n")
        }
    }

    private static func words(_ state: SessionActivityState) -> String {
        switch state {
        case .active: "running"
        case .idle: "idle"
        case .idleInTransaction: "idle in an open transaction"
        case .waiting: "waiting for a lock"
        case .background: "a process of the server"
        case .ending: "told to end"
        case .undoing: "undoing its changes"
        case .unknown: "in a state that is not known"
        }
    }
}

extension TabFacts.Kind {
    static let session = Self("session")
}
