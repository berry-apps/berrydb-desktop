import BerryCore
import Foundation

/// One step of a plan in the words of the table: the step as the engine calls
/// it, what it reads, and how.
struct PlanStepText: Equatable {
    var step: String
    var target: String
    var reading: String
    /// Tells a read from start to end and a search apart without colour.
    var symbolName: String

    /// `showsAlias` adds the plan's own name for a table that the plan reads
    /// more than once.
    init(_ step: PlanStep, showsAlias: Bool = false, bundle: Bundle = berryModuleBundle) {
        func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: bundle) }
        // What these steps read stands in the second column.
        let verb = ["SCAN", "SEARCH", "BLOOM FILTER"].first { step.nativeName.hasPrefix($0 + " ") }
        self.step = step.object == nil ? step.nativeName : verb ?? step.nativeName
        target = step.object.map { object in
            showsAlias && object.kind == .table && object.name.lowercased() != object.planName.lowercased()
                ? "\(object.name) (\(object.planName))" : object.name
        } ?? ""
        symbolName = Self.symbolName(of: step.operation)
        reading = Self.reading(of: step, text)
    }

    private static func symbolName(of operation: PlanOperation) -> String {
        switch operation {
        case .fullScan, .fullIndexScan, .filterBuild: "text.justify"
        case .indexSeek, .searchWithoutCondition: "magnifyingglass"
        case .temporaryIndexSeek: "hammer"
        case .virtualTable: "puzzlepiece"
        case .sort: "arrow.up.arrow.down"
        case .constant: "number"
        case .subquery: "square.stack"
        case .group: "arrow.triangle.branch"
        case .notedRows, .remote, .nestedLoop, .hashJoin, .mergeJoin, .hash, .aggregate, .window, .limit, .keep,
            .append, .gather, .modify, .unknown:
            "questionmark"
        }
    }

    private static func reading(of step: PlanStep, _ text: (String.LocalizationValue) -> String) -> String {
        let isDerived = step.object?.kind == .derived
        switch step.operation {
        case .fullScan:
            if isDerived { return text("Every row of this result") }
            return step.mayStopEarly ? text("Every row, or fewer if it stops early") : text("Every row")
        case .fullIndexScan:
            guard case .named(let index, _) = step.object?.index else { return text("By index") }
            return step.mayStopEarly
                ? text("Every entry of index \(index), or fewer if it stops early") : text("Every entry of index \(index)")
        case .filterBuild: return text("Every row once, to build a filter")
        case .searchWithoutCondition: return text("For the smallest or largest value")
        case .temporaryIndexSeek:
            guard let condition = step.condition else { return text("Temporary index, built on every run") }
            return text("Temporary index, built on every run (\(condition))")
        case .indexSeek:
            switch (step.object?.index, step.condition) {
            case (.named(let index, _), let condition?): return text("By index \(index) (\(condition))")
            case (.named(let index, _), nil): return text("By index \(index)")
            case (.primaryKey, let condition?): return text("By primary key (\(condition))")
            case (.primaryKey, nil): return text("By primary key")
            default: return text("By index")
            }
        case .virtualTable: return text("As the virtual table decides")
        case .constant: return text("Values written in the statement")
        case .sort:
            if step.nativeName.hasSuffix(" DISTINCT") { return text("Removes duplicates") }
            return step.nativeName.hasSuffix(" GROUP BY") ? text("Sorts rows to group them") : text("Sorts the rows")
        case .subquery: return text("Builds a result that other steps read")
        case .group, .notedRows, .remote, .nestedLoop, .hashJoin, .mergeJoin, .hash, .aggregate, .window, .limit,
            .keep, .append, .gather, .modify:
            return ""
        case .unknown: return text("BerryDB does not know this step")
        }
    }
}
