import BerryCore
import BerryDriverKit
import SwiftUI

/// The line of the editor a statement failed on, with the word its server
/// stopped at. The words are empty when the statement holds a password.
struct ErrorExcerpt: Equatable {
    let line: Int
    /// In characters as the user counts them, from 1. Nil when the server
    /// names no more than the line.
    let column: Int?
    let before: String
    let marked: String
    let after: String
    /// What the app added to the statement, when the server stopped there.
    let addition: String?

    /// Characters shown of a long line, on each side of the word.
    private static let reach = 60

    /// `text` is the editor's when `statement` was cut from it, and `sent`
    /// what the server got for it. Nil when the server names no place, or one
    /// that does not fit.
    init?(_ failure: QueryFailure, of statement: StatementSplitter.Statement, sent: String, in text: String, driver: DriverID?) {
        let whole = text as NSString
        guard let named = failure.fields?.place, statement.range.upperBound <= whole.length,
              whole.substring(with: statement.range) == statement.sql,
              let place = StatementPlace(named, in: sent, of: statement.sql, driver: driver)
        else { return nil }
        let lines = LineStartIndex(whole)
        let start = statement.range.location + place.range.location
        line = lines.line(at: start)
        let content = lines.range(ofLines: line...line)
        let before = whole.substring(with: NSRange(location: content.location, length: start - content.location))
        // A string without an end goes on to the end of the statement.
        let rest = whole.substring(with: NSRange(location: start, length: content.upperBound - start))
            .trimmingCharacters(in: .newlines) as NSString
        let isShown = SQLSecretRedactor.redact(statement.sql, driver: driver) == statement.sql
        let length = place.isLine ? 0 : min(place.range.length, rest.length)
        column = place.isLine ? nil : before.count + 1
        let end = before.count > Self.reach ? "…" + before.suffix(Self.reach) : String(before.drop(while: \.isWhitespace))
        self.before = isShown ? Self.shown(end) : ""
        marked = isShown ? Self.start(of: rest.substring(to: length)) : ""
        after = isShown ? Self.start(of: rest.substring(from: length)) : ""
        addition = place.addition
    }

    private static func start(of text: String) -> String {
        shown(text.count > reach ? text.prefix(reach) + "…" : text)
    }

    /// A tab is as wide as a space, so that the mark in a copy fits.
    private static func shown(_ text: String) -> String { text.replacingOccurrences(of: "\t", with: " ") }

    var place: String { column.map { L("Line \(line), column \($0)") } ?? L("Line \(line)") }

    var hasLine: Bool { !(marked.isEmpty && after.isEmpty) }

    var note: String? {
        addition.map { L("BerryDB added \($0) after this word. To send the statement as you wrote it, choose No limit.") }
    }

    /// As it is copied, the word marked below the line.
    var text: String {
        let marks = String(repeating: " ", count: before.count) + String(repeating: "^", count: marked.count)
        return [place, hasLine ? before + marked + after : nil, marked.isEmpty ? nil : marks, note]
            .compactMap(\.self).joined(separator: "\n")
    }
}

struct ErrorExcerptView: View {
    let excerpt: ErrorExcerpt

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(verbatim: excerpt.place)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(verbatim: [excerpt.place, excerpt.marked.isEmpty ? excerpt.after : excerpt.marked].filter { !$0.isEmpty }.joined(separator: ": ")))
            if excerpt.hasLine { Text(line).font(.system(.body, design: .monospaced)) }
            if let note = excerpt.note { Text(verbatim: note).font(.callout).foregroundStyle(.secondary) }
        }
    }

    private var line: AttributedString {
        var marked = AttributedString(excerpt.marked)
        marked.swiftUI.underlineStyle = Text.LineStyle(pattern: .solid, color: .red)
        marked.swiftUI.font = .system(.body, design: .monospaced).bold()
        return AttributedString(excerpt.before) + marked + AttributedString(excerpt.after)
    }
}
