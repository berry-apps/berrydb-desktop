import SwiftUI

/// How sure a statement on screen is. Drawn in the colour of the text beside
/// it and always next to words, since a shape alone does not explain itself.
enum EvidenceMark {
    /// Worked out in advance by the database: a hollow circle.
    case estimated
    /// Not looked at, for a reason the words beside it give: a dashed circle.
    case notChecked

    var symbolName: String {
        switch self {
        case .estimated: "circle"
        case .notChecked: "circle.dashed"
        }
    }
}

struct EvidenceLabel: View {
    let mark: EvidenceMark
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: mark.symbolName)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(verbatim: text)
        }
        .accessibilityElement(children: .combine)
    }
}
