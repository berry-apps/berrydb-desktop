import BerryCore
import BerryDriverKit
import SwiftUI

/// One item as DynamoDB JSON. It is read again when the sheet opens, so that
/// the text is the whole item as it is now.
struct DynamoDBItemSheet: View {
    @Bindable var editor: DynamoDBItemEditor
    let session: Session
    /// What was done to the item. The sheet closes with it.
    let onDone: (DynamoDBItemEditor.Change) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var asksToDiscard = false
    @State private var asksToReread = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.headline).accessibilityAddTraits(.isHeader)
                Text(L("Every value names its type: S string, N number, B binary, BOOL, NULL, L list, M map, and SS, NS, BS sets."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            Divider()
            Group {
                if editor.isReading {
                    ProgressView()
                } else {
                    MongoShellTextView(text: $editor.text, documentID: editor.id, onCursorMove: { _ in }, onRun: save)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 460, idealWidth: 640, minHeight: 360, idealHeight: 480)
        .task { if editor.isReading { await editor.reread(on: session) } }
        .task(id: editor.text) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await editor.measure()
        }
        .onDisappear { editor.cancel() }
        .interactiveDismissDisabled(editor.isDirty || editor.isBusy)
        .confirmationDialog(L("Discard the changes to this item?"), isPresented: $asksToDiscard) {
            Button(L("Discard"), role: .destructive) { dismiss() }
            Button(L("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(L("Reading the item again replaces what was typed."), isPresented: $asksToReread) {
            Button(L("Read Again"), role: .destructive) { reread() }
            Button(L("Cancel"), role: .cancel) {}
        }
    }

    private var title: String {
        editor.isNew ? L("New item in \(editor.keys.table)") : L("Item in \(editor.keys.table)")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem = editor.problem {
                Label { Text(verbatim: DynamoDBQueryText.problem(problem)).textSelection(.enabled) } icon: {
                    StatusSymbol(mark: .failed)
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let size = editor.size {
                Text(verbatim: DynamoDBQueryText.itemSize(size))
                    .font(.caption)
                    .foregroundStyle(size > DynamoDBItem.maximumBytes ? StatusMark.failed.color : .secondary)
            }
            WrappingBar(spacing: 8) {
                HStack(spacing: 8) {
                    if !editor.isNew {
                        Button(L("Delete Item…"), role: .destructive) { finish { await editor.delete(on: session) } }
                            .startsWrite()
                            .disabled(editor.isBusy || editor.isDirty || !editor.isWhole)
                        Button(L("Read Again")) { if editor.isDirty { asksToReread = true } else { reread() } }
                            .disabled(editor.isBusy)
                    }
                    if editor.isBusy { ProgressView().controlSize(.small) }
                }
                Button(L("Cancel")) { if editor.isDirty { asksToDiscard = true } else { dismiss() } }
                    .keyboardShortcut(.cancelAction)
                    // What a write that was sent came to is shown here.
                    .disabled(editor.isBusy && !editor.isReading)
                Button(editor.isNew ? L("Create") : L("Save"), action: save)
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .startsWrite()
                    .disabled(editor.isBusy || !editor.isDirty)
            }
        }
    }

    private func save() {
        guard editor.isDirty, !session.protection.isReadOnly else { return }
        finish { await editor.save(on: session) }
    }

    private func reread() { Task { await editor.reread(on: session) } }

    private func finish(_ work: @escaping @MainActor () async -> DynamoDBItemEditor.Change?) {
        Task {
            if let change = await work() { onDone(change) }
        }
    }
}
