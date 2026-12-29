import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

extension TabFacts {
    /// A plan with what the app found in it, then its steps. With a step
    /// selected, that one and those next to it come first.
    /// - Parameters:
    ///   - isOwn: Whether the person at this Mac wrote the statement. That of
    ///     another session never is.
    ///   - values: Those the statement was sent with for its parameters.
    ///   - known: The columns of the tables it reads.
    init(
        _ plan: PlanResult, _ buffer: ResultBuffer, step selected: Int?, isOwn: Bool = true, sentWith values: [TypedParameter] = [],
        _ reader: TabReader, knowing known: [String] = []
    ) {
        // A reader of the whole statement knows its aliases. For any other they
        // are words of the statement like those of its columns.
        let seesStatement = isOwn && reader.keepsOwnText
        let objects = plan.outline?.items.compactMap(\.step.object) ?? []
        var names = known + objects.filter { [.table, .index].contains($0.kind) }.map(\.name)
        if seesStatement { names += objects.flatMap { [$0.name, $0.planName] } }
        let statements = reader.statements(knowing: names)
        let statement: String = if seesStatement {
            reader.own(plan.statement)
        } else {
            Self.cut(statements.masked(plan.statement), to: isOwn ? 4_000 : .max)
        }
        var lines = ["The plan of a statement on \(plan.engineName).", "Statement: \(statement)"]
        if plan.standsForWrite {
            lines.append("The user asked for the plan of a write. The connection is read-only, where the server plans only queries, so BerryDB asked for the plan of the SELECT that finds the rows.")
        }
        guard case .plan(var summary, let outline)? = plan.reading else {
            self.init(lines + Self.reason(for: plan, buffer, sentWith: values, reader, known))
            return
        }
        guard Self.canLeaveOutValues(of: outline, reader) else {
            self.init(lines + ["The plan is not given: nothing tells where the values in one of its conditions end."])
            return
        }
        lines.append(outline.isMeasured
            ? "The statement ran, so the plan has measured numbers."
            : "The statement was not run: the numbers are estimates of the server.")
        if plan.isForAnyValue { lines.append("The server planned it for any values of its parameters, not for those it was given.") }
        if let time = outline.executionTime { lines.append("Running it took \(Self.milliseconds(time)).") }
        if let cost = outline.totalCost { lines.append("Estimated cost of the whole plan: \(Self.number(cost)).") }
        if let limit = plan.missingRowLimit { lines.append("Running the statement here would add a limit of \(limit) rows, which the plan does not have.") }
        if case .findsRows(var search) = summary.finding {
            search.range = search.range.map { statements.masked(condition: $0) }
            summary.finding = .findsRows(search)
        }
        // For a step it has no words for, the app takes those of the server.
        // Of a table that is joined with itself, it gives the alias too.
        let kept = Set(names)
        @MainActor func given(_ text: String) -> String { seesStatement || kept.contains(text) ? text : statements.masked(text) }
        var joined: [String: String] = [:]
        for object in objects { joined["\(object.name) (\(object.planName))"] = "\(given(object.name)) (\(given(object.planName)))" }
        summary = summary.renamed({ text in
            if let both = joined[text] { return both }
            return given(text)
        }, step: { Self.title($0) })
        let text = PlanSummaryText(summary, engine: plan.engineName, bundle: Self.english)
        var told: [String] = [text.headline]
        told += text.notes
        if let advice = text.advice { told.append(advice) }
        lines.append("The app says about it: \(told.joined(separator: " "))")
        if let warning = plan.warning { lines.append(warning.title) }
        if outline.findings.list.isEmpty {
            lines.append(outline.findings.hasNumbers ? "The app found nothing else that stands out." : "The plan has no numbers to check.")
        }

        let findings = outline.findings.list.map { finding in
            (step: finding.step, entry: Entry(.finding, nil) {
                let words = PlanFindingText(finding, in: outline, engine: plan.engineName, bundle: Self.english)
                let place = finding.step.map { "step \($0 + 1), \(Self.title(outline.items[$0].step.nativeName))" } ?? "the whole plan"
                return "Finding about \(place): \(words.observation) \(words.direction)"
            })
        }
        let steps = outline.items.map { item in Self.entry(of: item, statements, kept) }
        guard let selected, steps.indices.contains(selected) else {
            self.init(lines, findings.map(\.entry) + steps)
            return
        }
        lines.append("Selected: step \(selected + 1).")
        let near = outline.items.indices.filter { index in
            let step = outline.items[index].step
            return index != selected && (step.parent == selected || outline.items[selected].step.parent == index)
        }
        let others = outline.items.indices.filter { $0 != selected && !near.contains($0) }
        var entries: [Entry] = [steps[selected]]
        entries += findings.filter { $0.step == selected }.map(\.entry)
        entries += near.map { steps[$0] }
        entries += findings.filter { $0.step != selected }.map(\.entry)
        entries += others.map { steps[$0] }
        self.init(lines, entries)
    }

