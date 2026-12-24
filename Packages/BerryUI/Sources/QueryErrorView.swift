import SwiftUI

/// Why a statement failed, in the words of the server or the app, first and
/// ready to be read or copied. Shared by every query tab and the plans.
struct QueryErrorView: View {
    let message: String
    /// What the message means here, above it.
    var title: String?
    /// Where in the run it happened, below it, each on one line.
    var notes: [String] = []

    /// A server can send back a statement of megabytes, which would take
    /// seconds to lay out.
    static let shownLimit = 65_536

    /// What is shown of `message`, and a line that says so when it is cut.
    static func shown(of message: String) -> (text: String, cut: String?) {
        guard message.utf8.count > shownLimit, case let count = message.count, count > shownLimit else { return (message, nil) }
        return (
            message.prefix(shownLimit) + "…",
            L("The first \(shownLimit) of \(count) characters are shown. Copying takes the whole message.")
        )
    }

    var body: some View {
        let shown = Self.shown(of: message)
        ScrollView {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .accessibilityLabel(L("Error"))
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    if let title { Text(verbatim: title).font(.headline) }
                    Text(verbatim: shown.text)
                    if let cut = shown.cut { Text(verbatim: cut).foregroundStyle(.secondary) }
                    ForEach(notes, id: \.self) {
                        Text(verbatim: $0).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                CopyButton(text: message, help: L("Copy error"), title: L("Copy"))
                    .accessibilityLabel(L("Copy error"))
            }
            .padding(BerryTheme.Space.md)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
