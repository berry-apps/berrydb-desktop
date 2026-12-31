import BerryGraph
import SwiftUI

/// What the check of the stored schema found in this session, compared with
/// the check before the session began: the line above the object list.
public enum SchemaCheckNote: Equatable, Sendable {
    public enum Cause: Equatable, Sendable {
        /// Why the pass stopped, or nil when an earlier failure still delays
        /// the next pass or the stored schema could not be read.
        case failed(HarvestErrorCode?)
        /// A production connection is never read in the background.
        case production
    }

    /// `count` tables, views, routines and foreign keys were added, changed or
    /// removed since `since`, the last check of an earlier session. `firstChangeID` is the
    /// oldest recorded change among them, where the history opens.
    case changed(count: Int, since: Date, firstChangeID: Int64)
    /// Nothing was recorded since `since`, the last check of an earlier
    /// session.
    case unchanged(since: Date)
    /// The first check of this connection: there is nothing to compare with.
    case recorded
    case notChecked(Cause)

    var symbol: String {
        switch self {
        case .changed: "clock.arrow.circlepath"
        case .unchanged, .recorded: "checkmark.circle"
        case .notChecked: "exclamationmark.triangle"
        }
    }

    var text: String {
        switch self {
        case let .changed(count, since, _):
            // The count comes first: after the time it would read as its
            // seconds.
            return count == 1
                ? L("1 schema change since \(ReadTime.withDay(since))")
                : L("\(count) schema changes since \(ReadTime.withDay(since))")
        case let .unchanged(since):
            return L("No schema changes since the last check on \(ReadTime.withDay(since))")
        case .recorded:
            return L("Schema recorded for the first time")
        case let .notChecked(cause):
            return L("Schema changes not checked: \(Self.reason(cause))")
        }
    }

    /// `isWithoutRoutines` for a check that did not read the routines: a text
    /// about the whole schema would then say more than was looked at.
    func text(isWithoutRoutines: Bool) -> String {
        if case .notChecked = self { return text }
        return isWithoutRoutines ? L("\(text). Only tables and views were checked.") : text
    }

    static func reason(_ cause: Cause) -> String {
        switch cause {
        case .production: L("a production connection is not read in the background")
        case .failed(.connectionFailed): L("the connection to the database was lost or could not be opened")
        case .failed(.permissionDenied): L("this account may not read the schema of the database")
        case .failed(.timeout): L("reading the schema took too long")
        case .failed(.cancelled): L("the check was stopped")
        case .failed(.storeWriteFailed): L("the result could not be saved")
        case .failed(.introspectionFailed): L("the database did not answer a read of its schema")
        case .failed(nil): L("the last check did not finish")
        }
    }
}

/// One line, not a dialog: it takes no focus and asks nothing. With changes
/// it is a button that opens Schema History at the oldest of them.
struct SchemaCheckLine: View {
    let note: SchemaCheckNote
    var isWithoutRoutines = false
    let open: (Int64) -> Void

    var body: some View {
        Group {
            if case let .changed(_, _, firstChangeID) = note {
                Button {
                    open(firstChangeID)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                        label
                        Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                    }
                    .foregroundStyle(.tint)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Show these changes in Schema History"))
                .accessibilityHint(L("Show these changes in Schema History"))
            } else {
                label.foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var label: some View {
        Label(note.text(isWithoutRoutines: isWithoutRoutines), systemImage: note.symbol)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
