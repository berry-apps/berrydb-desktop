import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words of the screen for findings. Those about a finding and a check are
/// in `FindingWords`.
enum FindingsText {
    static func title(_ group: Finding.Group) -> String {
        switch group {
        case .stopsWork: L("What can stop work")
        case .unanswered: L("What the database cannot answer")
        case .tidy: L("What could be tidied")
        }
    }

    /// - Parameter count: nil while nothing is known.
    static func title(_ filter: FindingsModel.Filter, count: Int?) -> String {
        let name = switch filter {
        case .open: L("Open findings")
        case .answered: L("Answered")
        case .setAside: L("Set aside")
        case .noLongerFound: L("No longer found")
        }
        return count.map { name + " (\($0.formatted()))" } ?? name
    }

    /// A sentence about all that the check found is wrong for a part of it.
    static func heading(_ heading: FindingsModel.Heading) -> String {
        heading.count == heading.total
            ? FindingWords.heading(heading.check, count: heading.count)
            : L("\(FindingWords.name(heading.check)): \(heading.count) of \(heading.total)")
    }

    // MARK: What was looked at

    /// Nil where they are as old as the schema, whose time stands above the
    /// list, and where no check looks at any.
    static func statistics(_ report: FindingsReport) -> String? {
        guard report.coverage.needsStatistics else { return nil }
        guard let readAt = report.statisticsReadAt else { return L("Statistics: not read") }
        let time = ReadTime.text(readAt)
        return time == ReadTime.text(report.schemaReadAt) ? nil : L("Statistics read at: \(time)")
    }

    /// What is known where no finding can stop work, or not every check for
    /// that ran. Nil where nothing has to be said, where the database has no
    /// table to look at, and where the empty list says it of all checks.
    ///
    /// - Parameter isFound: whether one is in the list.
    static func urgent(_ report: FindingsReport, isFound: Bool) -> String? {
        guard !report.ran.isEmpty || !report.gaps.isEmpty else { return nil }
        let checks = urgentChecks(report), ran = checks.filter(report.ran.contains).count
        guard !checks.isEmpty else { return L("The checks for this do not apply to this kind of database.") }
        if report.items.isEmpty, ran == checks.count, !isPartOfUrgentLeft(report) { return nil }
        let ranOfAll = ran < checks.count ? L("\(ran) of \(checks.count) checks ran.") : nil
        var lines: [String?]
        if isFound {
            lines = [ranOfAll]
        } else if report.items.contains(where: { checks.contains($0.finding.check) }) {
            let aside = urgentCount(report, .setAside), answered = urgentCount(report, .answered)
            lines = [
                L("No finding is open here."), aside > 0 ? L("Set aside: \(aside)") + "." : nil,
                answered > 0 ? L("Answered: \(answered)") + "." : nil, ranOfAll,
            ]
        } else if ran == 0 {
            lines = [checks.count == 1 ? L("The check for this did not run.") : L("None of the \(checks.count) checks ran.")]
        } else {
            let limit = report.seesEverything == false ? L("This account may not see every table and view.") : nil
            if ran < checks.count {
                lines = [L("\(ran) of \(checks.count) checks ran and found nothing."), limit]
            } else if checks.count == 1 {
                lines = [L("The check for this found nothing."), limit]
            } else {
                lines = [
                    limit == nil
                        ? L("The \(checks.count) checks found nothing.")
                        : L("The \(checks.count) checks found nothing in what this account sees."),
                ]
            }
        }
        // The count above already tells of a check that did not run at all.
        let isTableLeft = report.gaps.contains { checks.contains($0.check) && report.ran.contains($0.check) }
        if isTableLeft { lines.append(L("Not every table was looked at.")) }
        let said = lines.compactMap(\.self)
        return said.isEmpty ? nil : said.joined(separator: " ")
    }

    /// The checks for what can stop work that this kind of database can have.
    private static func urgentChecks(_ report: FindingsReport) -> [Finding.Check] {
        let without = report.notForEngine
        return Finding.Group.stopsWork.checks.filter { !without.contains($0) }
    }

    /// Findings about what can stop work.
    static func urgentCount(_ report: FindingsReport, _ state: FindingsReport.State) -> Int {
        let checks = Finding.Group.stopsWork.checks
        return report.items.count { $0.state == state && checks.contains($0.finding.check) }
    }

    /// Whether a check for what can stop work did not look, or not at every
    /// table.
    static func isPartOfUrgentLeft(_ report: FindingsReport) -> Bool {
        let checks = urgentChecks(report)
        return report.gaps.contains { checks.contains($0.check) }
    }

    /// The report is read from the store of the app. Without that word the
    /// error would seem to be one of the database.
    static func failure(_ error: any Error) -> String {
        L("BerryDB could not read its own database: \(error.localizedDescription)")
    }

