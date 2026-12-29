import AppKit
import Observation
import SwiftUI

/// A line under the bar of a tab for what is out of the ordinary, with what
/// can be done about it. Several of them stand one below the other.
public struct TabNotice<Buttons: View>: View {
    private let text: String
    private let symbol: String
    private let color: Color
    private let buttons: Buttons

    public init(
        _ text: String, symbol: String = "info.circle", color: Color = .secondary, @ViewBuilder buttons: () -> Buttons
    ) {
        self.text = text
        self.symbol = symbol
        self.color = color
        self.buttons = buttons()
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: BerryTheme.Space.sm) {
                Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
                Text(databaseText: text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: BerryTheme.Space.sm)
                buttons
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, BerryTheme.Space.md)
            // Low, since a pane with several of them can be low as well.
            .padding(.vertical, BerryTheme.Space.xs)
            .background(.bar)
            Divider()
        }
        .accessibilityElement(children: .contain)
    }
}

/// What was just done, said below a tab for a time. A failure stays longer.
@MainActor
@Observable
final class PassingMessage {
    private(set) var text: String?
    @ObservationIgnored private var ending: Task<Void, Never>?

    func say(_ text: String, isFailure: Bool = false) {
        self.text = text
        NSAccessibility.announce(text)
        ending?.cancel()
        let duration = isFailure ? DiagramTabState.errorDuration : DiagramTabState.messageDuration
        ending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: duration.nanoseconds)
            if !Task.isCancelled { self?.text = nil }
        }
    }

    func clear() {
        ending?.cancel()
        text = nil
    }
}

/// When something was read.
enum ReadTime {
    /// With the day unless that is today.
    static func text(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let isToday = calendar.isDate(date, inSameDayAs: now)
        return date.formatted(Date.FormatStyle(
            date: isToday ? .omitted : .abbreviated, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone
        ))
    }

    /// With the day also when that is today, for a sentence that says "on".
    static func withDay(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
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

/// In place of the content of a tab while a reading runs that a person began.
struct StoppableProgress: View {
    let text: String
    /// Nil when it is not known how much is left.
    let done: Int?
    let total: Int
    let stop: () -> Void

    var body: some View {
        VStack(spacing: BerryTheme.Space.md) {
            Group {
                if let done { ProgressView(value: Double(min(done, total)), total: Double(max(total, 1))) } else { ProgressView() }
            }
            .progressViewStyle(.linear)
            .accessibilityLabel(text)
            Text(verbatim: text).monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
            Button(L("Stop"), action: stop)
        }
        .frame(maxWidth: 360)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
