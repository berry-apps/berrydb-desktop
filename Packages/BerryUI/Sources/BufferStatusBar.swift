import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// Status line under a result grid — shared by table tabs and editor results.
/// It merges status, readonly reason, errors, and pending changes actions into a single compact line.
struct BufferStatusBar: View {
    let buffer: ResultBuffer

    // Optional parameters for inline pending-changes management
    var pendingCount: Int = 0
    var isApplying: Bool = false
    var applyError: String? = nil
    var readOnlyReason: String? = nil
    var canEdit: Bool = true

    var onDiscard: (() -> Void)? = nil
    /// Opens the SQL of the pending changes, from where they are saved.
    var onReview: (() -> Void)? = nil
    var reviewShortcut: KeyboardShortcut? = nil
    var rowInspectorOpen: Binding<Bool>? = nil
    /// Reads the rows after a result that stopped at its row limit.
    var onLoadMore: (() -> Void)? = nil
    /// False while staged changes hold it back.
    var canLoadMore: Bool = false
    /// The connection has no transactions, so each change is saved on its
    /// own.
    var savesOneByOne: Bool = false
    /// How far such a save got, while it runs.
    var applyProgress: ApplyProgress? = nil
    /// Opens the statements that take the last save back; nil without one.
    var onUndoSave: (() -> Void)? = nil
    /// The rows are being read for that.
    var isPreparingUndo: Bool = false
    /// Which rows do not show what the server holds after a save.
    var savedRowsNote: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            WindowEnvironmentBadge()

            // 1. Buffer State (rowCount, duration, loading indicator, etc.)
            HStack(spacing: 8) {
                switch buffer.state {
                case .running:
                    ProgressView().controlSize(.small)
                    Text(stopText(of: buffer) ?? L("Loading…"))
                case .complete:
                    if let note = stopText(of: buffer) { Label(note, systemImage: "info.circle").lineLimit(1).help(note) }
                    Text(L("\(buffer.rowCount) rows"))
                    if buffer.isCutShort {
                        Label(L("More rows left out"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(StatusMark.uncertain.color)
                            .help(L("The statement was sent without the automatic row limit, or the values of these rows already fill the memory set aside for one result. The rows after them are not shown. Filter the rows, set a limit in the statement, leave out large columns, or export every row to a file."))
                    }
                    if let notices = buffer.stats?.notices, !notices.isEmpty {
                        let texts = notices.map(\.text)
                        Label(texts.joined(separator: " "), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(StatusMark.uncertain.color)
                            .lineLimit(1)
                            .help(texts.joined(separator: "\n"))
                    }
                    if let stats = buffer.stats {
                        if let affected = stats.rowsAffected {
                            Text(L("\(Int(affected)) affected"))
                                .foregroundStyle(.secondary)
                        }
                        Text(Self.format(stats.duration))
                            .foregroundStyle(.secondary)
                        if let units = stats.consumedCapacity {
                            Text(Self.format(readCapacity: units))
                                .foregroundStyle(.secondary)
                                .help(L("Read capacity units consumed"))
                        }
                    }
                    loadMoreControl
                case .cancelled:
                    Text(stopText(of: buffer) ?? "").lineLimit(1).help(stopText(of: buffer) ?? "")
                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                        .foregroundStyle(StatusMark.failed.color)
                    Text(message)
                        .lineLimit(1)
                        .textSelection(.enabled)
                        .help(message)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(message, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.plain)
                    .help(L("Copy error"))
                    .accessibilityLabel(L("Copy error"))
                }
            }

            // 2. Read-only reason
            if let reason = readOnlyReason, !canEdit {
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill").accessibilityHidden(true).font(.caption2)
                    Text(reason)
                }
                .foregroundStyle(.secondary)
            }

            // 3. Apply Error (Inline)
            if let error = applyError {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true).font(.caption2)
                    Text(error)
                        .lineLimit(1)
                        .textSelection(.enabled)
                        .help(error)
                }
                .foregroundStyle(StatusMark.failed.color)
            }

