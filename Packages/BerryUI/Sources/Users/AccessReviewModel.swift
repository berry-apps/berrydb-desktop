import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What the review of all accounts needs of its connection.
struct AccessReviewSource: Sendable {
    /// The name of the connection.
    var name: String
    /// Nothing is read then before a person asks for it. Asked each time,
    /// since a connection can get the label while it is open.
    var isProduction: @MainActor @Sendable () -> Bool
    /// It reads the same in whichever database the connection is.
    var isOfWholeServer = false
    /// Reads what is held in the given database besides what is held on the
    /// server. Nil for the database of the connection.
    var review: @Sendable (_ database: String?) async throws -> AccessReview
}

/// A review in the order in which a person reads it: what was found, what was
/// not checked, and what was checked without a finding.
struct AccessReviewSummary {
    struct Found: Identifiable {
        let kind: AccessRisk.Kind
        /// Those managed by the provider last.
        let risks: [AccessRisk]
        let ofProvider: Int

        var id: AccessRisk.Kind { kind }
        var toLookAt: Int { risks.count - ofProvider }
    }

    struct Unchecked: Identifiable, Equatable {
        let id: Int
        let title: String
        let text: String
        /// Another database can be read in place of the one that was.
        var offersDatabases = false
    }

    struct Nothing: Identifiable {
        let kind: AccessRisk.Kind
        let text: String

        var id: AccessRisk.Kind { kind }
    }

    let review: AccessReview
    let found: [Found]
    /// Without the administrators, which every server has.
    var toLookAt: Int { found.filter { $0.kind != .administrator }.map(\.toLookAt).reduce(0, +) }
    let unchecked: [Unchecked]
    let nothingFound: [Nothing]
    /// What the engine does not have.
    let absent: [AccessRisk.Kind]
    /// Those that can be read in place of the one that was, by name.
    let otherDatabases: [String]
    private let denials: [AccessObject: [AccessGrant]]
    /// The users of each login, which no path of a risk names.
    private let ownUsers: [AccountName: [AccountName]]
    private let withHiddenLogin: Set<AccountName>

    /// An empty password is the most urgent and the easiest to mend. That one
    /// never expires is what most servers start with, and can be said of every
    /// account.
    private static let inOrder: [AccessRisk.Kind] = {
        let first: [AccessRisk.Kind] = [.emptyPassword, .canBecomeAdministrator, .administrator], last = AccessRisk.Kind.neverExpires
        return first + AccessRisk.Kind.allCases.filter { !first.contains($0) && $0 != last } + [last]
    }()

