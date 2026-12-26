import BerryCore
import BerryDriverKit
import Foundation

/// The failed statement in the text of the editor and the place the server
/// named in it, in UTF-16 units. It follows edits of other statements and is
/// gone after one that can have changed this one.
struct ErrorMark: Equatable {
    private(set) var statement: NSRange
    /// The word or the line the server named, if it named one.
    private(set) var place: NSRange?
    /// Where the statement before ends, and the end of the `;` of this one
    /// or, without a `;`, where the next one starts. What is written in
    /// between can become a part of this one.
    private var previousEnd: Int?
    private var nextStart: Int?
    /// Without the passwords of the statement.
    var message = ""
    /// Where the message belongs.
    var target: NSRange { place ?? statement }

    /// `all` are the statements of `text`. Nil when `source` has no word to
    /// mark.
    init?(
        _ source: StatementSplitter.Statement, place: NSRange?, among all: [StatementSplitter.Statement], in text: String, driver: DriverID?
    ) {
        // The comments above a statement belong to its text, which need not
        // be all that was sent.
        let whole = text as NSString
        guard source.range.upperBound <= whole.length, case let written = whole.substring(with: source.range),
              let first = SQLLexer.lex(written, driver: driver).statements.first?.tokens.first?.range.lowerBound
        else { return nil }
        let start = source.range.location + first.utf16Offset(in: written)
        statement = NSRange(location: start, length: source.range.upperBound - start)
        self.place = place
        previousEnd = all.last { $0.range.upperBound <= start }?.range.upperBound
        let rest = NSRange(location: statement.upperBound, length: whole.length - statement.upperBound)
        let next = whole.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, range: rest)
        nextStart = next.length > 0 && whole.substring(with: next) == ";"
            ? next.upperBound : all.first { $0.range.location >= statement.upperBound }?.range.location
    }

    /// The word at `offset` in a text that has no statements, such as JSON.
    /// Nil when there is no text.
    init?(at offset: Int, in text: String, message: String) {
        let whole = text as NSString
        guard whole.length > 0 else { return nil }
        let start = min(max(offset, 0), whole.length - 1)
        let rest = NSRange(location: start, length: min(40, whole.length - start))
        let wordEnds = CharacterSet(charactersIn: ",:{}[]").union(.whitespacesAndNewlines)
        let end = whole.rangeOfCharacter(from: wordEnds, range: rest).location
        let length = end == NSNotFound ? rest.length : max(1, end - start)
        statement = NSRange(location: start, length: length)
        place = statement
        self.message = message
    }

    /// The mark in `new`, which was `old` before an edit.
    func moved(from old: String, to new: String) -> ErrorMark? {
        let (old, new) = (old as NSString, new as NSString)
        let change = new.length - old.length
        // Nearly every key is far from the statement and leaves it and what
        // is around it as they were, here or moved. Both can hold where the
        // same text is repeated, and then the edit has to be found.
        let own = NSRange(location: previousEnd ?? 0, length: (nextStart ?? old.length) - (previousEnd ?? 0))
        func isOwn(at location: Int) -> Bool {
            location >= 0 && location + own.length <= new.length
                && Self.commonLength(old, new, from: own.location, and: location, limit: own.length) == own.length
        }
        let stays = nextStart != nil && isOwn(at: own.location), moves = previousEnd != nil && isOwn(at: own.location + change)
        if stays != moves || stays && change == 0 { return stays ? self : shifted(by: change) }
        let start = Self.commonLength(old, new, limit: min(old.length, new.length))
        let end = Self.commonLength(old, new, limit: min(old.length, new.length) - start, fromEnd: true)
        let removed = NSRange(location: start, length: old.length - end - start)
        let added = NSRange(location: start, length: new.length - end - start)
        guard removed.length + added.length > 0 else { return self }
        func isBlank(_ range: NSRange, of text: NSString) -> Bool {
            text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, range: range).location == NSNotFound
        }
        // Spaces change neither statement as long as they stand between two.
        let isBefore = removed.upperBound <= statement.location, isAfter = start >= statement.upperBound
        let isOfPrevious = previousEnd.map { removed.upperBound <= $0 } ?? false
        let isOfNext = nextStart.map { start >= $0 } ?? false
        guard isOfPrevious || isOfNext || (isBefore || isAfter) && isBlank(removed, of: old) && isBlank(added, of: new)
        else { return nil }
        if isOfNext { return self }
        var mark = isBefore ? shifted(by: change) : self
        if !isOfPrevious { mark.previousEnd = previousEnd }
        mark.nextStart = nextStart.map { $0 + change }
        return mark
    }

    private func shifted(by change: Int) -> ErrorMark {
        var mark = self
        mark.statement.location += change
        mark.place?.location += change
        mark.previousEnd? += change
        mark.nextStart? += change
        return mark
    }

    /// How many characters are the same, from a place in each text on or from
    /// the end back. In blocks, since this runs on every key while a
    /// statement is marked.
    private static func commonLength(
        _ one: NSString, _ other: NSString, from first: Int = 0, and second: Int = 0, limit: Int, fromEnd: Bool = false
    ) -> Int {
        let size = 1 << 14
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: 2 * size) { buffer in
            guard let a = buffer.baseAddress else { return 0 }
            let b = a + size
            var common = 0
            while common < limit {
                let count = min(size, limit - common)
                func read(_ text: NSString, from start: Int, into units: UnsafeMutablePointer<unichar>) {
                    let location = fromEnd ? text.length - common - count : start + common
                    text.getCharacters(units, range: NSRange(location: location, length: count))
                }
                read(one, from: first, into: a)
                read(other, from: second, into: b)
                if memcmp(a, b, count * MemoryLayout<unichar>.stride) != 0 {
                    let offsets = 0..<count
                    let different = fromEnd ? offsets.last { a[$0] != b[$0] } : offsets.first { a[$0] != b[$0] }
                    return common + (different.map { fromEnd ? count - 1 - $0 : $0 } ?? count)
                }
                common += count
            }
            return common
        }
    }
}
