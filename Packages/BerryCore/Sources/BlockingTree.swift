import BerryDriverKit
import Foundation

/// Who blocks whom: at the top those that block and wait for nobody, below
/// each the sessions that wait for it, level by level.
///
/// Kept as a list whose rows name their parent, not as nested values, since a
/// queue of thousands would nest as deep.
public struct BlockingTree: Sendable, Equatable {
    public enum Subject: Hashable, Sendable {
        case session(ServerSessionID)
        /// A session the server names in a wait and leaves out of the list,
        /// since the login may not see it.
        case concealed(ServerSessionID)
        case prepared(String?)
        case other(String?)
        /// Sessions that wait for each other. Its rows are those sessions.
        case deadlock(Int)
        /// Stands for whoever blocks the sessions below it, whom the login
        /// may not see.
        case hidden
        /// The same where the server does not say who it is.
        case unreported

        public var sessionID: ServerSessionID? {
            switch self {
            case .session(let id), .concealed(let id): id
            case .prepared, .other, .deadlock, .hidden, .unreported: nil
            }
        }
    }

    public struct Row: Sendable, Equatable {
        public let subject: Subject
        /// The index of the row above it, which is always a smaller one.
        public let parent: Int?
        /// What the subject waits for. Empty for a root.
        public let waits: [LockWait]
        /// How many sessions wait for this one, directly or behind others.
        public let behind: Int
        /// The longest time one of those has waited.
        public let longestWait: Duration?
        /// True when the subject is also listed elsewhere, where the
        /// sessions behind it are.
        public let isRepeated: Bool
    }

    public private(set) var rows: [Row] = []
    /// Each blocked session once, however many block it.
    public private(set) var blockedCount = 0

    public var roots: [Row] { rows.filter { $0.parent == nil } }

    public init() {}

    public init(sessions: [SessionSnapshot], waits: LockWaits, access: ActivityAccess = ActivityAccess()) {
        var graph = Graph()
        let named = waits.waits.filter { $0.blocker != .session($0.waiter) }
        // Who only waits in front of a session is named when nobody is
        // known to hold the lock. In the server's order, so the same answer
        // gives the same tree.
        let held = Set(named.filter { !$0.isQueued }.map(\.waiter))
        for wait in named where !wait.isQueued || !held.contains(wait.waiter) {
            graph.add(wait, from: Subject(wait.blocker))
        }
        let known = Set(named.map(\.waiter))
        let isRestricted = access.missingViewPrivilege != nil || waits.missingPrivilege != nil
        // The list and the waits are two reads. A session that waits in
        // the list and that a whole answer has in no pair got its lock
        // between them. One that others wait behind waits still.
        let isWhole = waits.isRead && !waits.omitsTableLocks && !isRestricted && access.listFailure == nil
        let ahead = Set(named.map(\.blocker))
        for session in sessions where session.waitsForLock && !known.contains(session.id) {
            if isWhole, !ahead.contains(.session(session.id)) { continue }
            graph.add(
                LockWait(waiter: session.id, blocker: .other(nil), lock: "", age: nil),
                from: isRestricted ? .hidden : .unreported
            )
        }
        blockedCount = graph.waits.count
        guard blockedCount > 0 else { return }
        graph.gatherDeadlocks()
        rows = graph.rows()
        guard access.leavesOutSessions else { return }
        let listed = Set(sessions.map(\.id))
        rows = rows.map { row in
            guard case .session(let id) = row.subject, !listed.contains(id) else { return row }
            return Row(
                subject: .concealed(id), parent: row.parent, waits: row.waits, behind: row.behind, longestWait: row.longestWait,
                isRepeated: row.isRepeated
            )
        }
    }
}

private extension BlockingTree.Subject {
    init(_ blocker: LockWait.Blocker) {
        self = switch blocker {
        case .session(let id): .session(id)
        case .prepared(let name): .prepared(name)
        case .other(let name): .other(name)
        }
    }
}

private extension BlockingTree.Subject {
    var number: Int64 { sessionID.flatMap { Int64($0.text) } ?? .max }
}

private struct Graph {
    typealias Subject = BlockingTree.Subject
    typealias Summary = (behind: Int, longest: Duration?)

