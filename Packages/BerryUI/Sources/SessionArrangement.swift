import BerryCore
import BerryDriverKit
import Foundation

/// A session as the view shows it. Made once per list and away from the main
/// thread: passwords are taken out of the statement here, and the search
/// reads only what is left.
struct SessionEntry: Sendable, Equatable {
    let session: SessionSnapshot
    let statement: String
    /// The server lists the session but not what it does, for want of a
    /// privilege.
    let isConcealed: Bool
    fileprivate let searchText: String

    init(_ session: SessionSnapshot, access: ActivityAccess = ActivityAccess()) {
        self.session = session
        statement = ProcessListText.statement(of: session)
        isConcealed = access.missingViewPrivilege != nil && session.state == .unknown && session.rawState.isEmpty
        searchText = [
            session.id.text, session.user, ProcessListText.collection(of: session), session.application ?? "", session.clientAddress ?? "",
            session.rawState, ProcessListText.name(of: session.state), session.wait ?? "", statement,
        ].joined(separator: "\n").lowercased()
    }

    /// A session that sits idle in a transaction does nothing, and can hold
    /// locks that stop everybody else.
    var needsAttention: Bool {
        if isConcealed { return false }
        return switch session.state {
        case .active, .waiting, .idleInTransaction, .ending, .undoing, .unknown: true
        case .idle, .background: session.waitsForLock
        }
    }

    /// How long the statement has run. An idle session has none, whatever
    /// the server says about its last one.
    var runningFor: Duration? {
        switch session.state {
        case .active, .waiting, .unknown, .ending, .undoing: session.statementAge
        case .idle, .idleInTransaction, .background: nil
        }
    }

    var isRunningLong: Bool { (runningFor ?? .zero) > .seconds(60) }

    var isIdleInTransactionLong: Bool {
        session.state == .idleInTransaction && (session.transactionAge ?? .zero) > .seconds(300)
    }

    /// The time that puts a session at the top.
    fileprivate var longest: Duration { max(runningFor ?? .zero, session.transactionAge ?? .zero) }
}

enum SessionGrouping: String, CaseIterable, Sendable {
    case application, user, database, client

    var title: String {
        switch self {
        case .application: L("Application")
        case .user: L("User")
        case .database: L("Database")
        case .client: L("Client")
        }
    }

    func value(of session: SessionSnapshot) -> String {
        switch self {
        case .application: return session.application ?? ""
        case .user: return session.user
        case .database: return session.database
        case .client:
            // MySQL adds the port, which differs for every connection. An
            // IPv6 address has colons of its own and is left as it is.
            let client = session.clientAddress ?? ""
            let parts = client.split(separator: ":", omittingEmptySubsequences: false)
            let hasPort = parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy(\.isNumber)
            return hasPort ? String(parts[0]) : client
        }
    }
}

struct SessionOrder: Equatable, Sendable {
    let column: SessionColumn
    let ascending: Bool
}

enum SessionScope: CaseIterable, Sendable {
    case attention, all, blocking

    var title: String {
        switch self {
        case .attention: L("Needs Attention")
        case .all: L("All Sessions")
        case .blocking: L("Blocking")
        }
    }
}

/// Which sessions are shown, in which order, and how many are not.
struct SessionArrangement: Equatable, Sendable {
    struct Options: Equatable, Sendable {
        var scope = SessionScope.attention
        var hidesOwn = false
        var search = ""
        /// Nil puts first what needs attention, the longest before the rest.
        var order: SessionOrder?
        var grouping: SessionGrouping?
    }

    struct Group: Equatable, Sendable {
        /// Nil for the only group of a list that is not grouped.
        let title: String?
        let entries: [SessionEntry]
    }

    /// Every session of the server's list is shown or counted in one of
    /// these.
    struct Hidden: Equatable, Sendable {
        var idle = 0
        var serverProcesses = 0
        var own = 0
        var concealed = 0
        var unmatched = 0

        var count: Int { idle + serverProcesses + own + concealed + unmatched }
    }

    private(set) var groups: [Group] = []
    private(set) var hidden = Hidden()
    /// How many sessions the server listed, and how many are shown of them.
    private(set) var total = 0
    var shownCount: Int { total - hidden.count }

    init() {}

