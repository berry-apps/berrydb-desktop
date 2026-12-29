import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Two plans that were read and laid side by side, with everything the view
/// needs of them.
struct PlanComparisonReading: Sendable {
    struct Side: Sendable {
        let source: ComparedPlan
        let outline: PlanOutline
    }

    enum Problem: Error, Equatable {
        case engines(String, String)
        /// The plan with this place could not be read.
        case plan(ComparedPlan.Place, KeptPlan.Problem)
        case tooLarge
    }

    let before: Side
    let after: Side
    let comparison: PlanComparison
    /// The tables of both plans.
    let tables: [PlanObject]

    var statementsDiffer: Bool {
        guard let first = before.source.plan.statement, let second = after.source.plan.statement else { return false }
        return QueryReplayRecord.hash(of: first) != QueryReplayRecord.hash(of: second)
    }

    /// Set when one plan has a row limit that the other does not have, or
    /// another one.
    var rowLimits: (before: Int?, after: Int?)? {
        let limits = (before.source.plan.addedRowLimit, after.source.plan.addedRowLimit)
        return limits.0 == limits.1 ? nil : limits
    }

    var namesNoStatement: Bool { before.source.plan.statement == nil || after.source.plan.statement == nil }

    /// Not on the main actor: a plan can have thousands of steps.
    static func make(_ before: ComparedPlan, _ after: ComparedPlan, objects: [SchemaObject]) async throws(Problem) -> Self {
        let engines = (before.plan.engine, after.plan.engine)
        guard engines.0 == engines.1 else { throw .engines(engines.0.rawValue, engines.1.rawValue) }
        func read(_ source: ComparedPlan) throws(Problem) -> (graph: PlanGraph, summary: PlanSummary) {
            do throws(KeptPlan.Problem) { return try source.plan.read(objects: objects) } catch { throw .plan(source.place, error) }
        }
        let first = try read(before), second = try read(after)
        let limits = (before.plan.addedRowLimit != nil, after.plan.addedRowLimit != nil)
        guard let comparison = PlanComparison.make(before: first.graph, after: second.graph, addedLimits: limits)
        else { throw .tooLarge }
        var tables = first.graph.tables
        tables += second.graph.tables.filter { table in !tables.contains { $0.name == table.name && $0.schema == table.schema } }
        return Self(
            before: Side(source: before, outline: PlanOutline(first.graph, marksHeaviest: first.summary.marksHeaviest)),
            after: Side(source: after, outline: PlanOutline(second.graph, marksHeaviest: second.summary.marksHeaviest)),
            comparison: comparison, tables: tables
        )
    }
}

/// What a comparison says in words.
struct PlanComparisonText {
    private let text: (String.LocalizationValue) -> String

    init(bundle: Bundle = berryModuleBundle) { text = { String(localized: $0, bundle: bundle) } }

    /// The change in one line, and what is to be known about it.
    func verdict(_ comparison: PlanComparison) -> (title: String, detail: String?) {
        let isSame = comparison.hasSameSteps
        let steps = isSame ? text("Both plans have the same steps.") : text("The steps differ.")
        let numbers: String, change: String?
        switch comparison.total {
        case .time(let before, let after):
            numbers = text("Total time: \(PlanNumberText.time(before)) before, \(PlanNumberText.time(after)) after.")
            change = percent(before, after).map { after < before ? text("\($0) faster") : text("\($0) slower") }
        case .cost(let before, let after):
            numbers = text("Estimated cost: \(PlanNumberText.cost(before)) before, \(PlanNumberText.cost(after)) after.")
            change = percent(before, after).map { after < before ? text("\($0) lower cost") : text("\($0) higher cost") }
        case .estimatedAndMeasured:
            return (steps, text("One plan is estimated and one is measured. An estimate has no times, so only the steps are compared."))
        case .unknown:
            return (steps, text("These plans have no total that can be compared, so only the steps are."))
        }
        guard comparison.isWithinNoise == false, let change else {
            // Two runs of one plan are never the same to the millisecond.
            return isSame
                ? (text("No meaningful change"), steps + " " + numbers)
                : (steps, text("The total is about the same.") + " " + numbers)
        }
        return (change, numbers + " " + steps)
    }

    /// How the texts that the two plans are of differ beside the query itself.
    func rowLimits(_ limits: (before: Int?, after: Int?)) -> String {
        switch limits {
        case (let first?, let second?): text("The row limit differs: \(first) rows before, \(second) rows after.")
        case (let limit?, nil), (nil, let limit?):
            text("One of the plans has the limit of \(limit) rows that running the query adds. The other has no limit.")
        case (nil, nil): ""
        }
    }

