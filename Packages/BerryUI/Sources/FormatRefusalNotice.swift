import BerryCore
import BerryDriverKit
import SwiftUI

/// Says above the editor why Format left the text as it was.
struct FormatRefusalNotice: View {
    let refusal: SQLFormatter.Refusal
    let driver: DriverID?
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: formatRefusalText(refusal, driver: driver))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L("Close"), action: onClose)
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

func formatRefusalText(_ refusal: SQLFormatter.Refusal, driver: DriverID?, bundle: Bundle = berryModuleBundle) -> String {
    switch refusal {
    case .unterminated:
        String(localized: "Not formatted: a string, a quoted name or a comment is not closed.", bundle: bundle)
    case .backslash:
        String(localized: "Not formatted: a backslash outside quotes belongs to a psql command or to COPY data, where line breaks matter. Remove it first.", bundle: bundle)
    case .meaningWouldChange where driver == nil:
        String(
            localized: "Not formatted: database engines read this text in different ways. Connect to a database first.", bundle: bundle
        )
    case .meaningWouldChange:
        String(localized: "Not formatted: the new layout could change what this text does, so it was left as it is.", bundle: bundle)
    }
}
