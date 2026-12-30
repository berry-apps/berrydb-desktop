import SwiftUI

/// Why something cannot be done or was not done, below what it is about.
struct ProblemLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label { Text(databaseText: text) } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.caption)
            // The system's orange is too light for text on white.
            .foregroundStyle(StatusMark.uncertain.color)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}
