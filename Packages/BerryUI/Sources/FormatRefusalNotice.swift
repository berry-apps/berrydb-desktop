import BerryCore
import BerryDriverKit
import SwiftUI

/// What Format left as it was, and why.
struct FormatNotice: Equatable {
    let reason: SQLFormatter.Refusal
    /// The rest of the text was formatted.
    let othersFormatted: Bool
}

/// Says it above the editor.
struct FormatRefusalNotice: View {
    let notice: FormatNotice
    let driver: DriverID?
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L("Close"), action: onClose)
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var text: String {
        let reason = formatRefusalText(notice.reason, driver: driver)
        return notice.othersFormatted ? reason + " " + L("The other statements were formatted.") : reason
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
    case .routine:
        String(localized: "Not formatted: a routine or a trigger keeps the layout it is written in.", bundle: bundle)
    case .timeLimit:
        String(
            localized: "Not formatted: this took longer than 5 seconds, so the text was left as it is. Split it into smaller scripts.",
            bundle: bundle
        )
    }
}
