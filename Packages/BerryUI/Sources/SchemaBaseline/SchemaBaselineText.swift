import BerryGraph
import BerryStore
import Foundation

/// The words about a baseline.
enum SchemaBaselineText {
    private static func text(_ date: Date) -> String { SchemaCompareText.text(date) }

    // MARK: What is pinned

    static func source(_ baseline: SchemaBaseline) -> String {
        let taken = text(baseline.takenAt)
        return switch baseline.source {
        case .now: L("The baseline is the schema of this connection on \(taken).")
        case .recorded: L("The baseline is the schema of this connection on \(taken), taken from its history.")
        case let .file(name): L("The baseline is from the file “\(name)”, which was saved on \(taken).")
        case let .connection(name): L("The baseline is the schema of “\(name)” on \(taken). Later changes there do not change it.")
        }
    }

    static func pinned(_ baseline: SchemaBaseline) -> String { L("Pinned on \(text(baseline.pinnedAt)).") }

    // MARK: The last check

    /// What the last check says. "The schema matches" only when all of it was
    /// compared.
    static func result(_ check: SchemaBaseline.Check?) -> String {
        guard let check else { return L("The schema was not checked against the baseline yet.") }
        var lines: [String] = []
        if let problem = check.problem { lines.append(L("The last check did not finish: \(reason(problem)).")) }
        if check.counted > 0 {
            lines.append(L("Tables and views that differ from the baseline: \(check.counted)."))
        } else if check.problem == nil {
            if check.accepted == 0 {
                lines.append(check.isSure ? L("The schema matches the baseline.") : L("No differences in what could be compared."))
            } else {
                lines.append(check.isSure ? L("No other differences.") : L("No other differences in what could be compared."))
            }
        }
        if let unchecked = check.unchecked { lines.append(notChecked(unchecked) + ".") }
        if check.accepted > 0 { lines.append(L("Differences accepted as intended: \(check.accepted).")) }
        return lines.joined(separator: " ")
    }

    /// Beside whatever else is wrong: a table that is dropped while a schema is
    /// not recorded, or after a right was lost, is told by this alone.
    static func notChecked(_ unchecked: SchemaBaseline.Unchecked) -> String {
        L("Tables and views not checked: \(unchecked.count)")
    }

    /// One table or view that is listed and not counted. `isGone` tells that
    /// the account does not list it at all.
    static func notChecked(isAccepted: Bool, isGone: Bool) -> String {
        if isAccepted, isGone {
            return L("Not checked: this account does not list it any more. It was dropped, or the account lost its right to it. The difference that was accepted is kept.")
        }
        return isAccepted
            ? L("Not checked: only a part of this can be seen at present, and that is as it was accepted.")
            : L("Not checked: this account does not see everything, so this can still be as in the baseline.")
    }

    /// Accepted ones that the list of differences does not show.
    static func unseen(_ keys: [SchemaObjectKey]) -> String {
        let names = keys.prefix(5).map(\.qualifiedName).joined(separator: ", ") + (keys.count > 5 ? ", …" : "")
        return L("Accepted differences that cannot be seen at present: \(names).")
    }

    static func changed(_ count: Int) -> String {
        L("Tables and views that changed since they were listed, or are compared in another way by now: \(count). The list shows how they differ at present.")
    }

    static func symbol(_ check: SchemaBaseline.Check?) -> String {
        guard let check else { return "questionmark.circle" }
        if check.problem != nil { return "exclamationmark.triangle" }
        if check.counted > 0 { return "pencil.circle" }
        return check.isSure ? "checkmark.circle" : "questionmark.circle"
    }

    static func times(_ check: SchemaBaseline.Check) -> String {
        guard check.problem != nil else { return L("Last check: \(text(check.at)).") }
        let failed = L("Last attempt: \(text(check.at)).")
        guard let finished = check.finishedAt else { return failed + " " + L("No check has finished yet.") }
        return failed + " " + L("Last check that finished: \(text(finished)).")
    }