    init(_ review: AccessReview) {
        self.review = review
        let product = review.listing.scope.product
        let risks = Dictionary(grouping: review.risks, by: \.kind)
        let found = Self.inOrder.compactMap { kind in
            risks[kind].map { risks in
                let provided = risks.filter(\.isProviders)
                return Found(kind: kind, risks: risks.filter { !$0.isProviders } + provided, ofProvider: provided.count)
            }
        }
        self.found = found.filter { $0.toLookAt > 0 } + found.filter { $0.toLookAt == 0 }

        let outcomes = Self.inOrder.compactMap { kind in review.outcomes[kind].map { (kind: kind, outcome: $0) } }
        nothingFound = outcomes.compactMap { kind, outcome -> Nothing? in
            switch outcome {
            case .nothingFound, .nothingFoundIn: Nothing(kind: kind, text: AccessReviewText.text(outcome))
            case .found, .nothingFoundAmong, .notChecked, .engineHasNone: nil
            }
        }
        absent = outcomes.filter { $0.outcome == .engineHasNone }.map(\.kind)

        // Nothing is hidden where there is nothing.
        let gaps = review.held.gaps.filter { $0.cause != .reason(.engineHasNone) }
        let databases = gaps.compactMap { gap -> String? in if case .database(let name) = gap.subject { name } else { nil } }
        // The connection of another engine stays in its own database.
        let canChoose = product == .sqlServer
        denials = switch product {
        case .sqlServer, .azureSQLDatabase: Dictionary(grouping: review.held.grants.map(\.grant).filter { $0.kind == .denied }, by: \.object)
        // The rules have weighed what is revoked in part on MySQL.
        case .postgres, .mysql, .mariadb: [:]
        }
        ownUsers = denials.isEmpty ? [:] : Dictionary(
            grouping: review.memberships.filter { AccessEntry.shownRoles([$0.role], of: $0.member).isEmpty }, by: \.member
        ).mapValues { $0.map(\.role) }
        withHiddenLogin = Set(review.listing.accounts.filter(\.hasHiddenLogin).map(\.name))
        otherDatabases = canChoose ? databases.sorted { $0.localizedStandardCompare($1) == .orderedAscending } : []

        let weighed = gaps.filter { Self.isWeighed($0.subject, on: product) }
        let limited = weighed.map { (gap: $0, kinds: review.kinds(limitedBy: $0)) }
        var lines = Self.kinds(outcomes, apartFrom: Set(limited.flatMap(\.kinds))) + Self.weighed(limited, found: Set(risks.keys))
        let hidden = gaps.first { $0.subject == .otherDatabases }?.cause
        if !databases.isEmpty {
            lines.append((AccessReviewText.title(.otherDatabases), AccessReviewText.otherDatabases(databases, hidden: hidden, canChoose: canChoose)))
        } else if let hidden {
            lines.append((AccessReviewText.title(.otherDatabases), AccessReviewText.notChecked(hidden)))
        }
        if gaps.contains(where: { $0.subject == .signInRules }), let text = AccessReviewText.signInRules(product) {
            lines.append((AccessReviewText.title(.signInRules), text))
        }
        if gaps.contains(where: { $0.subject == .otherKinds }) {
            lines.append((AccessReviewText.title(.otherKinds), AccessReviewText.neverRead(product)))
        }
        let choice = canChoose && !databases.isEmpty ? AccessReviewText.title(.otherDatabases) : nil
        unchecked = lines.enumerated().map { place, line in
            Unchecked(id: place, title: line.title, text: line.text, offersDatabases: line.title == choice)
        }
    }

    /// `AccountInfo.hasHiddenLogin` of the account.
    func hasHiddenLogin(_ risk: AccessRisk) -> Bool { withHiddenLogin.contains(risk.account) }

    /// Whether the account, its user in the database, a role on its way or
    /// everybody is denied the very privilege. One that comes by another role
    /// is not known here.
    func isDenied(_ risk: AccessRisk) -> Bool {
        guard let object = risk.object, let privileges = risk.privilege?.components(separatedBy: ", ") else { return false }
        let holders = [risk.account] + risk.path + ownUsers[risk.account, default: []]
        return denials[object, default: []].contains { denial in
            !Set(denial.privileges).isDisjoint(with: privileges) && (denial.holder.isEveryone || holders.contains(denial.holder))
        }
    }

    private typealias Line = (title: String, text: String)
    private typealias Outcomes = [(kind: AccessRisk.Kind, outcome: AccessReview.Outcome)]

    /// The rules that looked at a part or at nothing, one line for those that
    /// came to the same. Those with one title share a line, each with its own
    /// reason.
    /// - Parameter limited: those said with what was not read.
    private static func kinds(_ outcomes: Outcomes, apartFrom limited: Set<AccessRisk.Kind>) -> [Line] {
        var groups: [(outcome: AccessReview.Outcome, kinds: [AccessRisk.Kind])] = []
        for (kind, outcome) in outcomes {
            switch outcome {
            case .found, .nothingFound, .nothingFoundIn, .engineHasNone: continue
            case .notChecked where limited.contains(kind): continue
            case .notChecked, .nothingFoundAmong: break
            }
            if let index = groups.firstIndex(where: { $0.outcome == outcome }) {
                groups[index].kinds.append(kind)
            } else {
                groups.append((outcome, [kind]))
            }
        }
        var lines: [Line] = []
        for (outcome, kinds) in groups {
            let title = AccessReviewText.title(ofRulesWith: outcome)
            let text = L("Rules: \(AccessReviewText.names(kinds)).") + " " + AccessReviewText.text(outcome)
            if let index = lines.firstIndex(where: { $0.title == title }) {
                lines[index].text += "\n" + text
            } else {
                lines.append((title, text))
            }
        }
        return lines
    }

