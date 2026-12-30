import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Observation

/// The accounts of two servers side by side. Nothing is read before a person
/// asks for it, and what was read is in memory alone, until the tab closes.
@MainActor
@Observable
final class AccessCompareModel {
    typealias Side = SchemaComparison.Side
    typealias Sides = [Side: ConnectionProfile]
    typealias Read = @MainActor (Sides) async throws -> [Side: PairAnswer<AccessRead>]

    /// One side as it was read last.
    struct ReadSide: Sendable {
        let profileID: UUID
        let name: String
        /// Of the reading that gave `read`: sides with the same one were read
        /// together.
        let turn: Int
        /// Nil when it was never read.
        var read: AccessRead?
        var readAt: Date
        /// Why the last try gave nothing. What an earlier one gave stays. It can
        /// name a file on this Mac, so it is for the screen alone.
        var failure: String?
    }

    /// What there is to show of the two sides.
    enum Shown: Sendable {
        case comparison(AccessCompareResult)
        /// The other side was not read, so nothing is called a difference.
        case oneSide(AccessReviewSummary)
        case notComparable(String)
        case nothing
    }

    /// Production connections that a press would read.
    struct Question: Identifiable {
        let id = UUID()
        /// What is read after a yes, those that are not production as well.
        let sides: Sides
        let names: [String]
    }

    /// How a reading or a new comparison ended, to be spoken.
    struct Ending: Equatable {
        let turn: Int
        let text: String
    }

    enum RowID: Hashable {
        /// The heading of those that `unchecked` names.
        case notChecked
        case group(AccessCompareRow.Group)
        case account(AccountName)
        /// The way to all accounts of one group.
        case all(AccessCompareRow.Group)
        case unchecked(Int)
    }

    let choice: PairChoice
    private(set) var kept: [Side: ReadSide] = [:]
    /// Nil until the two sides are worked out.
    private(set) var shown: Shown? { didSet { arrange() } }
    private(set) var ending: Ending?
    private(set) var reading: Set<Side> = []
    private(set) var isComparing = false
    var question: Question?
    var search = "" {
        didSet {
            guard search != oldValue else { return }
            if oldValue.isEmpty || search.isEmpty { closedInSearch = [] }
            arrange()
            selectWhatIsShown()
        }
    }
    var selection: RowID?
    private(set) var open = AccessCompareModel.openAtFirst
    private var whole: Set<AccessCompareRow.Group> = []
    /// A search opens every group that has a match, until a person closes it.
    private var closedInSearch: Set<AccessCompareRow.Group> = []
    /// Those that the search finds. Worked out once for each search: a server
    /// can have thousands, and a view asks for them often.
    private var sections: [AccessCompareRow.Group: [AccessCompareRow]] = [:]

    @ObservationIgnored private let read: Read
    /// The reading or the working out that runs.
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    /// Only the last one counts, and none once it was stopped.
    @ObservationIgnored private var turn = 0

    /// Those that are the same are the most, and nobody comes for them first.
    private static let openAtFirst = Set(AccessCompareRow.Group.allCases.filter { $0 != .equal }.map(RowID.group))

    init(choice: PairChoice, read: @escaping Read) {
        self.choice = choice
        self.read = read
    }

    // MARK: The pair

    var isRunning: Bool { !reading.isEmpty || isComparing }

    var isSameConnection: Bool { choice.source != nil && choice.source == choice.target }

    var canCompare: Bool { !isRunning && choice.profiles != nil && !isSameConnection }

    /// Whether what is kept is of the two connections that are chosen now. It
    /// is not shown below the names of others.
    var isOfChoice: Bool {
        guard let one = kept[.source], let other = kept[.target] else { return false }
        return one.profileID == choice.source && other.profileID == choice.target
    }

    /// After the choice changed. Sides that only changed their places are
    /// worked out again, and no server is asked.
    func followChoice() {
        guard !isRunning, let one = kept[.source], let other = kept[.target], one.profileID != other.profileID,
              one.profileID == choice.target, other.profileID == choice.source else { return }
        (kept[.source], kept[.target]) = (other, one)
        shown = nil
        turn += 1
        let number = turn
        isComparing = true
        task = Task { [weak self] in await self?.workOut(number, after: []) }
    }