    static func reason(_ problem: SchemaBaseline.Problem) -> String {
        switch problem {
        case let .failed(code):
            return SchemaCheckNote.reason(.failed(HarvestErrorCode(rawValue: code)))
        case let .notRead(count):
            return L("tables and views that could not be read completely: \(count)")
        case let .schemas(names):
            let listed = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? ", …" : "")
            return L("these schemas of the baseline are not recorded any more: \(listed)")
        case .rights:
            return L("this account does not see every table and view any more")
        case .engine:
            return L("the server is of another engine than the baseline")
        case let .hidden(count):
            return L("tables and views of the baseline that were dropped or that this account may not see: \(count)")
        case .unreadable:
            return L("the stored baseline could not be read")
        case .notCompared:
            return L("the recorded schema could not be compared with the baseline")
        }
    }

    // MARK: Without automatic checks

    static func manual(_ manual: SchemaBaselineModel.Manual) -> String {
        switch manual {
        case .production:
            L("Automatic checks are not available: BerryDB does not read a production connection in the background. Check Now reads its schema once, on a connection of its own.")
        case .noLicence:
            L("Automatic checks are not available: they need the schema history, which is part of BerryDB Intelligence. Check Now reads the schema once, on a connection of its own.")
        case .unsaved:
            L("Save the connection to pin a baseline for it.")
        case .notCovered:
            L("The schema of this kind of database cannot be compared.")
        case .otherDatabase:
            L("The baseline of a connection is for its own database. This window shows another one.")
        }
    }

    static func failure(_ error: any Error) -> String {
        switch error {
        case let SchemaBaselines.Refusal.anotherEngine(one, other):
            return L("The schema is of \(SchemaCompareText.engine(one)) and this connection is \(SchemaCompareText.engine(other)). A baseline has to be of the same engine. Nothing was changed.")
        case SchemaBaselines.Refusal.empty:
            return L("No table or view was found in it, so it cannot be a baseline. Nothing was changed.")
        case let SchemaBaselines.Refusal.noSharedSchema(names):
            let listed = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? ", …" : "")
            return L("None of its schemas is recorded for this connection: \(listed). Nothing was changed.")
        case SchemaFile.Failure.tooLarge:
            return L("The schema takes more than 64 MB, the most that BerryDB keeps of one, so it cannot be a baseline. Nothing was changed.")
        case SchemaBaselines.Refusal.replaced:
            return L("The baseline was replaced or removed in the meantime.")
        case SchemaBaselines.Refusal.outdated:
            return L("The schema was read again in the meantime. Check Now lists what differs at present.")
        case SchemaBaselines.Refusal.unreadable:
            return unreadable
        case SchemaBaselines.Refusal.notSaved:
            return manual(.unsaved)
        case let SchemaBaselines.Refusal.notWhole(code):
            let reason = SchemaCheckNote.reason(.failed(code))
            return L("The schema could not be read completely, so nothing was pinned: \(reason).")
        default:
            guard let failure = error as? SchemaSidesReader.SideFailure else { return SchemaCompareText.reason(error) }
            return L("The schema could not be read. \(failure.error.localizedDescription)")
        }
    }

    static var unreadable: String {
        L("There is a baseline for this connection, and this version of BerryDB cannot read it. A later version may have written it. Update BerryDB, or remove the baseline to pin another one.")
    }

    // MARK: Badge and timeline

    /// With the time, since a connection that is checked only by hand shows
    /// what an old check found. Nil for a baseline that cannot be read.
    static func badge(_ check: SchemaBaseline.Check?) -> String {
        guard let check else { return unreadable }
        var lines: [String] = []
        if let problem = check.problem { lines.append(L("The check against the baseline did not finish: \(reason(problem)).")) }
        if check.counted > 0 { lines.append(L("Tables and views that differ from the baseline: \(check.counted).")) }
        if let unchecked = check.unchecked { lines.append(notChecked(unchecked) + ".") }
        return (lines + [times(check)]).joined(separator: " ")
    }

    static func moment(_ moment: SchemaDriftMoment) -> String {
        switch moment.kind {
        case let .unchecked(unchecked): notChecked(unchecked)
        case .began: L("The schema began to differ from the baseline")
        case .ended(.matched): L("The schema matches the baseline again")
        case .ended(.accepted): L("The last differences from the baseline were accepted")
        case .ended(.renewed): L("Another baseline was pinned")
        case .ended(.removed): L("The baseline was removed")
        }
    }

    static func symbol(_ moment: SchemaDriftMoment) -> String {
        switch moment.kind {
        case .began: "pin.slash"
        case .ended: "pin"
        case .unchecked: "eye.slash"
        }
    }
}

/// When the schema began to differ from its baseline, or stopped to, and since
/// when some of it is not checked.
struct SchemaDriftMoment: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case began
        case ended(SchemaDriftRecord.End)
        case unchecked(SchemaBaseline.Unchecked)
    }

    let id: String
    let at: Date
    let kind: Kind

    /// The latest first.
    static func all(of drifts: [SchemaDriftRecord], _ unchecked: SchemaBaseline.Unchecked? = nil) -> [SchemaDriftMoment] {
        var moments: [SchemaDriftMoment] = []
        if let unchecked { moments.append(SchemaDriftMoment(id: "unchecked", at: unchecked.since, kind: .unchecked(unchecked))) }
        for drift in drifts {
            if let end = drift.endedAt { moments.append(SchemaDriftMoment(id: "end \(drift.id)", at: end, kind: .ended(drift.reason ?? .matched))) }
            moments.append(SchemaDriftMoment(id: "begin \(drift.id)", at: drift.beganAt, kind: .began))
        }
        return moments.sorted { $0.at > $1.at }
    }
}

/// One row of the timeline: a recorded change, or a moment of the drift.
enum SchemaTimelineRow: Identifiable {
    case mark(SchemaChangeRecord)
    case drift(SchemaDriftMoment)

    var id: String {
        switch self {
        case let .mark(mark): "mark \(mark.id ?? 0)"
        case let .drift(moment): moment.id
        }
    }

    /// The latest first. A drift that a check found stands above the change
    /// the same check recorded.
    static func all(
        _ marks: [SchemaChangeRecord], _ drifts: [SchemaDriftRecord], _ unchecked: SchemaBaseline.Unchecked? = nil
    ) -> [SchemaTimelineRow] {
        var moments = SchemaDriftMoment.all(of: drifts, unchecked)[...]
        var rows: [SchemaTimelineRow] = []
        for mark in marks {
            while let next = moments.first, next.at >= mark.at {
                rows.append(.drift(next))
                moments = moments.dropFirst()
            }
            rows.append(.mark(mark))
        }
        rows.append(contentsOf: moments.map { SchemaTimelineRow.drift($0) })
        return rows
    }
}