    /// What was not read and why, one line for each reason, with the rules
    /// that could not look because of it, and those that found something in
    /// what was read and can have missed more.
    private static func weighed(_ limited: [(gap: AccessGap, kinds: [AccessRisk.Kind])], found: Set<AccessRisk.Kind>) -> [Line] {
        var groups: [(cause: AccessGap.Cause, titles: [String], kinds: Set<AccessRisk.Kind>)] = []
        for (gap, kinds) in limited {
            let title = AccessReviewText.title(gap.subject)
            guard let index = groups.firstIndex(where: { $0.cause == gap.cause }) else {
                groups.append((gap.cause, [title], Set(kinds)))
                continue
            }
            if !groups[index].titles.contains(title) { groups[index].titles.append(title) }
            groups[index].kinds.formUnion(kinds)
        }
        return groups.map { cause, titles, kinds in
            let missed = kinds.subtracting(found).sorted(), partly = kinds.intersection(found).sorted()
            var sentences = [AccessReviewText.notChecked(cause)]
            if !missed.isEmpty { sentences.append(L("Not looked for because of this: \(AccessReviewText.names(missed)).")) }
            if !partly.isEmpty { sentences.append(L("There can be more of these: \(AccessReviewText.names(partly)).")) }
            return (titles.joined(separator: ", "), sentences.joined(separator: " "))
        }
    }

    /// Whether a rule weighs it. Hidden accounts are said above the whole
    /// review, but PostgreSQL hides none, only which roles they can give
    /// themselves. The others have lines of their own.
    private static func isWeighed(_ subject: AccessGap.Subject, on product: AccessScope.Product) -> Bool {
        switch subject {
        case .accounts: if case .postgres = product { true } else { false }
        case .signIn, .grants, .tables, .programs, .files, .parameters, .trustedDatabases, .laterGrants: true
        case .database, .otherDatabases, .signInRules, .otherKinds: false
        }
    }
}

/// The review of all accounts, read as a whole when a person comes for it. On
/// a production connection it takes a press on the button.
@MainActor
@Observable
final class AccessReviewModel {
    enum RowID: Hashable {
        case kind(AccessRisk.Kind)
        case risk(AccessRisk.ID)
        /// The way to all findings of one rule.
        case all(AccessRisk.Kind)
        case unchecked(Int)
        case nothingFound
    }

    /// How many findings of one rule are listed before all are asked for.
    static let firstRows = FindingsModel.firstRows

    private(set) var source: AccessReviewSource?
    /// The last one that was read. It stays while another is read, and when
    /// that one fails or is stopped.
    private(set) var summary: AccessReviewSummary?
    /// Nil for the database of the connection.
    private(set) var database: String?
    /// The databases to choose from. They stay when one is chosen, which
    /// clears what was read.
    private(set) var databases: [String] = []
    /// Accounts were changed here after what is shown began to be read.
    var isOutdated: Bool { summary != nil && changes != changesRead }
    private var changes = 0
    private var changesRead = 0
    var selection: RowID?
    private(set) var open = AccessReviewModel.openAtFirst
    private var whole: Set<AccessRisk.Kind> = []
    @ObservationIgnored private var wasStopped = false
    /// What starts, stops and ends a reading.
    @ObservationIgnored private(set) lazy var check = ProductionCheck { [weak self] in try await self?.readOnce() }

    private static let openAtFirst = Set(AccessRisk.Kind.allCases.map(RowID.kind))

    // MARK: Reading

    /// - Parameter isSamePlace: false for another connection or database, whose
    ///   accounts have nothing to do with those that were read.
    func use(_ source: AccessReviewSource?, isSamePlace: Bool) {
        if !isSamePlace || source == nil { forget() }
        self.source = source
    }

    /// For a person who opens the screen. Not on a production connection, and
    /// not again after an error or a stop, which would send the same once more.
    func readIfNeeded() {
        guard let source, !source.isProduction(), summary == nil, check.failure == nil, !wasStopped else { return }
        read()
    }

