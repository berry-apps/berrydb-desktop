import AppKit
import BerryDataSourceKit
import Foundation
import SwiftUI

/// Shows a whole document as text, and edits it when `onSave` is given. A
/// MongoDB document is Extended JSON, in which a date or an ObjectId differs
/// from a string; Qdrant and Elasticsearch store plain JSON.
struct DocumentCellViewerSheet: View {
    let title: String
    let document: BerryDocument
    let kind: DataSourceKind
    /// The tab the document belongs to, which counts the text as unsaved
    /// work.
    let collection: CollectionTabState
    let ask: UnsavedWork.Asker
    /// Writes the edited document, asking first where the protection policy
    /// says so. Nil when it was saved; otherwise what went wrong, which the
    /// sheet shows while it keeps the text.
    let onSave: ((BerryDocument) async -> String?)?

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var openedText: String
    @State private var problem: String?
    @State private var isSaving = false

    init(
        title: String, document: BerryDocument, kind: DataSourceKind, collection: CollectionTabState,
        ask: @escaping UnsavedWork.Asker = UnsavedWorkAlert.ask,
        onSave: ((BerryDocument) async -> String?)? = nil
    ) {
        self.title = title
        self.document = document
        self.kind = kind
        self.collection = collection
        self.ask = ask
        self.onSave = onSave
        let shown = Self.text(of: document, kind: kind)
        _text = State(initialValue: shown)
        _openedText = State(initialValue: shown)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
            }
            .padding(10)
            Divider()

            if onSave != nil {
                // Not a `TextEditor`: that one follows the system setting for
                // smart quotes, and curly quotes are not JSON.
                MongoShellTextView(text: $text, onCursorMove: { _ in }, onRun: {})
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
            }

            Divider()
            footer.padding(10)
        }
        .frame(width: 680, height: 480)
        .onChange(of: text) { collection.isEditingDocument = text != openedText }
        .onDisappear { collection.documentSheetClosed() }
    }

    private func close() {
        guard text != openedText else {
            dismiss()
            return
        }
        var work = UnsavedWork(step: .closingTabs, items: [.document(in: collection.ref.name)])
        if onSave != nil { work.save = { save() } }
        ask(work, NSApp?.keyWindow) { answer in
            switch answer {
            case .save: save()
            case .discard: dismiss()
            case .cancel: break
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline) {
                if onSave != nil, kind == .document {
                    Text(verbatim: Self.typeHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button(L("Close"), action: close)
                    .keyboardShortcut(.cancelAction)
                if onSave != nil {
                    Button(L("Save"), action: save)
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(isSaving)
                }
            }
        }
    }

    private static var typeHint: String {
        L("Date") + #": {"$date": "2026-01-31T09:30:00Z"}"# + "\n" + #"ObjectId: {"$oid": "56e1fc72e0c917e9c4714161"}"#
    }

    private func save() {
        guard let onSave else { return }
        do {
            let edited = try Self.parse(text, kind: kind, replacing: document)
            problem = nil
            isSaving = true
            Task {
                problem = await onSave(edited)
                isSaving = false
                if problem == nil { dismiss() }
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    static func text(of document: BerryDocument, kind: DataSourceKind) -> String {
        if kind == .document { return ExtendedJSON.text(document, indented: true) }
        let object = kind == .vector ? PointID.jsonObject(ofPoint: document) : document.jsonObject
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]
        ) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private struct InvalidJSON: LocalizedError {
        var errorDescription: String? { L("Invalid JSON") }
    }

    /// `opened` is the document the text was made from.
    static func parse(_ text: String, kind: DataSourceKind, replacing opened: BerryDocument) throws -> BerryDocument {
        if kind == .document { return try ExtendedJSON.parseTyped(text, replacing: opened) }
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { throw InvalidJSON() }
        guard let object = json as? [String: Any] else { throw ExtendedJSONError.notADocument }
        guard kind == .vector else { return BerryDocument(jsonObject: object) }
        guard let point = PointID.point(fromJSONObject: object) else { throw QdrantQueryError.unreadablePoint }
        return point
    }
}
