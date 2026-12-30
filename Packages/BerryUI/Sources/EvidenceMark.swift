import SwiftUI

/// How sure a statement on screen is. Drawn in the colour of the text beside
/// it and next to words, since a shape alone does not explain itself. Without
/// words it opens a panel that has them.
enum EvidenceMark {
    /// Worked out in advance by the database, or concluded by the app: a
    /// hollow circle.
    case estimated
    /// Not looked at, for a reason the words beside it give: a dashed circle.
    case notChecked
    /// Taken from a run: a filled circle.
    case measured
    /// Confirmed by a person: a circle with a check mark.
    case confirmed

    var symbolName: String {
        switch self {
        case .estimated: "circle"
        case .notChecked: "circle.dashed"
        case .measured: "circle.fill"
        case .confirmed: "checkmark.circle"
        }
    }

    /// For VoiceOver, where the mark stands beside what it is about and
    /// without words of its own.
    var spoken: String {
        switch self {
        case .estimated: L("Estimated")
        case .notChecked: L("Not checked")
        case .measured: L("Measured")
        case .confirmed: L("Confirmed by a person")
        }
    }
}

struct EvidenceLabel: View {
    let mark: EvidenceMark
    let text: String
    /// `.firstTextBaseline` for a text of several lines.
    var alignment: VerticalAlignment = .center

    var body: some View {
        HStack(alignment: alignment, spacing: 5) {
            Image(systemName: mark.symbolName)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(databaseText: text)
        }
        .accessibilityElement(children: .combine)
    }
}
