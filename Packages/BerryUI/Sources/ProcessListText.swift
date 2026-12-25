import AppKit
import BerryCore
import BerryDriverKit
import Foundation

/// The words the Processes view and the confirmation that ends a session
/// use for one session.
enum ProcessListText {
    /// False for a process of the server and for a session a connection of
    /// this process holds. A session known only by its application name can
    /// be ended: the name is sent by the client, and it may belong to a copy
    /// of the app on another machine.
    static func canAct(on session: SessionSnapshot) -> Bool {
        session.ownRole?.isHeldByThisProcess != true && session.state != .background
    }

    static func title(of action: SessionAction) -> String {
        switch action {
        case .cancelStatement: L("Cancel Statement")
        case .endSession: L("End Session")
        }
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

    static func count(_ sessions: Int) -> String {
        sessions == 1 ? L("1 session") : L("\(sessions) sessions")
    }

    /// How many sessions are shown, and what became of the others.
    static func summary(of arrangement: SessionArrangement) -> String {
        let hidden = arrangement.hidden
        guard hidden.count > 0 else { return count(arrangement.total) }
        var parts: [String] = []
        if hidden.idle > 0 { parts.append(L("\(hidden.idle) idle")) }
        if hidden.serverProcesses > 0 { parts.append(L("\(hidden.serverProcesses) of the server's own")) }
        if hidden.own > 0 { parts.append(L("\(hidden.own) of BerryDB")) }
        if hidden.concealed > 0 { parts.append(L("\(hidden.concealed) without your privileges")) }
        if hidden.unmatched > 0 { parts.append(L("\(hidden.unmatched) not found by the search")) }
        return L("\(arrangement.shownCount) of \(count(arrangement.total)) shown. Hidden: \(parts.joined(separator: ", "))")
    }

    /// The row as one sentence for VoiceOver.
    static func spoken(_ entry: SessionEntry, progress: SessionActionProgress?) -> String {
        let session = entry.session
        var parts = [progress.map(label(for:)) ?? SessionColumn.state.text(of: entry), L("Session \(session.id.text)"), session.user]
        parts.append(SessionColumn.application.text(of: entry))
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
            (L("Database"), session.database),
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
        case .mcpRelay: L("BerryDB (MCP)")
        case .mcpHelper: L("BerryDB MCP helper, by application name")
        }
    }

    /// One line per fact the server reported about `session`: who it is,
    /// where it connects from, and what it runs or ran last.
    static func details(of session: SessionSnapshot) -> [String] {
        var lines = [L("Session \(session.id.text): user “\(session.user)”, database “\(session.database)”")]
        if let role = session.ownRole { lines.append(label(for: role)) }
        if let client = session.clientAddress, !client.isEmpty { lines.append(L("Client: \(client)")) }
        if let application = session.application, !application.isEmpty {
            lines.append(L("Application: \(application)"))
        }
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
