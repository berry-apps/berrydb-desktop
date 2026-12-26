import SwiftUI

/// A line under the bar of a tab for what is out of the ordinary, with what
/// can be done about it.
struct TabNotice<Buttons: View>: View {
    private let text: String
    private let isWarning: Bool
    private let buttons: Buttons

    init(_ text: String, isWarning: Bool = false, @ViewBuilder buttons: () -> Buttons) {
        self.text = text
        self.isWarning = isWarning
        self.buttons = buttons()
    }

    var body: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(isWarning ? .orange : .secondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: BerryTheme.Space.sm)
            buttons
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// When something was read, with the day unless that is today.
enum ReadTime {
    static func text(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let isToday = calendar.isDate(date, inSameDayAs: now)
        return date.formatted(Date.FormatStyle(
            date: isToday ? .omitted : .abbreviated, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone
        ))
    }
}

/// Shown from half a second on, so that what comes at once does not flash a
/// message first.
struct LateProgress: View {
    let text: String
    @State private var isLate = false

    var body: some View {
        VStack(spacing: BerryTheme.Space.md) {
            if isLate {
                ProgressView().controlSize(.small)
                Text(verbatim: text).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled { isLate = true }
        }
    }
}
