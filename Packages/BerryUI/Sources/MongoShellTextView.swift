import AppKit
import BerryCore
import SwiftUI

/// The editor of the MongoDB, Qdrant and Elasticsearch tabs and of a document:
/// the SQL editor without line numbers, coloured by a lightweight lexical
/// highlighter for `db.collection.method(...)` scripts and JSON.
struct MongoShellTextView: View {
    @Binding var text: String
    /// See `SQLEditorTextView.documentID`.
    var documentID: UUID?
    let onCursorMove: (Int) -> Void
    /// Runs the whole script — a Mongo shell tab has no per-statement "current
    /// selection" concept, so ⌘R and ⇧⌘↩ both land here.
    let onRun: () -> Void
    /// Completion source: (script, utf16Cursor) → popup rows, already
    /// ranked by the caller.
    var completionItems: ((String, Int) -> [CompletionItem])?
    /// See `SQLEditorTextView.pendingFocus`.
    var pendingFocus = false
    var onDidFocus: (() -> Void)?
    /// See `SQLEditorTextView.pendingEdit`.
    var pendingEdit: Binding<PendingEdit?>?
    /// See `SQLEditorTextView.textBefore`.
    var textBefore: String?
    /// The place of an error is only marked with the line numbers.
    var showsLineNumbers = false
    var errorMark: ErrorMark?
    /// See `SQLEditorTextView.goToErrorRequestID`.
    var goToErrorRequestID = 0
    var isEditable = true

    var body: some View {
        SQLEditorTextView(
            text: $text, documentID: documentID, onCursorMove: onCursorMove,
            onRunCurrent: { _ in onRun() }, onRunAll: onRun, errorMark: errorMark, goToErrorRequestID: goToErrorRequestID,
            completionItems: completionItems, pendingFocus: pendingFocus, onDidFocus: onDidFocus, pendingEdit: pendingEdit,
            textBefore: textBefore, highlight: Self.highlight, showsLineNumbers: showsLineNumbers, isEditable: isEditable
        )
    }

    // MARK: Lexical highlighting

    private static let mongoMethodRegex: NSRegularExpression = {
        let names = (MongoShellBuiltins.methods.map(\.name) + ["db", "true", "false", "null", "new"]).joined(separator: "|")
        return try! NSRegularExpression(pattern: "\\b(" + names + ")\\b")
    }()
    private static let mongoOperatorRegex = try! NSRegularExpression(pattern: "\\$[A-Za-z]+")
    private static let mongoStringRegex = try! NSRegularExpression(
        pattern: #""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'"#
    )
    private static let mongoCommentRegex = try! NSRegularExpression(pattern: #"//[^\n]*|/\*(?:.|\n)*?\*/"#)
    private static let mongoNumberRegex = try! NSRegularExpression(pattern: "\\b-?\\d+(?:\\.\\d+)?\\b")

    /// Colouring runs on the main thread over the whole text: 8.4 s for
    /// a document of 4.5 million characters in a debug build. Past this
    /// length, about 0.4 s of that, the text stays plain.
    nonisolated static let highlightLimit = 200_000

    private static func highlight(_ storage: NSTextStorage) {
        guard storage.length <= highlightLimit else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        let text = storage.string as NSString

        storage.beginEditing()
        storage.removeAttribute(.foregroundColor, range: fullRange)
        storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: fullRange)

        func apply(_ regex: NSRegularExpression, _ color: NSColor) {
            regex.enumerateMatches(in: text as String, range: fullRange) { match, _, _ in
                if let range = match?.range {
                    storage.addAttribute(.foregroundColor, value: color, range: range)
                }
            }
        }
        apply(mongoNumberRegex, .systemPurple)
        apply(mongoMethodRegex, .systemBlue)
        apply(mongoOperatorRegex, .systemOrange)
        apply(mongoStringRegex, .systemRed)
        apply(mongoCommentRegex, .systemGreen)
        storage.endEditing()
    }
}