    /// What each waiting subject waits for, by its blocker.
    var waits: [Subject: [Subject: [LockWait]]] = [:]
    private var waiters: [Subject: [Subject]] = [:]
    /// Sessions by their number, so equal ones keep their places from one
    /// reading to the next.
    private var subjects: [Subject] = []
    private var known: Set<Subject> = []
    /// Each circle of sessions, and each subject that is in none by itself.
    /// Who blocks comes before who waits.
    private var components: [[Subject]] = []
    /// The circles in the order they were found, their sessions, and the
    /// circle each of those is in.
    private var deadlocks: [Subject] = []
    private var members: [Subject: [Subject]] = [:]
    private var circle: [Subject: Subject] = [:]

    mutating func add(_ wait: LockWait, from blocker: Subject) {
        let waiter = Subject.session(wait.waiter)
        for subject in [blocker, waiter] where known.insert(subject).inserted { subjects.append(subject) }
        if waits[waiter]?[blocker] == nil { waiters[blocker, default: []].append(waiter) }
        waits[waiter, default: [:]][blocker, default: []].append(wait)
    }

    /// The subjects in the order a walk along `next` leaves them. Without
    /// recursion, which a long queue would take too deep.
    private func walk(from start: Subject, seen: inout Set<Subject>, next: (Subject) -> [Subject]) -> [Subject] {
        guard seen.insert(start).inserted else { return [] }
        var left: [Subject] = []
        var path = [(subject: start, next: next(start)[...])]
        while let last = path.indices.last {
            if let following = path[last].next.popFirst() {
                if seen.insert(following).inserted { path.append((following, next(following)[...])) }
            } else {
                left.append(path.removeLast().subject)
            }
        }
        return left
    }

    /// Puts a subject above each circle of sessions, as their blocker
    /// (Kosaraju's algorithm for strongly connected components).
    mutating func gatherDeadlocks() {
        let numbers = subjects.map(\.number)
        subjects = subjects.indices
            .sorted { first, second in numbers[first] == numbers[second] ? first < second : numbers[first] < numbers[second] }
            .map { subjects[$0] }
        var places: [Subject: Int] = [:]
        for (place, subject) in subjects.enumerated() { places[subject] = place }
        var seen: Set<Subject> = []
        var order: [Subject] = []
        for subject in subjects { order += walk(from: subject, seen: &seen) { waiters[$0] ?? [] } }
        seen = []
        for subject in order.reversed() {
            let found = walk(from: subject, seen: &seen) { waits[$0].map { Array($0.keys) } ?? [] }
            guard !found.isEmpty else { continue }
            let sessions = found.sorted { places[$0, default: 0] < places[$1, default: 0] }
            components.append(sessions)
            guard sessions.count > 1 else { continue }
            let deadlock = Subject.deadlock(deadlocks.count)
            deadlocks.append(deadlock)
            members[deadlock] = sessions
            for session in sessions { circle[session] = deadlock }
        }
    }

    private func children(of subject: Subject) -> [Subject] { members[subject] ?? waiters[subject] ?? [] }

    /// The longest a subject has waited for one of its blockers.
    private func ownWait(of subject: Subject) -> Duration? { waits[subject]?.values.joined().compactMap(\.age).max() }

    /// How many sessions wait behind each subject, and the longest one of
    /// them has waited. A session behind several counts once behind each of
    /// them, so those behind a subject are kept as a set of bits, and the
    /// sets are filled from the last waiters up: walking down from every
    /// subject instead takes the square of a long queue.
    private func summaries() -> [Subject: Summary] {
        var bit: [Subject: Int] = [:]
        for (index, subject) in subjects.enumerated() { bit[subject] = index }
        var component: [Subject: Int] = [:]
        for (index, sessions) in components.enumerated() { for session in sessions { component[session] = index } }
        let words = (subjects.count + 63) / 64
        // A set with the component's own sessions. Left empty for a subject
        // nobody waits behind, which is most of them.
        var sets: [[UInt64]] = Array(repeating: [], count: components.count)
        var longest: [Duration?] = Array(repeating: nil, count: components.count)
        var result: [Subject: Summary] = [:]

        func later(_ first: Duration?, _ second: Duration?) -> Duration? {
            guard let first, let second else { return first ?? second }
            return max(first, second)
        }
        func mark(_ sessions: [Subject], in bits: inout [UInt64]) {
            for session in sessions {
                guard let index = bit[session] else { continue }
                bits[index / 64] |= UInt64(1) << UInt64(index % 64)
            }
        }
        for index in components.indices.reversed() {
            let sessions = components[index]
            var behind: [UInt64] = []
            var longestBehind: Duration?
            var gathered: Set<Int> = []
            for session in sessions {
                for waiter in waiters[session] ?? [] {
                    guard let other = component[waiter], other != index, gathered.insert(other).inserted else { continue }
                    if behind.isEmpty { behind = Array(repeating: 0, count: words) }
                    if sets[other].isEmpty {
                        mark(components[other], in: &behind)
                    } else {
                        for word in 0..<words { behind[word] |= sets[other][word] }
                    }
                    longestBehind = later(longestBehind, longest[other])
                }
            }
            let outside = behind.reduce(0) { $0 + $1.nonzeroBitCount }
            let own = sessions.map { ownWait(of: $0) }
            let top = own.compactMap { $0 }.max()
            longest[index] = later(longestBehind, top)
            if sessions.count == 1 {
                result[sessions[0]] = (outside, longestBehind)
                guard outside > 0 else { continue }
            } else {
                // Each session of a circle waits behind the others of it.
                let isTopAlone = own.filter { $0 == top }.count == 1
                let second = own.compactMap { $0 }.filter { $0 != top }.max()
                for (session, waited) in zip(sessions, own) {
                    let others = waited == top && isTopAlone ? second : top
                    result[session] = (outside + sessions.count - 1, later(longestBehind, others))
                }
                if let deadlock = circle[sessions[0]] { result[deadlock] = (outside + sessions.count, longest[index]) }
                if behind.isEmpty { behind = Array(repeating: 0, count: words) }
            }
            mark(sessions, in: &behind)
            sets[index] = behind
        }
        return result
    }

