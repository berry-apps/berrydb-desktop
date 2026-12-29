import SwiftUI

/// The column, the table its rows are found in and the columns to see of it.
struct ReferenceHeader: View {
    let column: String
    let references: ReferenceList

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: "\(column) → \(references.tableName)").font(.headline).lineLimit(1).truncationMode(.middle)
                .accessibilityLabel(L("\(column), refers to \(references.tableName)"))
            Spacer(minLength: 8)
            if let columns = references.table?.columns, !columns.isEmpty {
                Menu(L("Columns")) {
                    ForEach(columns, id: \.self) { name in
                        Toggle(isOn: isShown(name)) { Text(verbatim: name) }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(L("Choose the columns to see and to search beside the key"))
            }
        }
    }

    private func isShown(_ column: String) -> Binding<Bool> {
        Binding { references.shown.contains(column) } set: { references.setShown(column, $0) }
    }
}

/// How the search goes and what the list leaves out.
struct ReferenceFooter: View {
    let references: ReferenceList
    let hasMatches: Bool
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if references.isSearching {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(references.isWaitingForTurn ? L("Waits for another reading on the same server.") : L("Searching…"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Stop"), action: stop).controlSize(.small)
                }
            } else if let problem = references.problem {
                line(problem)
            } else if references.page.hasMore {
                line(L("There are more rows. Type a key or a part of a name to find them."))
            } else if !hasMatches || references.page.rows.isEmpty {
                line(L("No matches"))
            }
            if let note = references.note { line(note) }
        }
        .font(.callout)
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