    /// The session `selected` is shown whatever it does, or it would vanish
    /// under the person's eyes when it goes idle. `ended` is that session when
    /// the server lists it no more; it does not count.
    ///
    /// `earlier` is the arrangement a refresh replaces. The selected session
    /// then stays at its place in its group, so that it does not move from
    /// under the pointer, and the groups keep their order.
    init(
        _ entries: [SessionEntry], keeping selected: ServerSessionKey? = nil, ended: SessionEntry? = nil, options: Options,
        after earlier: SessionArrangement? = nil
    ) {
        total = entries.count
        let search = options.search.trimmingCharacters(in: .whitespaces).lowercased()
        var shown: [SessionEntry] = []
        for entry in entries {
            if entry.session.key == selected {
                shown.append(entry)
            } else if options.hidesOwn, entry.session.isOwnSession {
                hidden.own += 1
            } else if options.scope == .attention, !entry.needsAttention {
                if entry.isConcealed {
                    hidden.concealed += 1
                } else if entry.session.state == .background {
                    hidden.serverProcesses += 1
                } else {
                    hidden.idle += 1
                }
            } else if !search.isEmpty, !entry.searchText.contains(search) {
                hidden.unmatched += 1
            } else {
                shown.append(entry)
            }
        }
        if let ended { shown.append(ended) }
        shown = Self.sorted(shown, by: options.order)
        guard let grouping = options.grouping else {
            groups = shown.isEmpty ? [] : [Group(title: nil, entries: Self.held(shown, selected, in: earlier?.groups.first))]
            return
        }
        // In the order of their first sessions, so the group with the one
        // that comes first is the first.
        var order: [String] = []
        var members: [String: [SessionEntry]] = [:]
        for entry in shown {
            let value = grouping.value(of: entry.session)
            if members[value] == nil { order.append(value) }
            members[value, default: []].append(entry)
        }
        groups = order.map { Group(title: $0.isEmpty ? L("Not reported") : $0, entries: members[$0] ?? []) }
        guard let earlier else { return }
        let before = Dictionary(earlier.groups.enumerated().map { ($1.title, $0) }) { first, _ in first }
        let places = groups.map { before[$0.title] ?? .max }
        groups = groups.indices.sorted { (places[$0], $0) < (places[$1], $1) }.map { index in
            let group = groups[index]
            let old = before[group.title].map { earlier.groups[$0] }
            return Group(title: group.title, entries: Self.held(group.entries, selected, in: old))
        }
    }

    /// `entries` with the selected one where it was in the group `earlier`.
    private static func held(_ entries: [SessionEntry], _ selected: ServerSessionKey?, in earlier: Group?) -> [SessionEntry] {
        guard let selected, let place = earlier?.entries.firstIndex(where: { $0.session.key == selected }),
              let now = entries.firstIndex(where: { $0.session.key == selected }), now != place else { return entries }
        var held = entries
        let entry = held.remove(at: now)
        held.insert(entry, at: min(place, held.count))
        return held
    }

    private static func sorted(_ entries: [SessionEntry], by order: SessionOrder?) -> [SessionEntry] {
        /// What a session is sorted by is made once for each, not for each
        /// comparison. Sessions that compare equal keep the server's order.
        func arranged<Key>(by key: (SessionEntry) -> Key, _ precedes: (Key, Key) -> Bool?) -> [SessionEntry] {
            let keys = entries.map(key)
            return entries.indices.sorted { precedes(keys[$0], keys[$1]) ?? ($0 < $1) }.map { entries[$0] }
        }
        guard let order else {
            return arranged(by: { (attention: $0.needsAttention, longest: $0.longest) }) { first, second in
                if first.attention != second.attention { return first.attention }
                return first.longest == second.longest ? nil : first.longest > second.longest
            }
        }
        /// What has no value comes last either way.
        func compare<Value: Comparable>(_ first: Value?, _ second: Value?) -> Bool? {
            guard let first, let second else { return first == nil && second == nil ? nil : first != nil }
            return first == second ? nil : (first < second) == order.ascending
        }
        switch order.column {
        case .session:
            return arranged(by: { Int64($0.session.id.text) }) { compare($0, $1) }
        case .running:
            return arranged(by: { $0.runningFor }) { compare($0, $1) }
        case .transaction:
            return arranged(by: { $0.session.transactionAge }) { compare($0, $1) }
        case .state, .user, .application, .database, .collection, .reads, .behind, .wait, .statement:
            return arranged(by: { order.column.text(of: $0) }) { first, second in
                switch first.localizedStandardCompare(second) {
                case .orderedSame: nil
                case .orderedAscending: order.ascending
                case .orderedDescending: !order.ascending
                }
            }
        }
    }
}