    // MARK: Reading

    func compare() {
        guard canCompare, let profiles = choice.profiles else { return }
        ask(profiles)
    }

    /// Reads one side, and compares it with the other as that was read before.
    func readAgain(_ side: Side) {
        guard canCompare, isOfChoice, let profile = choice.profiles?[side] else { return }
        ask([side: profile])
    }

    /// A connection labelled Production is read after a yes to its name, each
    /// time.
    private func ask(_ sides: Sides) {
        let production = Side.allCases.compactMap { sides[$0] }.filter(\.isProduction)
        guard !production.isEmpty else { return start(sides) }
        question = Question(sides: sides, names: production.map { choice.label(of: $0) })
    }

    func confirm(_ question: Question) {
        self.question = nil
        guard !isRunning else { return }
        start(question.sides)
    }

    private func start(_ sides: Sides) {
        let names = sides.mapValues { choice.label(of: $0) }
        // What is kept of another pair is of no use beside these.
        if !isOfChoice || sides.contains(where: { kept[$0.key]?.profileID != $0.value.id }) { drop() }
        turn += 1
        let number = turn
        reading = Set(sides.keys)
        task = Task { [read, weak self] in
            // A stop can come before this has its turn.
            guard !Task.isCancelled else { return }
            do {
                let answers = try await read(sides)
                try Task.checkCancellation()
                guard let self, self.turn == number else { return }
                for (side, answer) in answers {
                    if let profile = sides[side] { self.keep(answer, of: profile, named: names[side] ?? profile.name, on: side) }
                }
                (self.reading, self.isComparing) = ([], true)
                await self.workOut(number, after: Set(sides.keys))
            } catch {
                // Only a stop ends here: a side that fails is an answer.
                guard let self, self.turn == number else { return }
                self.reading = []
            }
        }
    }

    /// The last reading that gave something stays, with its time.
    private func keep(_ answer: PairAnswer<AccessRead>, of profile: ConnectionProfile, named name: String, on side: Side) {
        if answer.value == nil, let known = kept[side], known.read != nil {
            kept[side]?.failure = answer.failure
        } else {
            kept[side] = ReadSide(
                profileID: profile.id, name: name, turn: turn, read: answer.value, readAt: answer.readAt, failure: answer.failure
            )
        }
    }

    /// - Parameter read: the sides that were just asked.
    private func workOut(_ number: Int, after read: Set<Side>) async {
        guard let one = kept[.source], let other = kept[.target] else {
            isComparing = false
            return
        }
        let worked = try? await offMainActor { try Self.worked(one, other) }
        guard turn == number, let worked else { return }
        (shown, isComparing) = (worked, false)
        selectWhatIsShown()
        // An older result is nothing new.
        let failed = [(Side.source, one), (.target, other)].filter { read.contains($0.0) && $0.1.read != nil && $0.1.failure != nil }
        let text = failed.isEmpty ? AccessCompareText.ending(worked) : failed.map { AccessCompareText.notReadAgain($0.1) }.joined(separator: " ")
        ending = Ending(turn: number, text: text)
    }

    /// Throws only when it is cancelled.
    private nonisolated static func worked(_ one: ReadSide, _ other: ReadSide) throws -> Shown {
        guard let source = one.read, let target = other.read else {
            guard let read = one.read ?? other.read else { return .nothing }
            return .oneSide(AccessReviewSummary(read.review))
        }
        let names = AccessCompareNames(source: one.name, target: other.name)
        do {
            return .comparison(try AccessCompareResult(
                source, target, names: names, timing: AccessCompareText.timing(one, other),
                notReadAgain: AccessCompareText.older(one, other).map(\.name)
            ))
        } catch AccessComparison.Failure.differentProducts(let one, let other) {
            return .notComparable(AccessCompareText.differentProducts(one, other, names))
        }
    }

    /// Ends the reading for a person. What was read before stays.
    func stop() {
        guard !reading.isEmpty else { return }
        end()
        ending = Ending(turn: turn, text: L("Stopped"))
    }

