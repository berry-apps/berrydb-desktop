import SwiftUI

/// Why a statement failed, in the words of the server or the app, first and
/// ready to be read or copied. Shared by every query tab and the plans.
struct QueryErrorView: View {
    let message: String
    /// What the message means here, above it.
    var title: String?
    /// Where in the run it happened, below it.
    var note: String?

    /// A server can send back a statement of megabytes, which would take
    /// seconds to lay out.
    static let shownLimit = 65_536

    var body: some View {
        let isCut = message.utf8.count > Self.shownLimit && message.count > Self.shownLimit
        ScrollView {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .accessibilityLabel(L("Error"))
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    if let title { Text(verbatim: title).font(.headline) }
                    Text(verbatim: isCut ? message.prefix(Self.shownLimit) + "…" : message)
                    if isCut {
                        Text(L("Only the first \(Self.shownLimit) characters are shown. Copying takes the whole message."))
                            .foregroundStyle(.secondary)
                    }
                    if let note {
                        Text(verbatim: note).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                CopyButton(text: message, help: L("Copy error"))
                    .accessibilityLabel(L("Copy error"))
            }
            .padding(BerryTheme.Space.md)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
