import Foundation

/// Where each line of a text starts, in UTF-16 units. A line is a paragraph
/// of Foundation, which is also what TextKit lays out as one fragment, so a
/// line that wraps counts once.
///
/// The starts are split at the last edit: those before it are counted from
/// the start of the text, those after it from the end. Typing changes neither
/// part, so a key costs the same in a short and in a long text. An edit
/// elsewhere first moves the starts between the two places.
struct LineStartIndex {
    /// From the start of the text, ascending. The first is always 0.
    private var before = [0]
    /// From the end of the text, ascending, so the last is the nearest to `before`.
    private var after: [Int] = []
    private var length = 0

    init(_ text: NSString = "") {
        textChanged(in: NSRange(location: 0, length: text.length), changeInLength: text.length, of: text)
    }

    var lineCount: Int { before.count + after.count }

    /// The number of the line that holds `location`, counted from 1.
    func line(at location: Int) -> Int {
        if let next = after.last, length - next <= location {
            // The starts at or before `location` are those with at least
            // this distance from the end.
            let distance = length - location
            return lineCount - after.partitioningIndex { $0 >= distance }
        }
        return before.partitioningIndex { $0 > location }
    }

    /// `line` is counted from 1 and must exist.
    func start(ofLine line: Int) -> Int {
        line <= before.count ? before[line - 1] : length - after[lineCount - line]
    }

    /// The text of `lines` with the line break of the last one.
    func range(ofLines lines: ClosedRange<Int>) -> NSRange {
        let start = start(ofLine: min(lines.lowerBound, lineCount))
        let end = lines.upperBound < lineCount ? self.start(ofLine: lines.upperBound + 1) : length
        return NSRange(location: start, length: end - start)
    }

    /// Takes over an edit as `NSTextStorage` reports it: `edited` is the
    /// place of the new characters in `text`, the text after the edit.
    mutating func textChanged(in edited: NSRange, changeInLength: Int, of text: NSString) {
        let oldEnd = NSMaxRange(edited) - changeInLength
        while let last = before.last, last > oldEnd {
            before.removeLast()
            after.append(length - last)
        }
        while let next = after.last, length - next <= oldEnd {
            after.removeLast()
            before.append(length - next)
        }
        // Whether a line starts at a place depends on the characters on both
        // sides of it, because a carriage return and a line feed are one
        // break. So the place in front of the edit is read again too.
        while let last = before.last, last >= edited.location, last > 0 {
            before.removeLast()
        }
        length = text.length
        appendStarts(from: max(edited.location, 1), through: NSMaxRange(edited), of: text)
    }

    private mutating func appendStarts(from first: Int, through last: Int, of text: NSString) {
        guard first <= last else { return }
        var previous = text.character(at: first - 1)
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: min(last - first + 1, 1 << 14)) { buffer in
            guard let units = buffer.baseAddress else { return }
            var location = first
            while location <= last {
                let count = min(last - location + 1, buffer.count)
                let readable = min(count, length - location)
                text.getCharacters(units, range: NSRange(location: location, length: readable))
                // Past the end stands anything that is not a line feed.
                if readable < count { units[readable] = 0 }
                var offset = 0
                while offset < count {
                    let next = units[offset]
                    switch previous {
                    case 0x0A, 0x2029: before.append(location + offset)
                    case 0x0D: if next != 0x0A { before.append(location + offset) }
                    default: break
                    }
                    previous = next
                    offset += 1
                }
                location += count
            }
        }
    }
}

private extension Array {
    /// The index of the first element that fits, or `count`. Those that fit
    /// must stand behind those that do not.
    func partitioningIndex(where fits: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if fits(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
