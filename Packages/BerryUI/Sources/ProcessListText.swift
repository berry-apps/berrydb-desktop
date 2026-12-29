import AppKit
import BerryCore
import BerryDriverKit
import Foundation

/// The words the Processes view and the confirmation that ends a session
/// use for one session, or for an operation on a server that lists those.
enum ProcessListText {
    /// False for a process of the server, for an index build and for a
    /// session a connection of this process holds. A session known only by
    /// its application name can be ended: the name is sent by the client, and
    /// it may belong to a copy of the app on another machine.
    static func canAct(on session: SessionSnapshot) -> Bool {
        session.ownRole?.isHeldByThisProcess != true && session.state != .background && session.operation?.isIndexBuild != true
    }

    static func title(of action: SessionAction, on session: SessionSnapshot?) -> String {
        switch action {
        case .cancelStatement: session?.operation == nil ? L("Cancel Statement") : L("Stop Operation")
        case .endSession: L("End Session")
        }
    }

    /// "Session 4242" or "Operation 4242".
    static func name(of session: SessionSnapshot) -> String {
        session.operation == nil ? L("Session \(session.id.text)") : L("Operation \(session.id.text)")
    }

    /// The collection with its database, or the database when the operation
    /// is on none.
    static func collection(of session: SessionSnapshot) -> String {
        [session.database, session.operation?.collection ?? ""].filter { !$0.isEmpty }.joined(separator: ".")
    }

    /// How the operation reads, in the server's words but for the one case
    /// that matters most.
    static func reads(_ operation: OperationDetail) -> String {
        operation.readsWholeCollection == true ? L("Whole collection") : operation.planSummary ?? L("Not reported")
    }

    /// What is known of an action on `session`, which the server may list no
    /// more. An operation that is gone after it was told to stop was stopped.
    static func status(of session: SessionSnapshot, isEnded: Bool, _ progress: SessionActionProgress?) -> SessionActionProgress? {
        guard isEnded else { return progress }
        return progress == .cancelled && session.operation != nil ? .cancelled : .ended
    }

    static func name(of state: SessionActivityState) -> String {
        switch state {
        case .active: L("Running")
        case .idle: L("Idle")
        case .idleInTransaction: L("Idle in transaction")
        case .waiting: L("Waiting")
        case .background: L("Server process")
        case .ending: L("Ending")
        case .undoing: L("Undoing changes")
        case .unknown: L("Unknown")
        }
    }

    /// A shape for each state beside its colour, for those who do not tell
    /// the colours apart.
    static func look(of state: SessionActivityState) -> (symbol: String, color: NSColor) {
        switch state {
        case .active: ("play.fill", .systemGreen)
        case .idle: ("moon", .secondaryLabelColor)
        case .idleInTransaction: ("pause.circle.fill", .systemYellow)
        case .waiting: ("hourglass", .systemOrange)
        case .background: ("gearshape", .secondaryLabelColor)
        case .ending: ("xmark.circle", .systemRed)
        case .undoing: ("arrow.uturn.backward.circle", .systemRed)
        case .unknown: ("questionmark.circle", .secondaryLabelColor)
        }
    }

    /// That the server does not say who holds a table, and what its owner
    /// would have to turn on.
    static func omittedTableLocks(
        _ missing: TableLockSwitch?, _ text: (String.LocalizationValue) -> String = { L($0) }
    ) -> String {
        let notice = text("This server does not report who holds a table that others wait to change or to read, so such a wait is listed without its cause.")
        switch missing {
        case .performanceSchema:
            return notice + " " + text("To have it reported, the owner of the server sets performance_schema=ON and performance-schema-instrument='wait/lock/metadata/sql/mdl=ON' in the server's configuration and restarts the server.")
        case .instrument:
            return notice + " " + text("An administrator can turn on wait/lock/metadata/sql/mdl in performance_schema.setup_instruments. The server then reports it for new locks, until it restarts.")
        case nil:
            return notice
        }
    }

    static func symbol(of progress: SessionActionProgress) -> String {
        switch progress {
        case .sending, .underWay, .still: "ellipsis.circle"
        case .undoing: look(of: .undoing).symbol
        case .cancelled: "checkmark.circle"
        case .ended: "xmark.circle"
        case .unknown: "questionmark.circle"
        }
    }

