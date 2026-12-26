import AppKit
import BerryCore
import BerryDataSourceKit
import SwiftUI

/// A whole document, to look at or to edit: its fields, or its text. The text
/// of a MongoDB document is Extended JSON, in which a date or an ObjectId
/// differs from a string; Qdrant and Elasticsearch store plain JSON. What was
/// changed is reviewed in the same sheet before it is sent.
struct DocumentCellViewerSheet: View {
    @Bindable var editor: DocumentEditor
    let session: DataSourceSession?
    let canWrite: Bool
    var ask: UnsavedWork.Asker = UnsavedWorkAlert.ask
    let write: DocumentEditor.Write

    @Environment(\.dismiss) private var dismiss
    @Environment(\.isReadOnlyConnection) private var isReadOnly
    @State private var asksToDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            page.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(12)
        }
        .frame(width: 720, height: 520)
        .interactiveDismissDisabled(editor.isSaving || editor.hasChanges)
        .onChange(of: editor.hasChanges) { _, hasChanges in editor.collection.isEditingDocument = hasChanges }
        .onChange(of: editor.isFinished) { _, isFinished in if isFinished { dismiss() } }
        .onChange(of: canWrite) { _, canWrite in editor.canWrite = canWrite }
        .onChange(of: problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .onDisappear { editor.collection.documentSheetClosed() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: title).font(.headline).lineLimit(1)
            if let label = session?.protection.label { EnvironmentBadge(label: label) }
            Spacer()
            if isEditing {
                Picker(L("Show as"), selection: mode) {
                    Text(L("Fields")).tag(DocumentEditor.Mode.fields)
                    Text(L("Text")).tag(DocumentEditor.Mode.text)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(editor.openValue != nil)
            }
        }
        .padding(12)
    }

    private var title: String {
        if editor.isDeleted || editor.conflict != nil { return editor.collection.ref.name }
        if editor.review != nil { return L("Review Changes") }
        return editor.isNew ? L("Insert Document") : editor.collection.ref.name
    }

    private var mode: Binding<DocumentEditor.Mode> {
        Binding { editor.mode } set: { editor.show($0) }
    }

    /// Whether the document is shown, and not what became of a save.
    private var isEditing: Bool { !editor.isDeleted && editor.conflict == nil && editor.review == nil }

    // MARK: Page

    @ViewBuilder
    private var page: some View {
        if editor.isDeleted {
            deleted
        } else if let conflict = editor.conflict {
            DocumentConflictView(conflict: conflict)
        } else if let review = editor.review {
            DocumentReviewView(review: review)
        } else if editor.mode == .fields {
            DocumentFieldTree(editor: editor)
        } else {
            // Not a `TextEditor`: that one follows the system setting for
            // smart quotes, and curly quotes are not JSON.
            MongoShellTextView(
                text: $editor.text, onCursorMove: { _ in }, onRun: {}, showsLineNumbers: true,
                errorMark: editor.textProblem?.mark, goToErrorRequestID: editor.refusals, isEditable: editor.canWrite
            )
            .id(editor.canWrite)
        }
    }

    private var deleted: some View {
        ContentUnavailableView {
            Label(L("This document was deleted"), systemImage: "trash")
        } description: {
            Text(L("Someone deleted it after you opened it, so nothing was saved, and it was not created again. Copy your version if you still need it."))
        } actions: {
            Button(L("Copy as Text")) { copy(Self.text(of: editor.document, kind: editor.kind)) }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Footer

    /// Why the last step was not made.
    private var problem: String? {
        editor.message ?? (isEditing && editor.mode == .text ? editor.textProblem?.message : nil)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let review = editor.review, let session, isReviewing {
                WriteQuestionView(
                    level: review.level, protection: session.protection, sessionID: session.id, isRunning: editor.isSaving,
                    typedName: $editor.typedName, linksToSettings: false
                )
            }
            if let problem {
                Label { Text(verbatim: problem) } icon: { StatusSymbol(mark: .failed) }
                    .font(.callout)
                    .textSelection(.enabled)
                    .lineLimit(4)
                    .help(Text(verbatim: problem))
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let note {
                    Text(verbatim: note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                buttons
            }
        }
    }

    private var isReviewing: Bool { editor.review != nil && editor.conflict == nil && !editor.isDeleted }

    /// What the page needs to have said.
    private var note: String? {
        if editor.conflict != nil {
            return editor.conflict?.merged == nil
                ? L("Your changes do not fit into the new version, because a field or an item you changed is no longer there as it was.") : nil
        }
        guard isEditing else { return nil }
        if isReadOnly { return ReadOnlyText.reason }
        if editor.mode == .text { return editor.canWrite && editor.kind == .document ? Self.typeHint : nil }
        return editor.lockOfSelection
    }

    private static var typeHint: String {
        L("Date") + #": {"$date": "2026-01-31T09:30:00Z"}"# + "\n" + #"ObjectId: {"$oid": "56e1fc72e0c917e9c4714161"}"#
    }

    @ViewBuilder
    private var buttons: some View {
        if editor.isDeleted {
            Button(L("Close"), action: close).keyboardShortcut(.cancelAction)
        } else if let conflict = editor.conflict {
            Button(L("Keep Editing")) { editor.keepEditing() }
                .keyboardShortcut(.cancelAction)
                .accessibilityHint(L("Your changes stay, and nothing is saved."))
            // Nothing brings them back: the undo history belongs to the
            // version that was opened.
            Button(L("Discard My Changes…")) { asksToDiscard = true }
                .accessibilityHint(L("Shows the document as it is on the server."))
                .confirmationDialog(L("Discard your changes to this document?"), isPresented: $asksToDiscard) {
                    Button(L("Discard"), role: .destructive) { editor.takeTheirs() }
                    Button(L("Cancel"), role: .cancel) {}
                }
            Button(L("Apply My Changes…")) { editor.applyToTheirs(on: session) }
                .buttonStyle(.borderedProminent)
                .disabled(conflict.merged == nil || !canWrite)
                .accessibilityHint(L("Makes your changes to the version on the server and shows them for review."))
        } else if editor.review != nil {
            Button(L("Back")) { editor.endReview() }
                .keyboardShortcut(.cancelAction)
                .disabled(editor.isSaving)
                .accessibilityHint(L("Runs nothing and keeps the changes."))
            saveButton
        } else if editor.openValue == nil {
            // A value that is open below the tree has buttons of its own.
            Button(L("Close"), action: close).keyboardShortcut(.cancelAction)
            if canWrite {
                Button(L("Review…")) { editor.startReview(on: session) }
                    .keyboardShortcut(ShortcutStore.shared.keyboardShortcut(for: .saveSQL))
                    .buttonStyle(.borderedProminent)
                    .disabled(!editor.hasChanges && !editor.isNew)
                    .help(Text(verbatim: L("Review…") + "  " + ShortcutStore.shared.shortcut(for: .saveSQL).display))
                    .accessibilityHint(L("Shows what will be saved, before anything is sent."))
            }
        }
    }

    private var saveButton: some View {
        Button {
            Task { await editor.save(on: session, write: write) }
        } label: {
            if editor.isSaving { ProgressView().controlSize(.small) } else { Text(L("Save")) }
        }
        .keyboardShortcut(ShortcutStore.shared.keyboardShortcut(for: .saveSQL))
        .buttonStyle(.borderedProminent)
        .disabled(!editor.canSave)
        .help(Text(verbatim: L("Save") + "  " + ShortcutStore.shared.shortcut(for: .saveSQL).display))
        .accessibilityLabel(L("Save"))
    }

    private func close() {
        guard editor.hasChanges else {
            dismiss()
            return
        }
        var work = UnsavedWork(step: .closingTabs, items: [.document(in: editor.collection.ref.name)])
        if canWrite, !editor.isDeleted { work.save = { editor.startReview(on: session) } }
        ask(work, NSApp?.keyWindow) { answer in
            switch answer {
            case .save: editor.startReview(on: session)
            case .discard: dismiss()
            case .cancel: break
            }
        }
    }

    // MARK: Text

    static func text(of document: BerryDocument, kind: DataSourceKind) -> String {
        guard kind == .vector else { return text(ofValue: document, kind: kind) }
        return json(PointID.jsonObject(ofPoint: document))
    }

    /// A value inside of a document. A field `id` of a payload is not the id
    /// of a point and stays what it is.
    static func text(ofValue value: BerryDocument, kind: DataSourceKind) -> String {
        kind == .document ? ExtendedJSON.text(value, indented: true) : json(value.jsonObject)
    }

    private static func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]
        ) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// `opened` is the document the text was made from.
    static func parse(_ text: String, kind: DataSourceKind, replacing opened: BerryDocument) throws -> BerryDocument {
        if kind == .document { return try ExtendedJSON.parseTyped(text, replacing: opened) }
        let document = try ExtendedJSON.read(text, as: .plainJSON)
        guard case .object(let fields) = document else { throw ExtendedJSONError.notADocument }
        // A point does not need an id before it is saved.
        guard kind == .vector, document["id"] != nil else { return document }
        // The number of an id can be too large to be read exactly above.
        let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        guard let id = object?["id"].flatMap({ PointID(jsonObject: $0) }) else { throw QdrantQueryError.unreadablePoint }
        return .object(fields.map { name, value in (name, name == "id" ? id.document : value) })
    }
}
