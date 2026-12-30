import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// What was read of the accounts of one server.
struct AccessRead: Sendable {
    let review: AccessReview
    /// The database that the connection is in. Nil on MySQL and MariaDB when it
    /// names none.
    let openDatabase: String?

    var reading: AccessComparison.Reading { AccessComparison.Reading(review, openDatabase: openDatabase) }

    /// Reads on a connection of `connections`, and closes that before it
    /// returns, also when it failed or was stopped.
    static func of(_ session: Session, with connections: MetadataConnections) async throws -> AccessRead {
        let review: Result<AccessReview, any Error>
        do {
            review = .success(try await AccountDirectory(connections: connections).review(on: session))
        } catch {
            review = .failure(error)
        }
        await connections.closeAll()
        let read = try review.get()
        // As the server writes it. MySQL and MariaDB have none there, since a
        // reading covers all of their databases.
        let named = [read.listing.scope.database, session.requiredDatabase, session.config.database].compactMap(\.self)
        return AccessRead(review: read, openDatabase: named.first { !$0.isEmpty })
    }
}

/// What the two connections are called on the screen.
struct AccessCompareNames: Sendable, Equatable {
    let source: String
    let target: String

    subscript(side: AccessComparison.Side) -> String { side == .source ? source : target }
}

/// The logins of SQL Server as their server writes them. `Entry.sourceLogin`
/// can have lost the letter case.
struct AccessLoginNames: Sendable {
    private let source: [String: String]
    private let target: [String: String]

    init(_ comparison: AccessComparison) {
        func names(_ reading: AccessComparison.Reading) -> [String: String] {
            let logins = reading.memberships.filter { $0.member.database == nil && $0.role.database != nil }.map(\.member.name)
            return Dictionary(logins.map { ($0.lowercased(), $0) }) { first, _ in first }
        }
        (source, target) = (names(comparison.source), names(comparison.target))
    }

    /// Both, where a user is opened by another login on each side.
    func others(of entry: AccessComparison.Entry) -> (source: String, target: String)? {
        guard let one = entry.sourceLogin, let other = entry.targetLogin, one != other else { return nil }
        return (source[one.name.lowercased()] ?? one.text, target[other.name.lowercased()] ?? other.text)
    }
}

/// One account of either server, with the users that a login opens in the
/// database.
struct AccessCompareRow: Sendable, Identifiable {
    enum Group: Sendable, CaseIterable {
        case different, onlyInSource, onlyInTarget, notCompared
        /// Made by the server for its own work, and not equal.
        case ofSystem
        case equal
    }

    let id: AccountName
    let title: String
    let note: String
    let group: Group
    let outcome: AccessComparison.Outcome
    /// The account itself first.
    let entries: [AccessComparison.Entry]

    /// Neither made by the server nor a name for everybody.
    var isOfPerson: Bool { !isSystem && entries.first?.name.isEveryone == false }
    /// What everybody has reaches every account, so it stands with the others.
    var isSystem: Bool { entries.first.map { $0.isSystem && !$0.name.isEveryone } ?? false }
}

/// A comparison in the order in which a person reads it. Made away from the
/// main actor, since a server can have thousands of accounts.
struct AccessCompareResult: Sendable {
    let comparison: AccessComparison
    let names: AccessCompareNames
    let logins: AccessLoginNames
    /// Why what is compared may not be of one time. Empty when it is.
    let timing: [String]
    /// The names of the sides that show an earlier reading, since the last one
    /// failed.
    let notReadAgain: [String]
    let rows: [AccessCompareRow]
    /// What differs between the servers themselves.
    let server: [String]
    /// What was not read or cannot be compared, each once for both sides.
    let unchecked: [AccessReviewSummary.Unchecked]

    init(_ source: AccessRead, _ target: AccessRead, names: AccessCompareNames, timing: [String] = [], notReadAgain: [String] = []) throws {
        comparison = try AccessComparison(source.reading, target.reading)
        self.names = names
        self.timing = timing
        self.notReadAgain = notReadAgain
        logins = AccessLoginNames(comparison)
        rows = Self.rows(of: comparison, names, logins)
        server = AccessCompareText.server(comparison, names)
        unchecked = AccessCompareText.unchecked(comparison, names)
    }

    /// Whether the two can be called the same. One privilege can reach further
    /// in another release, and what was read at another time can have changed.
    var isSame: Bool { comparison.isClean && comparison.haveSameRelease == true && timing.isEmpty }

    /// The accounts and roles that people made.
    var ownCount: Int { rows.count(where: \.isOfPerson) }
    /// How many of them are known to differ.
    var differenceCount: Int { rows.count { $0.isOfPerson && AccessCompareText.isDifference($0.outcome) } }
    /// How many of them could differ.
    var uncertainCount: Int { rows.count { if case .notCompared = $0.outcome { $0.isOfPerson } else { false } } }
    /// Two releases of a server do not make the same roles.
    var systemDifferenceCount: Int { rows.count { $0.isSystem && AccessCompareText.isDifference($0.outcome) } }
    /// Whether what everybody has is known to differ.
    var differsForEveryone: Bool { rows.contains { $0.entries.first?.name.isEveryone == true && AccessCompareText.isDifference($0.outcome) } }

    private static func rows(of comparison: AccessComparison, _ names: AccessCompareNames, _ logins: AccessLoginNames) -> [AccessCompareRow] {
        let accounts = Set(comparison.entries.filter { $0.id.database == nil }.map(\.id))
        var heads: [AccessComparison.Entry] = []
        var users: [AccountName: [AccessComparison.Entry]] = [:]
        for entry in comparison.entries {
            if let login = Self.login(of: entry), accounts.contains(login) { users[login, default: []].append(entry) } else { heads.append(entry) }
        }
        return heads.map { head in
            let own = users[head.id] ?? [], outcome = Self.outcome(of: head, own)
            return AccessCompareRow(
                id: head.id, title: AccessCompareText.account(head), note: AccessCompareText.note(head, own, names, logins),
                group: group(of: outcome, isSystem: head.isSystem && !head.name.isEveryone), outcome: outcome, entries: [head] + own
            )
        }
    }

    /// Nil where the two servers open the user with different logins: it then
    /// belongs to neither of them alone.
    private static func login(of entry: AccessComparison.Entry) -> AccountName? {
        guard let one = entry.sourceLogin, let other = entry.targetLogin else { return entry.sourceLogin ?? entry.targetLogin }
        return one == other ? one : nil
    }

    /// A login that one server lacks is there with its user, or not at all.
    private static func outcome(of head: AccessComparison.Entry, _ users: [AccessComparison.Entry]) -> AccessComparison.Outcome {
        let isAlone = switch head.outcome {
        case .onlyInSource: users.allSatisfy { !AccessCompareText.has($0, on: .target) }
        case .onlyInTarget: users.allSatisfy { !AccessCompareText.has($0, on: .source) }
        case .different, .notCompared, .equal: false
        }
        let all = [head.outcome] + users.map(\.outcome)
        if isAlone { return head.outcome }
        if all.contains(where: AccessCompareText.isDifference) { return users.isEmpty ? head.outcome : .different }
        return all.first { $0 != .equal } ?? .equal
    }

    private static func group(of outcome: AccessComparison.Outcome, isSystem: Bool) -> AccessCompareRow.Group {
        switch outcome {
        case .equal: .equal
        case .different: isSystem ? .ofSystem : .different
        case .onlyInSource: isSystem ? .ofSystem : .onlyInSource
        case .onlyInTarget: isSystem ? .ofSystem : .onlyInTarget
        case .notCompared: isSystem ? .ofSystem : .notCompared
        }
    }
}
