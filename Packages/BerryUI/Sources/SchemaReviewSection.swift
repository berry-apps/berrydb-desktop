import BerryCore
import SwiftUI

/// What a schema change touches and how large its tables are, below the
/// statements of the review.
struct SchemaReviewSection: View {
    let details: SchemaReviewDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if details.isLoading || details.isReadingRoutines {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(L("Checking what this touches…")).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if let reach = details.reach {
                group(L("What this touches")) {
                    lines(SchemaReviewText.notes(of: reach))
                    if let routines = reach.routines { lines(SchemaReviewText.notes(of: routines, on: details.driver)) }
                    SchemaNoteLine(note: SchemaReviewText.queries(in: reach))
                    ForEach((reach.queries ?? []).prefix(SchemaReviewText.listedQueries), id: \.self) { query in
                        Text(verbatim: Self.oneLine(query))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(Text(verbatim: String(query.prefix(2_000))))
                            .padding(.leading, 18)
                    }
                    if let count = reach.queries?.count, count > SchemaReviewText.listedQueries {
                        Text(verbatim: SchemaReviewText.more(count - SchemaReviewText.listedQueries))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 18)
                    }
                    if reach.routines != nil || !details.isReadingRoutines {
                        SchemaNoteLine(note: SchemaReviewText.others(besides: reach.routines))
                    }
                }
            }
            if let facts = details.facts {
                group(L("The tables now")) {
                    lines(SchemaReviewText.facts(
                        facts, of: details.tables, on: details.server, ddl: details.ddl, copiesTable: details.copiesTable
                    ))
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private func group(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func lines(_ notes: [SchemaNote]) -> some View {
        ForEach(notes, id: \.self) { note in
            SchemaNoteLine(note: note)
        }
    }

    private static func oneLine(_ query: String) -> String {
        query.prefix(500).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct SchemaNoteLine: View {
    let note: SchemaNote

    var body: some View {
        EvidenceLabel(mark: note.mark, text: note.text, alignment: .firstTextBaseline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The notes beside one statement. VoiceOver reads them with the statement,
/// so only what can be pressed is an element of its own.
struct SchemaStatementNotes: View {
    let notes: [SchemaNote]
    let open: (String) -> Void

    var body: some View {
        ForEach(notes, id: \.self) { note in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                SchemaNoteLine(note: note).accessibilityHidden(true)
                if let query = note.query {
                    Button(L("Open Query")) { open(query) }
                        .buttonStyle(.link)
                        .help(L("Opens a query in a tab that lists the rows in the way. It does not run by itself."))
                }
            }
            .font(.caption)
        }
    }
}