    private static func reason(
        for plan: PlanResult, _ buffer: ResultBuffer, sentWith values: [TypedParameter], _ reader: TabReader, _ known: [String]
    ) -> [String] {
        switch plan.reading {
        case .plan?: return []
        case .noSteps?: return ["The server answered with a plan that has no steps."]
        case .unreadable(let isTooLarge)?:
            return [isTooLarge ? "The plan is too large to be read as steps." : "The plan could not be read as steps. It is shown as the rows it came in."]
        case .stopped?: return ["It was stopped before the plan was here."]
        case .notMeasured(let notice)?:
            let detail = notice.detail.map { [reader.error($0, of: plan.statement, sentWith: values, knowing: known)] } ?? []
            return ["There is no plan. \(notice.title)"] + detail
        case nil: return state(of: buffer, reader, statement: plan.statement, sentWith: values, knowing: known)
        }
    }

    /// - Parameter names: Those that are given. Any other one is an alias, or
    ///   what the statement calls a part of itself.
    private static func entry(of item: PlanOutline.Item, _ statements: TabReader.Statements, _ names: Set<String>) -> Entry {
        let step = item.step
        @MainActor func given(_ text: String) -> String { name(names.contains(text) ? text : statements.masked(text)) }
        let found = step.object.map { names.contains($0.name) ? $0.name : "" } ?? ""
        return Entry(.step, title(step.nativeName) + " " + found) {
            let below: String = step.parent.map { ", below step \($0 + 1)" } ?? ""
            var head = "Step \(step.id + 1)\(below): \(title(step.nativeName))"
            if let object = step.object {
                head += " on " + (object.kind == .table ? name(object.schema, object.name) : given(object.name))
                if object.planName != object.name { head += " as \(given(object.planName))" }
                switch object.index {
                case .named(let index, _)?: head += " by the index \(name(index))"
                case .primaryKey?: head += " by the primary key"
                case .temporary?: head += " by a temporary index"
                case nil: break
                }
            }
            var lines = [head], numbers: [String] = []
            if let estimate = step.estimate {
                numbers.append("expected \(number(estimate.rows)) rows" + (estimate.cost.map { ", cost \(number($0))" } ?? ""))
            }
            if let measured = step.measured {
                let time = measured.time.map { ", \(milliseconds($0))" } ?? ""
                numbers.append("measured \(number(measured.rows)) rows in \(number(measured.runs)) runs\(time)")
            }
            if let percent = item.numbers?.share.flatMap({ Int(wholePartOf: ($0 * 100).rounded()) }) { numbers.append("\(percent)% of the plan") }
            if item.numbers?.isHeaviest == true { numbers.append("the heaviest step") }
            if item.numbers?.isFarOff == true { numbers.append("far from what the server expected") }
            if !numbers.isEmpty { lines.append("  " + numbers.joined(separator: "; ")) }
            let parts = PlanStepParts(step)
            for condition in parts.conditions {
                // A part of a statement, which can have the values of it.
                let text = boundNames.contains(condition.name)
                    ? TableRules.keptBack : statements.masked(condition: condition.values.joined(separator: ", "))
                lines.append("  \(condition.name): \(cut(text, to: 1_000))")
            }
            // Counts of the server. Anything else can repeat a value, also a
            // number under a name that no reader knows.
            let counts = parts.others.filter { attribute in
                let name = attribute.name.lowercased()
                return attribute.values.count == 1 && (Double(attribute.values[0]) ?? 0) != 0 && Self.countWords.contains(where: name.contains)
            }
            if !counts.isEmpty { lines.append("  " + counts.map { "\($0.name): \($0.values[0])" }.joined(separator: "; ")) }
            return lines.joined(separator: "\n")
        }
    }