    /// The two largest units, such as "2h 4m": the seconds of an hour do
    /// not matter. Cut off and not rounded, so an age never reads longer
    /// than it is.
    static func age(_ duration: Duration) -> String {
        Duration.seconds(max(0, duration.components.seconds)).formatted(
            .units(
                allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2,
                fractionalPart: .hide(rounded: .down)
            )
        )
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    /// Below a list: where it is from and when it was read. The time is last,
    /// since a narrow pane cuts off the beginning.
    static func origin(_ parts: [String?], readAt: Date) -> String {
        (parts + [L("Read at \(time(readAt))")]).compactMap(\.self).joined(separator: " · ")
    }

    /// What a moment of the chart shows, for VoiceOver.
    static func spoken(_ moment: SessionHistory.Moment, ofOperations: Bool = false) -> String {
        let counts = moment.counts
        if ofOperations { return L("\(time(moment.readAt)): \(counts.active) running, \(counts.waiting) waiting") }
        return L("\(time(moment.readAt)): \(counts.active) running, \(counts.waiting) waiting, \(counts.idleInTransaction) idle in transaction")
    }

    static func count(_ sessions: Int, ofOperations: Bool = false) -> String {
        if ofOperations { return sessions == 1 ? L("1 operation") : L("\(sessions) operations") }
        return sessions == 1 ? L("1 session") : L("\(sessions) sessions")
    }

    /// How many sessions are shown, and what became of the others.
    static func summary(of arrangement: SessionArrangement, ofOperations: Bool = false) -> String {
        let hidden = arrangement.hidden
        let total = count(arrangement.total, ofOperations: ofOperations)
        guard hidden.count > 0 else { return total }
        var parts: [String] = []
        if hidden.idle > 0 { parts.append(L("\(hidden.idle) idle")) }
        if hidden.serverProcesses > 0 { parts.append(L("\(hidden.serverProcesses) of the server's own")) }
        if hidden.own > 0 { parts.append(L("\(hidden.own) of BerryDB")) }
        if hidden.concealed > 0 { parts.append(L("\(hidden.concealed) without your privileges")) }
        if hidden.unmatched > 0 { parts.append(L("\(hidden.unmatched) not found by the search")) }
        return L("\(arrangement.shownCount) of \(total) shown. Hidden: \(parts.joined(separator: ", "))")
    }

    // MARK: Nothing to show

    /// What stands in place of a list that has no rows.
    struct Note: Equatable {
        let title: String
        let symbol: String
        let description: String
    }

    /// A list the server cut short cannot say that all is well, only that
    /// nothing in it is amiss.
    private static var cutShort: String {
        L("The server leaves out sessions or what they do, so this is not the whole picture.")
    }

    /// The Blocking view without a tree. `waiting` counts the listed
    /// sessions that wait for a lock: with some, and nobody named that
    /// they wait for, the waits were most likely over when the server was
    /// asked. A jam that cleared says when, so the view that showed it is
    /// not just empty all at once.
    static func nobodyBlocked(access: ActivityAccess, waiting: Int, cleared: Date?) -> Note {
        if access.isLimited {
            let description = access.missingViewPrivilege.map { L("Without \($0) the server hides sessions that wait for a lock, and who blocks them.") }
            return Note(title: L("Blocked sessions may be hidden"), symbol: "eye.slash", description: description ?? cutShort)
        }
        if waiting > 0 {
            let description = waiting == 1
                ? L("1 session was listed as waiting for a lock. The wait may have ended while the list was read.")
                : L("\(waiting) sessions were listed as waiting for a lock. The waits may have ended while the list was read.")
            return Note(title: L("The server named no blocker"), symbol: "questionmark.circle", description: description)
        }
        let description = cleared.map { L("The last ones were free again when the list was read at \(time($0)).") }
            ?? L("Sessions that wait for a lock appear here, below the one they wait for.")
        return Note(title: L("No session is blocked"), symbol: "checkmark.circle", description: description)
    }

    /// `isLimited` when the server lists the operations of one's own login
    /// only.
    static func noOperation(isLimited: Bool) -> Note {
        Note(
            title: L("No operation is running"), symbol: isLimited ? "eye.slash" : "checkmark.circle",
            description: isLimited ? cutShort : L("Queries and writes of the clients of this server appear here while they run.")
        )
    }

    static func noOtherSessions(access: ActivityAccess) -> Note {
        if access.isLimited {
            return Note(title: L("No other session is listed"), symbol: "eye.slash", description: cutShort)
        }
        return Note(
            title: L("No other sessions"), symbol: "cpu",
            description: L("Sessions of other connections to this server appear here")
        )
    }

    static func nothingNeedsAttention(access: ActivityAccess) -> Note {
        if access.isLimited {
            return Note(title: L("None of the listed sessions needs attention"), symbol: "eye.slash", description: cutShort)
        }
        return Note(
            title: L("Nothing needs attention"), symbol: "checkmark.circle",
            description: L("No session runs a statement, waits for a lock or sits idle in an open transaction.")
        )
    }

    // MARK: Blocking

    /// What the rows of the tree are that are no session of the list, each
    /// kind once. Their own row says it in the column of the statement,
    /// which a small window cuts short. A row another notice explains,
    /// about a privilege or about what the server left out, is not said
    /// twice.
    static func notes(on tree: BlockingTree, waits: LockWaits?, isListed: (ServerSessionID) -> Bool) -> [String] {
        var notes: [String] = []
        for row in tree.rows {
            switch row.subject {
            case .session(let id) where isListed(id): continue
            case .hidden, .concealed: continue
            case .unreported where waits?.isRead != true || waits?.omitsTableLocks == true: continue
            default: break
            }
            let words = Self.explanation(of: row.subject)
            let note = "\(Self.name(of: row.subject)). \(words)"
            if !words.isEmpty, !notes.contains(note) { notes.append(note) }
        }
        return notes
    }

    /// "38 sessions are blocked by 1".
    static func blocked(_ tree: BlockingTree) -> String {
        let blockers = tree.roots.count
        switch tree.blockedCount {
        case 0: return ""
        case 1: return L("1 session is blocked by \(blockers)")
        default: return L("\(tree.blockedCount) sessions are blocked by \(blockers)")
        }
    }

    static func behind(_ row: BlockingTree.Row) -> String {
        guard row.behind > 0 else { return "" }
        // Its other row can be above this one or below it.
        if row.isRepeated { return L("\(count(row.behind)), listed at its other row") }
        return row.longestWait.map { L("\(count(row.behind)), up to \(age($0))") } ?? count(row.behind)
    }

    /// What a row waits for, such as "a row of public.orders, 12s".
    static func waits(_ row: BlockingTree.Row) -> String {
        guard let wait = row.waits.max(by: { ($0.age ?? .zero) < ($1.age ?? .zero) }) else { return "" }
        let what: String = switch (wait.lock, wait.object) {
        case ("row", let table?): L("a row of \(table)")
        case ("row", nil): L("a row")
        case ("table", let table?): L("the table \(table)")
        case ("table", nil): L("a table")
        case ("", _): L("a lock")
        case (let lock, let object): [L("a lock (\(lock))"), object].compactMap { $0 }.joined(separator: " ")
        }
        return wait.age.map { "\(what), \(age($0))" } ?? what
    }

    static func name(of subject: BlockingTree.Subject) -> String {
        switch subject {
        case .session: L("No longer listed")
        case .prepared: L("Prepared transaction")
        case .other: L("Not a session")
        case .deadlock: L("Deadlock")
        case .hidden, .concealed: L("Hidden by your privileges")
        case .unreported: L("Not reported")
        }
    }

    static func symbol(of subject: BlockingTree.Subject) -> String {
        switch subject {
        case .session, .unreported: "questionmark.circle"
        case .prepared: "tray.full"
        case .other: "gearshape"
        case .deadlock: "arrow.triangle.2.circlepath"
        case .hidden, .concealed: "eye.slash"
        }
    }

    static func explanation(of subject: BlockingTree.Subject) -> String {
        switch subject {
        case .session: L("The session ended, or its lock was passed on, while the list was read.")
        case .prepared(let name?): L("\(name) belongs to no session. It keeps its locks until it is committed or rolled back by its name.")
        case .prepared(nil):
            L("It belongs to no session and keeps its locks until it is committed or rolled back. The server gave no name for it; on MySQL and MariaDB, XA RECOVER lists the names.")
        case .other(let name): name ?? ""
        case .deadlock: L("These sessions wait for each other. The server usually ends the statement of one of them.")
        case .hidden: L("Your login may not see who blocks these sessions.")
        case .concealed: L("Your login may not see who this session belongs to or what it does.")
        case .unreported: L("The server does not say who blocks these sessions.")
        }
    }

    /// The row of the tree as one sentence for VoiceOver.
    static func spoken(_ row: BlockingTree.Row, _ entry: SessionEntry?, level: Int) -> String {
        var parts = [L("Level \(level)")]
        if !row.waits.isEmpty { parts.append(L("waits for \(waits(row))")) }
        if row.behind > 0 { parts.append(L("blocks \(behind(row))")) }
        if let entry {
            parts.append(spoken(entry, progress: nil))
        } else {
            parts.append(name(of: row.subject))
            if let id = row.subject.sessionID { parts.append(L("Session \(id.text)")) }
            parts.append(explanation(of: row.subject))
        }
        return parts.joined(separator: ", ")
    }

    /// The row as one sentence for VoiceOver.
    static func spoken(_ entry: SessionEntry, progress: SessionActionProgress?) -> String {
        let session = entry.session
        var parts = [progress.map { label(for: $0, of: session) } ?? SessionColumn.state.text(of: entry), name(of: session), session.user]
        parts.append(SessionColumn.application.text(of: entry))
        if session.operation != nil { parts.append(collection(of: session)) }
        if session.operation?.readsWholeCollection == true { parts.append(L("Reads the whole collection")) }
        if session.waitsForLock { parts.append(L("Waits for a lock")) }
        if let age = entry.runningFor { parts.append(L("running for \(Self.age(age))")) }
        if let age = session.transactionAge { parts.append(L("transaction open for \(Self.age(age))")) }
        parts.append(String(SessionColumn.statement.text(of: entry).prefix(200)))
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// What the server reported about a session, each with its name.
    static func facts(of entry: SessionEntry) -> [(label: String, value: String)] {
        let session = entry.session
        let facts: [(String, String?)] = [
            (L("User"), session.user),
            (L("Application"), SessionColumn.application.text(of: entry)),
            session.operation == nil ? (L("Database"), session.database) : (L("Collection"), collection(of: session)),
            (L("Reads"), SessionColumn.reads.text(of: entry)),
            (L("Client"), session.clientAddress),
            (L("Running"), entry.runningFor.map(age)),
            (L("Transaction open for"), session.transactionAge.map(age)),
            (L("Waits for"), session.wait),
            (L("State as the server names it"), session.rawState),
        ]
        return facts.compactMap { label, value in
            guard let value, !value.isEmpty else { return nil }
            return (label: label, value: value)
        }
    }

    static func missing(_ privilege: String) -> String {
        L("Your login lacks \(privilege), so it cannot act on this session.")
    }

    static func label(for progress: SessionActionProgress, of session: SessionSnapshot) -> String {
        guard session.operation != nil else { return label(for: progress) }
        return switch progress {
        case .underWay: L("Stopping")
        case .still: L("Still stopping")
        case .cancelled: L("Stopped")
        default: label(for: progress)
        }
    }

    static func label(for progress: SessionActionProgress) -> String {
        switch progress {
        case .sending: L("Sending…")
        case .underWay(.cancelStatement): L("Cancelling")
        case .underWay(.endSession): L("Ending")
        case .still(.cancelStatement): L("Still cancelling")
        case .still(.endSession): L("Still ending")
        case .undoing(nil): L("Undoing changes")
        case .undoing(let fraction?): L("Undoing changes, \(fraction.formatted(.percent.precision(.fractionLength(0))))")
        case .cancelled: L("Cancelled")
        case .ended: L("Ended")
        case .unknown: L("Result unknown")
        }
    }

    static func label(for role: OwnSessionRole) -> String {
        switch role {
        case .main: L("BerryDB (main connection)")
        case .metadata: L("BerryDB (metadata)")
        case .monitor: L("BerryDB (monitor)")
        case .plan: L("BerryDB (query plans)")
        case .diagram: L("BerryDB (diagram)")
        case .aiReadOnly: L("BerryDB (AI, read-only)")
        case .privilegeCheck: L("BerryDB (privilege check)")
        case .backup: L("BerryDB (backup)")
        case .mcpRelay: L("BerryDB (MCP)")
        case .mcpHelper: L("BerryDB MCP helper, by application name")
        }
    }

    /// One line per fact the server reported about `session`: who it is,
    /// where it connects from, and what it runs or ran last.
    static func details(of session: SessionSnapshot) -> [String] {
        let place = session.operation == nil ? session.database : collection(of: session)
        let who: String = session.operation == nil
            ? L("Session \(session.id.text): user “\(session.user)”, database “\(place)”")
            : L("Operation \(session.id.text): user “\(session.user)”, collection “\(place)”")
        var lines = [who]
        if let role = session.ownRole { lines.append(label(for: role)) }
        if let client = session.clientAddress, !client.isEmpty { lines.append(L("Client: \(client)")) }
        if let application = session.application, !application.isEmpty {
            lines.append(L("Application: \(application)"))
        }
        if session.operation?.readsWholeCollection == true { lines.append(L("Reads the whole collection")) }
        if let age = session.transactionAge {
            lines.append(L("Transaction open for \(Int(age.components.seconds)) s"))
        }
        let statement = shortened(Self.statement(of: session))
        if session.state == .idle || session.state == .idleInTransaction {
            lines.append(statement.isEmpty ? L("Idle") : L("Idle. Last statement: \(statement)"))
        } else if !statement.isEmpty {
            if let age = session.statementAge {
                lines.append(L("Running for \(Int(age.components.seconds)) s: \(statement)"))
            } else {
                lines.append(L("Statement: \(statement)"))
            }
        }
        return lines
    }

    /// What `session` runs or ran last, as shown: a server lists a statement
    /// that set a password as it was typed.
    static func statement(of session: SessionSnapshot) -> String {
        SQLSecretRedactor.redact(session.query, driver: nil)
    }

    /// One line of at most 200 characters, like the statements of the
    /// confirmation dialog.
    private static func shortened(_ statement: String) -> String {
        let line = statement.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > 200 ? String(line.prefix(200)) + "…" : line
    }
}
