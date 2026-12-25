import SwiftUI

/// Save for Replay, for a run and for a plan. Asks for a short note first and
/// then shows whether something was stored.
struct ReplaySaveButton: View {
    let help: String
    var isSaving = false
    /// Nil when an earlier save is still under way.
    let save: @MainActor (_ note: String?) async -> ReplaySaveOutcome?
    @State private var asksForNote = false
    @State private var note = ""
    @State private var feedback: ReplaySaveFeedback?
    /// Brief check mark after a save, as `CopyButton` confirms a copy.
    @State private var justSaved = false

    nonisolated static let longestNote = 200

    var body: some View {
        if let message = feedback?.message {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 280, alignment: .trailing)
                .help(message)
        }
        Button { asksForNote = true } label: {
            // The save waits for a plan, up to `ReplayPlanCapture.bound`.
            if isSaving {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: justSaved ? "checkmark" : "clock.badge.checkmark")
            }
        }
        .buttonStyle(.iconAction)
        .disabled(isSaving)
        .help(feedback?.help ?? help)
        .accessibilityLabel(L("Save for Replay"))
        .popover(isPresented: $asksForNote, arrowEdge: .bottom) {
            ReplayNoteForm(note: $note) {
                asksForNote = false
                Task { await store() }
            }
        }
    }

    private func store() async {
        guard let outcome = await save(Self.kept(note)) else { return }
        let latest = ReplaySaveFeedback(outcome)
        feedback = latest
        justSaved = latest.showsCheckmark
        guard justSaved else { return }
        note = ""
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        justSaved = false
    }

    /// Nil for a note without words.
    nonisolated static func kept(_ note: String) -> String? {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(longestNote))
    }
}

struct ReplayNoteForm: View {
    @Binding var note: String
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(L("Save for Replay")).font(.headline)
            Text(L("Keeps the plan and the time on this Mac, to compare them later."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField(L("Note, such as “before the index”"), text: $note).textFieldStyle(.roundedBorder).onSubmit(onSave)
            HStack {
                Spacer()
                Button(L("Save"), action: onSave).keyboardShortcut(.defaultAction)
            }
        }
        .padding(BerryTheme.Space.md)
        .frame(width: 300)
    }
}
