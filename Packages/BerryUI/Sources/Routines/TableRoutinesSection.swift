import BerryDriverKit
import BerryGraph
import SwiftUI

/// The reading of all functions, procedures and triggers into the store, for a
/// page that shows what is stored.
struct RoutineReadingNotice: Equatable {
    var isRunning = false
    /// What the last one has to tell. Nil when all went well.
    var notice: String?
}

/// The functions, procedures and triggers that use a table or view, below its
/// keys. What was found never stands without the number of those that were
/// read, and what can be missing stands below it.
struct TableRoutinesSection: View {
    let stored: StoredRoutines<TableRoutines>
    let object: SchemaObject
    let driver: DriverID
    let widths: ObjectListWidths
    let isUsable: Bool
    let reading: RoutineReadingNotice
    let onAction: (ObjectAction) -> Void

    var body: some View {
        ObjectPartHeader(title: L("Functions, Procedures and Triggers That Use It"))
        if let routines = stored.value {
            ForEach(ListRow.rows(of: "routines", routines.rows.count)) { row in
                TableRoutineRowView(row: routines.rows[row.place], object: object, widths: widths, isUsable: isUsable, onAction: onAction)
                    .objectRow(row.place)
            }
            if routines.isCut {
                Button(L("Show All \(routines.count)")) { onAction(.showRoutines) }
                    .buttonStyle(.link)
                    .font(.callout)
                    .disabled(!isUsable)
                    .padding(.vertical, 3)
            }
            ObjectPartNote(RoutineWording.found(routines, on: driver))
            RoutineWarnings(RoutineWording.canBeMissing(routines, on: driver))
            ObjectPartNote(RoutineWording.notSearched(driver))
        } else {
            UnreadRoutines(stored: stored, isUsable: isUsable, reading: reading, onAction: onAction)
        }
    }
}

private struct TableRoutineRowView: View {
    let row: TableRoutineRow
    let object: SchemaObject
    let widths: ObjectListWidths
    let isUsable: Bool
    let onAction: (ObjectAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ObjectListRow(isNarrow: widths.isNarrow, widths: widths.ofKeys) {
                ObjectLink(name: RoutineWording.name(of: row.routine, besides: object), isUsable: isUsable) {
                    onAction(.showRoutine(row.routine))
                }
            } second: {
                EvidenceLabel(
                    mark: row.mark, text: RoutineWording.ways(of: row) + " · " + RoutineWording.basis(row.basis), alignment: .firstTextBaseline
                )
            } third: {
                Text(databaseText: RoutineWording.kind(row.routine) + (row.isDisabled ? " " + L("(off)") : ""))
                    .foregroundStyle(.secondary)
            }
            // Of these the list does not say who names them, so the weaker mark
            // stands beside them.
            if !row.alsoWrites.isEmpty {
                MarkedNote(mark: .estimated, text: RoutineWording.alsoWrites(row.alsoWrites, besides: object)).padding(.bottom, 3)
            }
            if !row.isReadInFull {
                Label(L("Not read in full"), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.bottom, 3)
            }
        }
    }
}

extension TableRoutineRow {
    var mark: EvidenceMark { basis.mark }
}

extension RoutineUse.Basis {
    /// As `RoutineUse.evidence(readAt:)` has it.
    var mark: EvidenceMark {
        switch self {
        case .server: .measured
        case .text: .estimated
        }
    }
}

/// Why something can be missing, each on a line of its own.
struct RoutineWarnings: View {
    let lines: [String]

    init(_ lines: [String]) { self.lines = lines }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines, id: \.self) { line in
                Label {
                    Text(databaseText: line)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 3)
            }
        }
    }
}

/// Why the store has nothing, with what can be done about it.
struct UnreadRoutines<Value: Sendable>: View {
    let stored: StoredRoutines<Value>
    let isUsable: Bool
    let reading: RoutineReadingNotice
    let onAction: (ObjectAction) -> Void

    var body: some View {
        let reason = UnreadRoutinesReason(stored)
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            EvidenceLabel(mark: .notChecked, text: reason.words, alignment: .firstTextBaseline)
            if let notice = reading.notice, reason.action == .read { Text(databaseText: notice) }
            switch reason.action {
            case .read where reading.isRunning || reason.isReading: Text(L("Reading…"))
            case .read: Button(L("Read Now")) { onAction(.readRoutines) }.controlSize(.small).disabled(!isUsable)
            case .open: Button(L("Open Routines…")) { onAction(.showRoutines) }.controlSize(.small).disabled(!isUsable)
            case .chooseSchemas: Button(L("Schemas to Index…")) { onAction(.chooseSchemas) }.controlSize(.small).disabled(!isUsable)
            case nil: EmptyView()
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 3)
    }
}

/// The words for each reason, and the one thing that can help.
struct UnreadRoutinesReason: Equatable {
    enum Action { case read, open, chooseSchemas }

    let words: String
    let action: Action?
    var isReading = false

    init<Value: Sendable>(_ stored: StoredRoutines<Value>) {
        switch stored {
        case .read: (words, action) = ("", nil)
        case .schemaNotRead: (words, action) = (RoutineWording.schemaNotRead, .chooseSchemas)
        case .unreadable: (words, action) = (RoutinesText.storeFailed, nil)
        case .notRead(let status):
            switch status.situation {
            // Only of a production database can the screen of all routines read
            // more than this page: once, when a person asks.
            case .production: (words, action) = (RoutineWording.notReadHere + " " + status.explanation, .open)
            case .unsaved, .otherDatabase, .notCovered, .notConnected:
                (words, action) = (RoutineWording.notReadHere + " " + status.explanation, nil)
            case .tooManyTables: (words, action) = (RoutineWording.notReadHere + " " + status.explanation, .chooseSchemas)
            case .stopped: (words, action) = (RoutineWording.notReadYet + " " + status.explanation, .read)
            case .neverRead, .current: (words, action) = (RoutineWording.notReadYet, .read)
            case .reading: (words, action, isReading) = (RoutineWording.notReadYet, .read, true)
            }
        }
    }
}
