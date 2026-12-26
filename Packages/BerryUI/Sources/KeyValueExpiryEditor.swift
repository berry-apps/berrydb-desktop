import BerryKeyValueKit
import SwiftUI

/// The time a key has left, counting down, and the way to change it.
struct KeyValueExpiryButton: View {
    let model: KeyValueDetailModel
    let canWrite: Bool

    @State private var isEditing = false

    var body: some View {
        Group {
            if canWrite {
                Button { isEditing = true } label: { label }
                    .buttonStyle(.compact)
                    .help(L("Change when the key expires"))
                    .startsWrite()
                    .popover(isPresented: $isEditing, arrowEdge: .bottom) {
                        KeyValueExpiryEditor(model: model) { isEditing = false }
                    }
            } else {
                label
            }
        }
        .font(.caption)
        .fixedSize()
        .task(id: model.expiresAt) { await waitForTheEnd() }
    }

    @ViewBuilder
    private var label: some View {
        if let end = model.expiresAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Label(Self.text(until: end, from: context.date), systemImage: "clock").monospacedDigit()
            }
        } else {
            Label(L("No expiry"), systemImage: "clock")
        }
    }

    static func text(until end: Date, from now: Date) -> String {
        let left = Duration.seconds(max(end.timeIntervalSince(now), 0).rounded(.up))
        let shown = left.formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow))
        return L("Expires in \(shown)")
    }

    private func waitForTheEnd() async {
        guard let end = model.expiresAt else { return }
        while end > .now {
            // The clock of the computer can be set meanwhile.
            guard (try? await Task.sleep(for: .seconds(min(end.timeIntervalSinceNow, 60)))) != nil else { return }
        }
        await model.timeIsUp()
    }
}

struct KeyValueExpiryEditor: View {
    enum Choice: Hashable { case after, at, never }

    let model: KeyValueDetailModel
    let onClose: () -> Void

    @State private var choice = Choice.after
    @State private var seconds = ""
    @State private var moment = Date.now.addingTimeInterval(3600)

    /// Nil when the time is over already: the server would delete the key.
    nonisolated static func change(
        _ choice: Choice, key: KeyValueBytes, seconds: String, moment: Date, now: Date = .now
    ) -> KeyValueChangeSet? {
        switch choice {
        case .after:
            guard let time = NewKeyValueSheet.seconds(seconds), time >= 1 else { return nil }
            return .expire(key: key, ttl: time)
        case .at:
            guard moment.timeIntervalSince(now) >= 1 else { return nil }
            return .expireAt(key: key, date: moment)
        case .never:
            return .persist(key: key)
        }
    }

    var body: some View {
        let change = Self.change(choice, key: model.key, seconds: seconds, moment: moment)
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Picker(L("Expires"), selection: $choice) {
                Text(L("After")).tag(Choice.after)
                Text(L("At")).tag(Choice.at)
                Text(L("Never")).tag(Choice.never)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch choice {
            case .after:
                HStack {
                    TextField(L("Seconds"), text: $seconds).textFieldStyle(.roundedBorder).frame(width: 120)
                    Text(L("seconds")).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            case .at:
                DatePicker(L("At"), selection: $moment).labelsHidden()
            case .never:
                Text(L("The key stays until it is deleted.")).foregroundStyle(.secondary)
            }
            if let change {
                KeyValueCommandText(change: change)
            } else {
                Text(L("Enter a time to come. At a time that is over, the server deletes the key."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(L("Cancel"), action: onClose).keyboardShortcut(.cancelAction)
                KeyValueWriteButton(L("Set")) {
                    guard let change else { return }
                    if await model.changeExpiry(change) { onClose() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(change == nil || model.isBusy)
            }
        }
        .padding(BerryTheme.Space.lg)
        .frame(width: 320)
        .onAppear {
            if let end = model.expiresAt {
                seconds = String(Int(max(end.timeIntervalSinceNow, 1).rounded(.up)))
                moment = end
            } else {
                seconds = "3600"
            }
        }
    }
}

/// The command a write is made of, shown before it runs.
struct KeyValueCommandText: View {
    let change: KeyValueChangeSet

    var body: some View {
        Text(verbatim: KeyValueCommandPreview.render(change))
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