    /// Nil when there was nothing before.
    private func percent(_ before: Double, _ after: Double) -> String? {
        guard before > 0 else { return nil }
        let share = abs(after - before) / before
        // "900% slower" is harder to grasp than ten times.
        if share >= 1.95 { return text("\((after / before).formatted(.number.precision(.significantDigits(1...2)))) times") }
        return PlanNumberText.share(share)
    }

    func label(_ change: PlanComparison.Change) -> String {
        switch change {
        case .same: ""
        case .replaced: text("Replaced")
        case .added: text("Added")
        case .removed: text("Removed")
        case .rowLimit: text("Row limit")
        }
    }

    /// A line of the comparison with its numbers, for VoiceOver.
    func spoken(_ row: PlanComparison.Row, in reading: PlanComparisonReading) -> String {
        func side(_ title: String, _ step: Int?, _ outline: PlanOutline) -> String? {
            guard let item = step.map({ outline.items[$0] }) else { return nil }
            var parts = ["\(title): \(item.text.action) \(item.targetWithIndex)"]
            if let numbers = item.numbers {
                parts.append("\(text("Rows")) \(numbers.rows)")
                parts.append("\(outline.basis == .time ? text("Time") : text("Cost")) \(numbers.amount)")
            }
            return parts.joined(separator: ", ")
        }
        let mark = row.change == .same ? text("Unchanged") : label(row.change)
        let sides = [side(text("Before"), row.before, reading.before.outline), side(text("After"), row.after, reading.after.outline)]
        return ([mark] + sides.compactMap(\.self)).joined(separator: ". ")
    }

    static func symbol(_ change: PlanComparison.Change) -> String {
        switch change {
        case .same: "equal"
        case .replaced: "arrow.triangle.swap"
        case .added: "plus"
        case .removed: "minus"
        case .rowLimit: "text.line.last.and.arrowtriangle.forward"
        }
    }

    /// When, where and how a plan was made.
    func source(_ side: ComparedPlan, isMeasured: Bool) -> String {
        let plan = side.plan
        let engine = [plan.engine.rawValue, plan.serverVersion.map { String($0.prefix(40)) }].compactMap(\.self).joined(separator: " ")
        return [
            plan.takenAt.map(Self.date) ?? text("Date not known"), plan.database, engine,
            isMeasured ? text("Measured") : text("Estimated, not run"),
            plan.standsForWrite == true ? text("Plan of the SELECT only") : nil,
        ].compactMap(\.self).joined(separator: " · ")
    }

    func place(_ place: ComparedPlan.Place) -> String {
        switch place {
        case .shown: text("This plan")
        case .saved: text("Saved plan")
        case .tab(let title): text("Tab “\(title)”")
        case .file(let name): name
        }
    }

    /// A save in a menu or a list. `hasDatabases` is false for an engine
    /// without them, whose saves of an earlier version lack no name.
    func save(_ record: SavedPlanRecord, hasDatabases: Bool = true) -> String {
        let kind = record.planKind.map { $0 == .actual ? text("Measured") : text("Estimated") }
        let time = record.isPlanOnly && record.planKind != .actual ? nil : PlanNumberText.time(record.durationMS)
        let isMissing = hasDatabases && record.isDatabaseKnown != true
        let database = record.databaseName ?? (isMissing ? text("Database not recorded") : nil)
        return [Self.date(record.ts), database, kind, time, record.note].compactMap(\.self).joined(separator: " · ")
    }

    static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    func problem(_ problem: PlanComparisonReading.Problem) -> (title: String, detail: String?) {
        switch problem {
        case .engines(let first, let second):
            (text("Plans of different engines cannot be compared."), text("One is from \(first) and the other from \(second)."))
        case .tooLarge: (text("These plans are too large to compare."), nil)
        case .plan(let place, let problem): (Self.problem(problem, text), self.place(place))
        }
    }

    static func problem(_ problem: KeptPlan.Problem, _ text: (String.LocalizationValue) -> String = { L($0) }) -> String {
        switch problem {
        case .damaged: text("This plan is damaged and cannot be read.")
        case .missing: text("This plan is no longer kept.")
        case .unknownFile: text("This file holds no plan that BerryDB can read.")
        case .tooLarge: text("This plan is too large to show as steps.")
        case .noSteps: text("This plan has no steps.")
        }
    }
}

extension PlanOutline.Item {
    /// The index tells two reads of one table apart.
    var targetWithIndex: String {
        guard case .named(let index, _) = step.object?.index, !text.action.contains(index) else { return text.target }
        return text.target + " (\(index))"
    }
}
