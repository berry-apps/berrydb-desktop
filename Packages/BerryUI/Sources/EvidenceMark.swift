import SwiftUI

/// How sure a statement on screen is. Drawn in the colour of the text beside
/// it and always next to words, since a shape alone does not explain itself.
enum EvidenceMark {
    /// Worked out in advance by the database: a hollow circle.
    case estimated
    /// Not looked at, for a reason the words beside it give: a dashed circle.
    case notChecked
    /// Taken from a run: a filled circle.
    case measured

    var symbolName: String {
        switch self {
        case .estimated: "circle"
        case .notChecked: "circle.dashed"
        case .measured: "circle.fill"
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
            Text(verbatim: text)
        }
        .accessibilityElement(children: .combine)
    }
}