    /// The numbers on the screen are then older than they would be.
    static func failure(_ failure: FindingsReport.StatisticsFailure) -> String {
        [L("The last reading of the statistics (\(ReadTime.text(failure.at))) failed."), FindingWords.why(failure)]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// - Parameter isOneReading: whether nothing will be read again by itself,
    ///   as on a production database.
    static func waiting(_ indexes: IndexesWaiting, isOneReading: Bool = false) -> String {
        let count = indexes.indexes == 1
            ? L("1 index has no counted use so far.") : L("\(indexes.indexes) indexes have no counted use so far.")
        if isOneReading {
            return count + " "
                + L("To say more takes readings over \(IndexUse.daysToWatch) days, and BerryDB does not do that by itself on a production database.")
        }
        let watched = indexes.daysWatched ?? 0
        let time = (1..<IndexUse.daysToWatch).contains(watched)
            ? L("BerryDB has watched for \(watched) of \(IndexUse.daysToWatch) days.")
            : L("BerryDB says more after readings over \(IndexUse.daysToWatch) days.")
        return count + " " + time
    }

    // MARK: Rows to check

    /// Nil when each was counted once.
    static func neverCounted(_ rows: RowsToCheck) -> String? {
        rows.neverCounted == 0 ? nil : L("Relationships never checked against the rows: \(rows.neverCounted)")
    }

    /// By the estimate of the server. Nil where that is not known.
    static func size(of item: RowsToCheck.Item) -> String? { item.tableRows.map { L("about \(ReadingText.rows($0))") } }

    /// Why they are listed, and that listing them reads nothing.
    static var aboutRowsToCheck: String {
        L("The database does not say whether every value has a match. Rows are read only after a click.")
    }

    // MARK: Nothing found

    /// Where the list is empty, though nobody searched.
    static func nothing(_ filter: FindingsModel.Filter, in report: FindingsReport) -> String {
        switch filter {
        case .open where report.isWithoutTables: L("The last check found no table or view that this account can see.")
        case .open where report.items.isEmpty && report.decided > 0: L("No finding is open. Each one was answered or set aside.")
        case .open where report.items.isEmpty && report.ran.isEmpty: L("No check ran.")
        case .open where report.items.isEmpty && report.seesEverything == false:
            L("The \(report.ran.count) checks that ran found nothing in what this account sees.")
        case .open where report.items.isEmpty: L("The \(report.ran.count) checks that ran found nothing.")
        case .open: L("No finding is open. Each one was answered or set aside.")
        case .answered: L("No finding was answered yet.")
        case .setAside: L("No finding was set aside yet.")
        case .noLongerFound: L("Every answer still has its finding, as far as the checks ran.")
        }
    }

    // MARK: Answers

    /// Nil where there is nothing to say.
    static func change(_ answer: FindingAnswer?, of finding: Finding) -> String? {
        knownChange(answer)
            ?? (answer != nil && answer?.isChanged == nil && finding.mark != nil ? L("Not known whether it changed since") : nil)
    }

    /// Also for a closed row, where nobody would look for it.
    static func knownChange(_ answer: FindingAnswer?) -> String? {
        guard let answer else { return nil }
        if answer.isFromElsewhere { return L("Written while this connection led to another server, database or file") }
        let isAside = answer.status == .setAside
        guard let rise = answer.rise, isAside || !rise.isOfAnotherLimit else {
            return answer.isChanged == true ? L("The structure has changed since then") : nil
        }
        if rise.isOfAnotherLimit { return L("Set aside when the type or the limit was different") }
        let now = percent(rise.now)
        guard let then = rise.then.map(percent) else {
            return isAside ? L("Set aside earlier, now \(now) of the limit is used") : L("Answered earlier, now \(now) of the limit is used")
        }
        return isAside ? L("Set aside at \(then) of the limit, now \(now)") : L("Answered at \(then) of the limit, now \(now)")
    }

    private static func percent(_ number: Int) -> String { (Double(number) / 100).formatted(.percent) }

    static func done(_ done: FindingAnswerEditor.Done) -> String {
        if let decision = done.decision { return RelationshipText.done(decision) }
        return done.setsAside ? L("Set aside: \(done.count)") : L("Answered: \(done.count)")
    }

    /// Above what is typed about findings that the list does not show.
    static func outOfSight(_ draft: FindingAnswerEditor.Draft) -> String {
        draft.items.count == 1
            ? L("This finding is not in the list now. The text is not saved yet.")
            : L("These findings are not in the list now. The text is not saved yet.")
    }

    /// What is typed. An answer and a reason can be typed at the same place.
    static func fieldTitle(of draft: FindingAnswerEditor.Draft) -> String {
        draft.setsAside ? L("Why nothing needs to be done") : L("Answer")
    }

    /// The button that saves a draft.
    static func save(_ draft: FindingAnswerEditor.Draft) -> String { draft.setsAside ? L("Set Aside") : L("Save") }

    /// What saving a draft does that the field does not show.
    static func effects(of draft: FindingAnswerEditor.Draft) -> [String] {
        var lines: [String] = []
        if draft.items.count > 1 { lines.append(L("The reason is kept with each of these findings: \(draft.items.count)")) }
        switch draft.seen?.state {
        case .confirmed? where draft.setsAside: lines.append(L("This takes the place of the answer."))
        case .dismissed? where !draft.setsAside: lines.append(L("This takes the place of the reason."))
        default: break
        }
        guard draft.setsAside else { return lines }
        lines.append(L("What is set aside stays in the list “Set aside” and can be opened again there."))
        if draft.items.count == 1, let next = draft.items[0].finding.opensAgainAtPercent {
            lines.append(L("It opens again by itself once \(percent(next)) of the limit is used."))
        }
        return lines
    }

    /// Why a draft without words is not saved. The text that is there goes
    /// with a button of its own.
    static func empty(_ draft: FindingAnswerEditor.Draft) -> String {
        guard draft.seen != nil, let item = draft.items.first else { return AnnotationScreenText.failure(AnnotationScreenText.NotKept.empty) }
        return L("An empty text is not saved. To remove the text that is there, cancel and choose “\(remove(item))”.")
    }

    /// The button that removes the text.
    static func remove(_ item: FindingsReport.Item) -> String { item.state == .open ? L("Delete…") : L("Open Again…") }

    /// The question before that.
    static func removal(_ item: FindingsReport.Item) -> String {
        item.state == .open ? L("Delete this text?") : L("Delete the text and open the finding again?")
    }

    /// The button that saves the text once more as it is.
    static func keep(_ item: FindingsReport.Item) -> String {
        // Another reason can set the finding aside here meanwhile.
        let isAgain = item.answer?.entry.state == .dismissed && (item.state == .open || item.answer?.isFromElsewhere == true)
        return isAgain ? L("Set Aside Again") : L("Keep This Answer")
    }

    /// What an answer is typed about. Nil for nothing.
    static func subject(of draft: FindingAnswerEditor.Draft) -> String? {
        guard let first = draft.items.first?.finding else { return nil }
        return draft.items.count == 1 ? FindingWords.title(first) : FindingWords.heading(first.check, count: draft.items.count)
    }

    /// The button that opens the field for the answer.
    static func answer(_ item: FindingsReport.Item) -> String {
        item.answer?.status == .answered ? L("Change Answer") : L("Answer")
    }

    /// The button that opens the field for the reason.
    static func setAside(_ item: FindingsReport.Item) -> String {
        switch item.answer?.status {
        case .setAside: L("Change Reason")
        case nil where item.dismissedBefore != nil: L("Add a Reason")
        default: L("Set Aside…")
        }
    }

    static func setAllAside(_ heading: FindingsModel.Heading) -> String {
        let count = heading.withoutText.count
        return count == heading.count ? L("Set Aside All \(count)…") : L("Set Aside the \(count) without an Answer…")
    }

    static func offer(_ entry: SchemaAnnotation) -> String {
        L("An earlier answer may belong here: “\(linesJoined(entry.value, limit: 80))”")
    }

    /// Earlier versions kept neither who dismissed a finding nor why.
    static func dismissed(_ date: Date) -> String {
        L("Dismissed on \(AnnotationScreenText.date(date)) in an earlier version, without a reason")
    }

    static func candidate(_ finding: Finding) -> String {
        L("It may belong to this finding: \(FindingWords.title(finding))")
    }

    // MARK: Recent queries

    /// A number of findings only beside that of the queries it is about.
    static func queries(_ report: InsightsReport?) -> String {
        guard let report else { return L("Looking at recent queries…") }
        let count = report.insights.count, all = report.queries, read = report.queriesRead
        if read > 0 {
            return read < all
                ? L("Recent queries looked at: \(read) of \(all). Findings: \(count)")
                : L("Recent queries looked at: \(read). Findings: \(count)")
        }
        if let failure = report.historyFailure { return L("Recent queries not analyzed: \(failure)") }
        if let reason = report.workloadSkipped { return L("Recent queries not analyzed: \(why(reason))") }
        return all > 0 ? L("No plan could be read for the recent queries. Tried: \(all)") : L("No recent SELECT to look at yet")
    }

    /// Why only some of them were looked at. Nil where that is not so.
    static func queriesLeft(_ report: InsightsReport?) -> String? {
        guard let report, report.queriesRead > 0, let reason = report.workloadSkipped else { return nil }
        return L("The other recent queries were not analyzed: \(why(reason))")
    }

    private static func why(_ reason: ProbeSkipReason) -> String {
        switch reason {
        case .noProfile: L("the connection is not a saved profile")
        case .production: L("the connection is labelled production")
        case .planUnsupported: L("EXPLAIN is not available for this connection")
        case .engineDeferred: L("plans of this database are not analyzed yet")
        case .sessionHoldsHiddenState: L("a transaction or session setting is open on the connection")
        case .sideConnectionUnavailable: L("no separate connection is available for query plans")
        }
    }
}
