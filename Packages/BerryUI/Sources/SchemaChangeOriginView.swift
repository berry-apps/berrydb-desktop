import SwiftUI

/// Says where a change came from, with the statements that are named for it.
struct SchemaChangeOriginView: View {
    let part: SchemaChangeOrigins.Part
    let after: Date?
    let until: Date
    let show: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: symbol).font(.callout.weight(.medium))
                if let rows = part.rows {
                    Text(rows.map { row in
                        [SchemaChangeText.caption(of: row), SchemaChangeText.name(of: row)].compactMap { $0 }.joined(separator: ": ")
                    }.joined(separator: " · "))
                }
                if let explanation { Text(explanation) }
            }
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            ForEach(statements) { statement in
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(statement.sql).font(.caption.monospaced()).lineLimit(3).textSelection(.enabled)
                        Text(statement.at, format: .dateTime.year().month().day().hour().minute().second())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button(L("Show in History")) { show(statement.id) }.controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statements: [SchemaChangeOrigins.Statement] {
        switch part.origin {
        case .made(let statement): [statement]
        case .possibly(let statements): statements
        case .notFound, .unknown: []
        }
    }

    private var title: String {
        switch part.origin {
        case .made: L("Made here")
        case .possibly: L("Possibly made here")
        case .notFound: L("Not found in this connection’s history")
        case .unknown: L("Origin not known")
        }
    }

    private var symbol: String {
        switch part.origin {
        case .made: "checkmark.circle"
        case .possibly: "questionmark.circle"
        case .notFound, .unknown: "circle.dashed"
        }
    }

    private var explanation: String? {
        switch part.origin {
        case .made: nil
        case .possibly: L("These statements fit the change, but it is not certain that they made it.")
        case .notFound:
            [
                L("No statement that fits is known to have been saved."), period,
                L("What a function or a procedure did is not read from its call. Scripts run from a file, other connections and other apps are not in this history."),
            ].joined(separator: " ")
        case .unknown(.unsettled):
            L("A statement that fits was sent from here, but it is not known whether its change was carried out and saved.") + " " + period
        case .unknown(.incomplete): L("The query history does not hold everything that ran in this period.") + " " + period
        case .unknown(.inherited):
            L("A statement here changed another table in the same way. If this table inherits from it, it changed with it.") + " " + period
        case .unknown(.unread):
            L("What a statement did in this period cannot be read from its text, such as a call of a procedure or a block of code.")
                + " " + period
        }
    }

    private var period: String {
        func text(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .standard) }
        guard let after else { return L("The change happened before the reading of \(text(until)).") }
        return L("The change happened between the readings of \(text(after)) and \(text(until)).")
    }
}