    /// The largest first: by how many wait behind, then by the time waited,
    /// then the session with the smaller number. What is equal in all of
    /// these keeps its place.
    private func ordered(_ subjects: [Subject], by weight: (Subject) -> (behind: Int, waited: Duration)) -> [Subject] {
        let weights = subjects.map(weight)
        let order = subjects.indices.sorted { first, second in
            let (one, other) = (weights[first], weights[second])
            if one.behind != other.behind { return one.behind > other.behind }
            if one.waited != other.waited { return one.waited > other.waited }
            let (number, otherNumber) = (subjects[first].number, subjects[second].number)
            return number == otherNumber ? first < second : number < otherNumber
        }
        return order.map { subjects[$0] }
    }

    func rows() -> [BlockingTree.Row] {
        let behind = summaries()
        let nobody: Summary = (0, nil)

        // A circle comes under those one of its sessions waits for outside.
        var tops = subjects.filter { waits[$0] == nil }
        tops += deadlocks.filter { deadlock in
            members[deadlock, default: []].allSatisfy { waits[$0]?.keys.allSatisfy { circle[$0] == deadlock } ?? true }
        }
        tops = ordered(tops) { subject in
            let summary = behind[subject] ?? nobody
            return (summary.behind, summary.longest ?? .zero)
        }
        // Level by level, so a subject under several is opened where it is
        // nearest to the top.
        var rows: [BlockingTree.Row] = []
        var queue: [(subject: Subject, blocker: Subject?, parent: Int?)] = tops.map { ($0, nil, nil) }
        var opened: Set<Subject> = []
        var next = 0
        while next < queue.count {
            let (subject, blocker, parent) = queue[next]
            next += 1
            let isFirst = opened.insert(subject).inserted
            let summary = behind[subject] ?? nobody
            let own = waits[subject] ?? [:]
            let reasons: [LockWait]
            switch blocker {
            case nil: reasons = []
            case .deadlock?:
                reasons = own.filter { circle[$0.key] == blocker }.sorted { $0.key.number < $1.key.number }.flatMap(\.value)
            // A circle waits for what its sessions wait for.
            case let blocker?: reasons = (members[subject] ?? [subject]).flatMap { waits[$0]?[blocker] ?? [] }
            }
            rows.append(.init(
                subject: subject, parent: parent, waits: reasons, behind: summary.behind, longestWait: summary.longest,
                isRepeated: !isFirst && summary.behind > 0
            ))
            guard isFirst else { continue }
            let index = rows.count - 1
            let below = children(of: subject).filter { circle[subject] == nil || circle[$0] != circle[subject] }
            var placed: Set<Subject> = []
            for child in ordered(below, by: { (0, ownWait(of: $0) ?? .zero) }) {
                // The circle stands for its sessions below a blocker outside,
                // once however many of them wait for it.
                let place = circle[child].flatMap { $0 == subject ? nil : $0 } ?? child
                if placed.insert(place).inserted { queue.append((place, subject, index)) }
            }
        }
        return rows
    }
}