    /// For a person who asks to read the whole tab again, on a production
    /// connection as well. What was never read there waits for the button that
    /// says what it sends.
    func reload() {
        guard let source, !source.isProduction() || summary != nil else { return }
        read()
    }

    func read() {
        guard source != nil else { return }
        wasStopped = false
        check.start()
    }

    /// For an account that was made, changed or dropped in this tab. It is not
    /// read again by itself: that can take minutes.
    func accountsWereChanged() { changes += 1 }

    /// What was read before stays, with its time.
    ///
    /// - Parameter isByPerson: false when the tab was closed, so that it may
    ///   read by itself once it is open again.
    func stop(isByPerson: Bool = true) {
        guard check.isReading else { return }
        wasStopped = isByPerson
        check.stop()
    }

    /// Reads another database. What was read of the one before goes, so that
    /// nobody takes it for the one that is named now.
    func choose(_ database: String) {
        guard database != self.database else { return }
        drop()
        self.database = database
        readIfNeeded()
    }

    /// The connection is gone, or is in another database.
    func forget() {
        drop()
        (database, databases) = (nil, [])
    }

    private func drop() {
        check.forget()
        (summary, selection, wasStopped) = (nil, nil, false)
        (open, whole) = (Self.openAtFirst, [])
    }

    private func readOnce() async throws {
        // A stop can come before the task runs, and `begin` would undo it.
        try Task.checkCancellation()
        guard let source else { throw CancellationError() }
        let number = try check.begin().number, changes = self.changes
        do {
            let review = try await source.review(database)
            try Task.checkCancellation()
            guard check.finish(number) else { throw CancellationError() }
            changesRead = changes
            show(AccessReviewSummary(review))
            NSAccessibility.announce(L("The review was read. Findings: \(review.risks.count)."))
        } catch {
            check.end(number, with: error, words: UserAccessText.message)
            throw error
        }
    }

    private func show(_ summary: AccessReviewSummary) {
        self.summary = summary
        // The one that was read is a choice too, once another is open.
        let read = summary.review.listing.scope.database
        databases = summary.otherDatabases.isEmpty ? [] : (summary.otherDatabases + [read].compactMap(\.self))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if let selection, !rows.contains(selection) { self.selection = nil }
    }

    // MARK: What the list shows

    func shown(_ found: AccessReviewSummary.Found) -> ArraySlice<AccessRisk> {
        whole.contains(found.kind) ? found.risks[...] : found.risks.prefix(Self.firstRows)
    }

    func isOpen(_ row: RowID) -> Bool { open.contains(row) }

    func setOpen(_ row: RowID, _ isOpen: Bool) {
        if isOpen { open.insert(row) } else { open.remove(row) }
        if let selection, !rows.contains(selection) { self.selection = row }
    }

    func showAll(_ kind: AccessRisk.Kind) {
        guard let found = summary?.found.first(where: { $0.kind == kind }) else { return }
        let next = found.risks.dropFirst(Self.firstRows).first
        whole.insert(kind)
        // The row that was pressed is gone.
        if selection == .all(kind) { selection = next.map { .risk($0.id) } }
    }

    /// The heading that a row is under.
    func heading(of row: RowID) -> RowID? {
        switch row {
        case .risk(let id): summary?.found.first { $0.risks.contains { $0.id == id } }.map { .kind($0.kind) }
        case .all(let kind): .kind(kind)
        case .kind, .unchecked, .nothingFound: nil
        }
    }

    func risk(_ row: RowID) -> AccessRisk? {
        guard case .risk(let id) = row else { return nil }
        return summary?.review.risks.first { $0.id == id }
    }

    /// Those that can be selected, from top to bottom.
    var rows: [RowID] {
        guard let summary else { return [] }
        let found = summary.found.flatMap { found -> [RowID] in
            guard isOpen(.kind(found.kind)) else { return [.kind(found.kind)] }
            let shown = self.shown(found)
            return [.kind(found.kind)] + shown.map { .risk($0.id) } + (shown.count < found.risks.count ? [.all(found.kind)] : [])
        }
        return found + summary.unchecked.map { .unchecked($0.id) } + (summary.nothingFound.isEmpty ? [] : [.nothingFound])
    }
}
