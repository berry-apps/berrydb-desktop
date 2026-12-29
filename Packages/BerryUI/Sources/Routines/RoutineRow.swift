import BerryGraph
import SwiftUI

/// One routine: its name, and below it its kind, what it uses and what is not
/// known about it.
struct RoutineRow: View {
    let row: RoutineList.Row
    /// The view by which it uses the table that the list is about.
    var through: String?
    /// Nil where there is nothing to open.
    let open: (() -> Void)?

    var body: some View {
        RoutineRowButton(open: open) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                    Text(databaseText: row.name).font(BerryTheme.Typeface.mono(12)).lineLimit(1).truncationMode(.middle)
                        .help(RoutinesText.whyNoPage(row.id) ?? "")
                    if row.isDisabled { Text(L("(off)")).font(.caption).foregroundStyle(.secondary) }
                }
                EvidenceLabel(mark: row.mark, text: RoutinesText.details(row, through: through), alignment: .firstTextBaseline)
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityValue(row.mark.spoken)
                if !row.isReadInFull {
                    Label(row.unread.map { RoutineWords.reason($0) } ?? L("Not read in full"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                        .help(RoutinesText.reasons(row.gaps))
                        .accessibilityHint(RoutinesText.reasons(row.gaps))
                }
            }
        }
    }
}

/// A routine with the words of the search in its text.
struct RoutineHitRow: View {
    let hit: RoutineSearch.Hit
    let open: (() -> Void)?

    var body: some View {
        RoutineRowButton(open: open) {
            VStack(alignment: .leading, spacing: 2) {
                Text(databaseText: RoutinesText.name(of: hit.id)).font(BerryTheme.Typeface.mono(12)).lineLimit(1).truncationMode(.middle)
                Text(databaseText: hit.excerpt).font(BerryTheme.Typeface.mono(11)).foregroundStyle(.secondary).lineLimit(2)
                Text(RoutinesText.place(of: hit)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct RoutineRowButton<Content: View>: View {
    let open: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        if let open {
            Button(action: open) { room.contentShape(Rectangle()) }.buttonStyle(.plain).hoverHighlight()
        } else {
            room
        }
    }

    private var room: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, BerryTheme.Space.xs)
    }
}