    /// The tab is gone: both readings end, and what was read goes too.
    func close() {
        end()
        question = nil
        drop()
    }

    private func end() {
        turn += 1
        task?.cancel()
        task = nil
        (reading, isComparing) = ([], false)
    }

    private func drop() {
        (kept, shown, selection) = ([:], nil, nil)
        (open, whole, closedInSearch) = (Self.openAtFirst, [], [])
    }

    // MARK: What the list shows

    var result: AccessCompareResult? {
        if case .comparison(let result)? = shown { result } else { nil }
    }

    private var searched: String { search.trimmingCharacters(in: .whitespaces) }

    private func arrange() {
        let text = searched
        sections = Dictionary(grouping: (result?.rows ?? []).filter { row in
            text.isEmpty || row.entries.contains { $0.name.text.localizedCaseInsensitiveContains(text) }
        }, by: \.group)
    }

    /// Those of a group that the search finds.
    func rows(in group: AccessCompareRow.Group) -> [AccessCompareRow] { sections[group] ?? [] }

    var hasNoMatch: Bool { !searched.isEmpty && sections.isEmpty }

    func listed(_ rows: [AccessCompareRow], of group: AccessCompareRow.Group) -> ArraySlice<AccessCompareRow> {
        whole.contains(group) ? rows[...] : rows.prefix(FindingsModel.firstRows)
    }

    func isOpen(_ row: RowID) -> Bool {
        if case .group(let group) = row, !searched.isEmpty { return !closedInSearch.contains(group) }
        return open.contains(row)
    }

    func setOpen(_ row: RowID, _ isOpen: Bool) {
        if case .group(let group) = row, !searched.isEmpty {
            if isOpen { closedInSearch.remove(group) } else { closedInSearch.insert(group) }
        } else if isOpen {
            open.insert(row)
        } else {
            open.remove(row)
        }
        if let selection, !selectable.contains(selection) { self.selection = row }
    }

    func showAll(_ group: AccessCompareRow.Group) {
        let next = rows(in: group).dropFirst(FindingsModel.firstRows).first
        whole.insert(group)
        // The row that was pressed is gone.
        if selection == .all(group) { selection = next.map { .account($0.id) } }
    }

    /// Opens or closes the selected row. False for one that has nothing more.
    func activate() -> Bool {
        switch selection {
        case .group?, .account?, .notChecked?:
            if let selection { setOpen(selection, !isOpen(selection)) }
            return true
        case .all(let group)?:
            showAll(group)
            return true
        case .unchecked?, nil: return false
        }
    }

    /// As the arrow keys do in an outline: to the left closes the row, or goes
    /// up to its heading.
    func fold(_ isOpen: Bool) -> Bool {
        guard let selection else { return false }
        if self.isOpen(selection) != isOpen {
            switch selection {
            case .group, .account, .notChecked:
                setOpen(selection, isOpen)
                return true
            case .all, .unchecked: break
            }
        }
        guard !isOpen, let heading = self.heading(of: selection) else { return false }
        self.selection = heading
        return true
    }

    private func heading(of row: RowID) -> RowID? {
        switch row {
        case .account(let id): result?.rows.first { $0.id == id }.map { .group($0.group) }
        case .all(let group): .group(group)
        case .unchecked: .notChecked
        case .group, .notChecked: nil
        }
    }

    /// From top to bottom.
    var selectable: [RowID] {
        guard let result else { return [] }
        let accounts = AccessCompareRow.Group.allCases.flatMap { group -> [RowID] in
            let rows = self.rows(in: group)
            guard !rows.isEmpty else { return [] }
            guard isOpen(.group(group)) else { return [.group(group)] }
            let listed = self.listed(rows, of: group)
            return [.group(group)] + listed.map { .account($0.id) } + (listed.count < rows.count ? [.all(group)] : [])
        }
        guard !result.unchecked.isEmpty else { return accounts }
        return [.notChecked] + (isOpen(.notChecked) ? result.unchecked.map { .unchecked($0.id) } : []) + accounts
    }

    private func selectWhatIsShown() {
        if let selection, !selectable.contains(selection) { self.selection = nil }
    }
}