    /// The bounds of a search by an index. MySQL writes those that are texts
    /// without quotes, and MongoDB patterns, so a value there looks like a word
    /// of the language or a name.
    private static let boundNames: Set<String> = ["ranges", "indexBounds"]

    /// Whether every condition that is given can be masked. Where that is in
    /// doubt, the plan goes to nobody.
    static func canLeaveOutValues(of outline: PlanOutline, _ reader: TabReader) -> Bool {
        outline.items.allSatisfy { item in
            PlanStepParts(item.step).conditions.allSatisfy {
                boundNames.contains($0.name) || ValueMask.canRead($0.values.joined(separator: ", "), in: reader.language)
            }
        }
    }

    /// The server's name for a step, up to the first word that is not one of
    /// a plan. MySQL puts the condition behind it, as in `Filter: (note =
    /// 'a')`, and a server that is newer than this list can put a value into
    /// any place. The bound of a skip scan stands behind ` over ` without a
    /// bracket, and can be one of these words itself.
    private static func title(_ native: String) -> String {
        let name = native[..<(native.range(of: " over ")?.lowerBound ?? native.endIndex)]
        let all = name.prefix { !":('\"".contains($0) }.split(separator: " ").map(String.init)
        var words = Array(all.prefix { word in
            word.lowercased().split { "-_".contains($0) }.allSatisfy { stepWords.contains(String($0)) }
        })
        while words.count < all.count, let last = words.last, linkWords.contains(last.lowercased()) { words.removeLast() }
        return words.isEmpty ? "(unknown step)" : words.joined(separator: " ")
    }

    /// They lead to a name, which is given apart from the title.
    private static let linkWords: Set<String> = ["by", "for", "from", "if", "in", "into", "of", "on", "over", "using", "with"]

    /// The words servers make the names of steps of, without those that stand
    /// for a table, an index or a value.
    private static let stepWords = Set("""
        adaptive aggregate aggregated all anti antijoin append are assert assign async automatic away b backward beforehand \
        bitmap bitmapand bitmapor bloom buffered buffering build bulk by cache clustered co collapse columnstore compound computation compute \
        concatenation cond constant correlated count covering cte cube custom deduplicate deduplication deleted delete distinct duplicate \
        duplicates duplicated eager except execution exists fetch fetched filesort filter finalize flow for foreign from full function \
        gather grace group groupaggregate grouped grouping hash hashaggregate hashsetop having heap id ids if immediate impossible in \
        incremental index inner input insert inserted intersect interval into invalidate join key lateral lazy left limit list lockrows \
        lookup loop loops many match matching materialize materialized memoize merge mixedaggregate modifytable most multi named needed \
        nested new no nonclustered of offset on online only operation operator optimized or order ordering over parallel parallelism part partial \
        partitions pivot plan primary project projectset query range records recursive remote remove removal replace result results reuse \
        rid right routine row rows sample scalar scan search segment select semi semijoin seek seq sequence set setop setup single skip \
        sort sorted split spool stream streaming subqueries subquery switch table tables temp temporary text tid to top tree tuplestore \
        udx union unique update updated use used using values virtual weedout where window windowagg windowing with work worktable write zero
        """.split(separator: " ").map(String.init))

    /// Parts of the names servers give to what they count or measure.
    private static let countWords = [
        "_ms", "batches", "blocks", "buckets", "cache", "cost", "cpu", "estimate", "executions", "fetches", "filtered", "grant", "key_length", "loops",
        "lookups", "memory", "pages", "passes", "per_join", "read", "rebinds", "rewinds", "rows", "scans", "searches", "space", "spill", "time",
        "usage", "width", "workers", "written",
    ]

    private static func number(_ value: Double) -> String {
        guard value.isFinite, abs(value) < 1e15 else { return "\(value)" }
        return value == value.rounded() ? "\(Int(value))" : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func milliseconds(_ value: Double) -> String { "\(number(value)) ms" }

    /// The texts of the app are in the language of the Mac. For a reader that
    /// gets the same facts everywhere they are taken from the English table.
    nonisolated static let english: Bundle = {
        guard let path = berryModuleBundle.path(forResource: "en", ofType: "lproj"), let bundle = Bundle(path: path) else { return berryModuleBundle }
        return bundle
    }()
}

extension TabFacts.Kind {
    static let finding = Self("finding")
    static let step = Self("step")
}