            if let savedRowsNote {
                Label(savedRowsNote, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(savedRowsNote)
            }

            Spacer()

            if let rowInspectorOpen {
                Button { rowInspectorOpen.wrappedValue.toggle() } label: {
                    Image(systemName: "sidebar.right")
                }
                .buttonStyle(.plain)
                .foregroundStyle(rowInspectorOpen.wrappedValue ? Color.accentColor : Color.secondary)
                .help(L("Row Details"))
                .accessibilityLabel(L("Row Details"))
                .accessibilityValue(rowInspectorOpen.wrappedValue ? L("Shown") : L("Hidden"))
            }

            if let onUndoSave {
                Button(isPreparingUndo ? L("Reading the saved rows…") : L("Undo Last Save…"), action: onUndoSave)
                    .buttonStyle(.link)
                    .disabled(pendingCount > 0 || isApplying || isPreparingUndo)
                    .help(pendingCount > 0
                        ? L("Save or discard the pending changes first")
                        : L("Shows the SQL that puts the earlier values back. Nothing runs before you commit it."))
                    .startsWrite()
            }

            // 4. Compact Actions for Pending Changes (Discard / Review as icons)
            if pendingCount > 0 {
                HStack(spacing: 8) {
                    Text(Self.pendingText(count: pendingCount, progress: applyProgress))
                        .foregroundStyle(BerryTheme.accent)
                        .fontWeight(.medium)
                        .fixedSize()
                    if let note = Self.oneByOneNote(pendingCount: pendingCount, savesOneByOne: savesOneByOne) {
                        Text(note.label)
                            .foregroundStyle(.secondary)
                            .help(note.explanation)
                            .accessibilityHint(note.explanation)
                    }

                    // Discard Button (Icon)
                    if let onDiscard {
                        Button(action: onDiscard) {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.compact)
                        .disabled(isApplying)
                        .help(L("Discard pending changes"))
                        .accessibilityLabel(L("Discard pending changes"))
                    }

                    // Review Button (Icon)
                    if let onReview {
                        Button(action: onReview) {
                            if isApplying {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "checkmark")
                            }
                        }
                        .buttonStyle(.compactRun)
                        .disabled(isApplying)
                        .keyboardShortcut(reviewShortcut)
                        .help(L("Review Changes…"))
                        .accessibilityLabel(L("Review Changes…"))
                        .accessibilityHint(L("Shows the SQL before anything is saved."))
                    }
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }

    /// "Load 1000 more" once a result stopped at its row limit, a Stop
    /// button while those rows load, and the reason when they did not.
    @ViewBuilder
    private var loadMoreControl: some View {
        if buffer.isAppending {
            ProgressView().controlSize(.small)
            Button { buffer.cancel() } label: { Image(systemName: "stop.fill") }
                .buttonStyle(.plain)
                .help(L("Stop"))
                .accessibilityLabel(L("Stop"))
        } else if buffer.canLoadMore, let onLoadMore {
            Button(L("Load \(QueryService.defaultAutoLimit) more"), action: onLoadMore)
                .buttonStyle(.link)
                .disabled(!canLoadMore)
                .help(canLoadMore
                    ? L("The read stopped before the end. Continue from there.")
                    : L("Apply or discard the pending changes first"))
        }
        if let error = buffer.appendError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(StatusMark.failed.color)
                .lineLimit(1)
                .textSelection(.enabled)
                .help(error)
        }
    }

    /// "5 pending", or "3 of 5 saved" while they are saved one by one.
    static func pendingText(count: Int, progress: ApplyProgress?, bundle: Bundle = berryModuleBundle) -> String {
        guard let progress else { return String(localized: "\(count) pending", bundle: bundle) }
        return String(localized: "\(progress.saved) of \(progress.total) saved", bundle: bundle)
    }

    /// Shown beside the changes on a connection without transactions. One change
    /// is saved or not as a whole, so it needs no note.
    static func oneByOneNote(
        pendingCount: Int, savesOneByOne: Bool, bundle: Bundle = berryModuleBundle
    ) -> (label: String, explanation: String)? {
        guard savesOneByOne, pendingCount > 1 else { return nil }
        return (
            String(localized: "Saved one by one", bundle: bundle),
            String(
                localized: "These changes are not saved in one transaction. Each one is saved as it runs. If one fails, the ones before it stay saved and cannot be rolled back.",
                bundle: bundle
            )
        )
    }

    /// One decimal is enough: an eventually consistent read of up to 4 KB
    /// consumes half a unit
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/read-write-operations.html).
    static func format(readCapacity units: Double) -> String {
        L("\(units.formatted(.number.precision(.fractionLength(0...1)))) RCU")
    }

    static func format(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
        return seconds < 1 ? String(format: "%.0f ms", seconds * 1000)
                           : String(format: "%.2f s", seconds)
    }
}

extension ResultNotice {
    var text: String {
        switch self {
        case .partial(let reason?): L("Results are incomplete: \(reason)")
        case .partial(nil): L("Results are incomplete: part of the data did not answer.")
        case .limitOfServer(let count): L("The query has no LIMIT, so the server returned only the first \(count) rows.")
        case .maximumOfServer(let count): L("The server returns at most \(count) rows, whatever LIMIT says.")
        case .unreadable(let columns):
            L("The server cannot read these columns, so they are empty: \(columns.joined(separator: ", "))")
        case .warning(let text): text
        }
    }
}

/// What the tab says of a statement the user stopped, nil for any other.
@MainActor
func stopText(of buffer: ResultBuffer) -> String? {
    let showsRows = buffer.rowCount > 0 && buffer.cancellation != .notCarriedOut
    switch buffer.state {
    case .running where buffer.isStopping: return L("Stopping… Press Stop again to leave without waiting for the server.")
    case .complete where buffer.isStopping: return L("The statement was carried out before it could be stopped.")
    case .cancelled:
        let parts: [String?] = [
            stopNote(buffer.cancellation) ?? L("Stopped."),
            showsRows ? L("Kept \(buffer.rowCount) received rows.") : nil,
            buffer.hasUndoneTransaction ? L("The transaction that was open has ended, so its changes in tables that support transactions were undone.") : nil,
        ]
        return parts.compactMap(\.self).joined(separator: " ")
    default: return nil
    }
}

/// What a stop can have left behind, for the tab and the history. Nil where
/// nothing can have changed, and for a statement that was not stopped.
func stopNote(_ status: ExecutedStatement.Status, bundle: Bundle = berryModuleBundle) -> String? {
    switch status {
    case .success, .failed, .cancelled: nil
    case .notCarriedOut: String(localized: "Stopped. The statement was not carried out.", bundle: bundle)
    case .unconfirmed:
        String(localized: "Stopped. Check the data before running it again: the statement may have been carried out.", bundle: bundle)
    }
}
