import BerryCore
import BerryDriverKit
import Foundation

/// The failed statement in the text of the editor and the place the server
/// named in it, in UTF-16 units. It follows edits of other statements and is
/// gone after one that can have changed this one.
struct ErrorMark: Equatable {
    private(set) var statement: NSRange
    /// The word or the line the server named, or the whole statement when it
    /// named none.
    private(set) var place: NSRange
    /// Where the statement before ends and the one after starts. What is
    /// written in between can become a part of this one.
    private var previousEnd: Int?
    private var nextStart: Int?
    /// Shown at the place. Without the passwords of the statement.
    var message = ""

    /// Nil when `source` has no word to mark.
    init?(_ source: StatementSplitter.Statement, place: NSRange?, in text: String, driver: DriverID?) {
        // The comments above a statement belong to its text.
        guard let first = SQLLexer.lex(source.sql, driver: driver).statements.first?.tokens.first?.range.lowerBound,
              case let start = source.range.location + first.utf16Offset(in: source.sql), start < source.range.upperBound,
              source.range.upperBound <= text.utf16.count
        else { return nil }
        statement = NSRange(location: start, length: source.range.upperBound - start)
        self.place = place ?? statement
        // A selection runs without the statements around it. A text that
        // cannot be cut has none, so that every edit counts as one of this.
        let all = (try? StatementSplitter.split(text, driver: driver)) ?? []
        previousEnd = all.last { $0.range.upperBound <= start }?.range.upperBound
        nextStart = all.first { $0.range.location >= statement.upperBound }?.range.location
    }

    /// The mark in `new`, which was `old` before an edit.
    func moved(from old: String, to new: String) -> ErrorMark? {
        let (old, new) = (old as NSString, new as NSString)
        let start = Self.commonLength(old, new, limit: min(old.length, new.length), fromEnd: false)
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
        var mark = self
        let change = added.length - removed.length
        if isBefore {
            mark.statement.location += change
            mark.place.location += change
        }
        if isOfPrevious { mark.previousEnd? += change }
        if !isOfNext { mark.nextStart? += change }
        return mark
    }

    /// How many characters are the same from the start or from the end. In
    /// blocks, since this runs on every key while a statement is marked.
    private static func commonLength(_ one: NSString, _ other: NSString, limit: Int, fromEnd: Bool) -> Int {
        let size = 1 << 14
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: 2 * size) { buffer in
            guard let a = buffer.baseAddress else { return 0 }
            let b = a + size
            var common = 0
            while common < limit {
                let count = min(size, limit - common)
                func read(_ text: NSString, into units: UnsafeMutablePointer<unichar>) {
                    let location = fromEnd ? text.length - common - count : common
                    text.getCharacters(units, range: NSRange(location: location, length: count))
                }
                read(one, into: a)
                read(other, into: b)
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
