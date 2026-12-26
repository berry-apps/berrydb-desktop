import BerryCore
import BerryDriverKit
import SwiftUI

/// The line of the editor a statement failed on, with the word its server
/// stopped at. The words are empty when the statement or the line holds a
/// password.
struct ErrorExcerpt: Equatable {
    let line: Int
    /// In characters as the user counts them, from 1. Nil when the server
    /// names no more than the line.
    let column: Int?
    /// The word in UTF-16 units of the text, or the part of the statement on
    /// the line. Neither goes on to the next line.
    let range: NSRange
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
        // The line can have a part of another statement.
        let isShown = !SQLSecretRedactor.showsPassword(in: content, of: text, driver: driver)
        let length = place.isLine ? 0 : min(place.range.length, rest.length)
        column = place.isLine ? nil : before.count + 1
        let onLine = NSIntersectionRange(statement.range, NSRange(location: start, length: rest.length))
        let end = whole.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards, range: onLine).upperBound
        range = NSRange(location: start, length: place.isLine ? end - start : length)
        let head = before.count > Self.reach ? "…" + before.suffix(Self.reach) : String(before.drop(while: \.isWhitespace))
        self.before = isShown ? Self.shown(head) : ""
        marked = isShown ? Self.start(of: rest.substring(to: length)) : ""
        after = isShown ? Self.start(of: rest.substring(from: length)) : ""
        addition = place.addition
    }

    private static func start(of text: String) -> String {
        shown(text.count > reach ? text.prefix(reach) + "…" : text)
    }

    /// A tab is as wide as a space, so that the mark in a copy fits.
    private static func shown(_ text: String) -> String { text.replacingOccurrences(of: "\t", with: " ") }

    /// As the editor writes its numbers, without a mark between thousands.
    var place: String { column.map { L("Line \(String(line)), column \(String($0))") } ?? L("Line \(String(line))") }

    var hasLine: Bool { !(marked.isEmpty && after.isEmpty) }

    var note: String? {
        addition.map { L("The server stopped after this word, so something may be missing here. BerryDB added \($0) at the end; choose No limit to send only what you wrote.") }
    }

    /// As it is copied, the word marked below the line.
    var text: String {
        let marks = String(repeating: " ", count: before.count) + String(repeating: "^", count: marked.count)
        return [hasLine ? before + marked + after : nil, marked.isEmpty ? nil : marks, place, note]
            .compactMap(\.self).joined(separator: "\n")
    }
}

struct ErrorExcerptView: View {
    let excerpt: ErrorExcerpt
    /// Moves the caret there. Nil when the place is no longer in the text.
    var goToPlace: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            // First, since the smallest pane has room for little more.
            if excerpt.hasLine { Text(line).font(.system(.body, design: .monospaced)) }
            place
                .accessibilityLabel(Text(verbatim: [excerpt.place, excerpt.marked.isEmpty ? excerpt.after : excerpt.marked].filter { !$0.isEmpty }.joined(separator: ": ")))
            if let note = excerpt.note { Text(verbatim: note).font(.callout).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private var place: some View {
        if let goToPlace {
            Button(excerpt.place, action: goToPlace).buttonStyle(.link).help(L("Move the cursor there"))
        } else {
            Text(verbatim: excerpt.place).foregroundStyle(.secondary)
        }
    }

    private var line: AttributedString {
        var marked = AttributedString(excerpt.marked)
        marked.swiftUI.underlineStyle = Text.LineStyle(pattern: .solid, color: .red)
        marked.swiftUI.font = .system(.body, design: .monospaced).bold()
        return AttributedString(excerpt.before) + marked + AttributedString(excerpt.after)
    }
}
