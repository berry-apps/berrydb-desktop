import Foundation

extension TextComparison {
    /// How much of a long comparison is worked out and shown.
    struct Limits: Sendable {
        /// The `cost(_:_:)` of one part between two lines that both texts
        /// have once, and of all these parts. The first bounds the memory, and
        /// how long a cancelled comparison can go on.
        var part = 1_000_000
        var all = 16_000_000
        /// Per side. A `Text` lays out all of its lines at once.
        var lines = 300
        var characters = 20_000
        /// Equal lines around one that differs.
        var context = 3

        /// What it can take to compare so many lines with so many others: the
        /// square of half their sum. `difference(from:)` keeps a row for each
        /// line that differs, about 16 bytes for one of this
        /// (https://github.com/swiftlang/swift/blob/release/6.1/stdlib/public/core/Diffing.swift),
        /// so a few lines beside thousands cost as much as thousands beside
        /// thousands. Nothing is compared when one side is empty.
        static func cost(_ before: Int, _ after: Int) -> Int {
            before == 0 || after == 0 ? 0 : (before + after) * (before + after) / 4
        }
    }

    /// Compares two bodies of code line by line and leaves out what is equal
    /// far from any difference. Texts of one line each are compared by word.
    ///
    /// The work has an end however long the texts are: a part that is too
    /// large is marked as a whole, and `isCoarse` says so. Not for the main
    /// actor; it throws when its task is cancelled.
    static func ofLines(_ before: String, _ after: String, limits: Limits = Limits()) throws -> TextComparison {
        let old = lines(before), new = lines(after)
        if old.count == 1, new.count == 1 {
            let words = TextComparison(before, after)
            var sides = (old: Side(limits), new: Side(limits))
            for piece in words.before { sides.old.add(piece.text, isDifferent: piece.isDifferent) }
            for piece in words.after { sides.new.add(piece.text, isDifferent: piece.isDifferent) }
            return comparison(of: sides, isCoarse: words.isCoarse)
        }
        try Task.checkCancellation()
        var numbers: [String: Int] = [:]
        func number(_ line: String) -> Int {
            let key = Self.key(line)
            if let known = numbers[key] { return known }
            numbers[key] = numbers.count
            return numbers.count - 1
        }
        var match = LineMatch(old: old.map(number), new: new.map(number), limits: limits)
        try Task.checkCancellation()
        try match.run()
        return comparison(of: sides(old, new, match, limits), isCoarse: match.isCoarse)
    }

    /// The start of one text, up to the limits, in `before`. Not for the main
    /// actor either.
    static func start(of text: String, limits: Limits = Limits()) -> TextComparison {
        var side = Side(limits)
        for line in lines(text) where !side.isCut { side.add(line, isDifferent: false) }
        return TextComparison(before: side.pieces, after: [], isCoarse: false, isCut: side.isCut)
    }

    /// Whether a mark can be seen. A blank line that only one text has shows
    /// nothing.
    var showsDifference: Bool {
        (before + after).contains { $0.isDifferent && $0.text.contains { !$0.isWhitespace } }
    }

    private static func comparison(of sides: (old: Side, new: Side), isCoarse: Bool) -> TextComparison {
        TextComparison(
            before: sides.old.pieces, after: sides.new.pieces, isCoarse: isCoarse, isCut: sides.old.isCut || sides.new.isCut
        )
    }

    /// Both sides leave out the same equal lines, so that they stay next to
    /// each other.
    private static func sides(_ old: [String], _ new: [String], _ match: LineMatch, _ limits: Limits) -> (old: Side, new: Side) {
        var sides = (old: Side(limits), new: Side(limits))
        var i = 0, j = 0
        while i < old.count || j < new.count {
            let start = (i, j)
            while i < old.count, match.removed.contains(i) {
                sides.old.add(old[i], isDifferent: true)
                i += 1
            }
            while j < new.count, match.inserted.contains(j) {
                sides.new.add(new[j], isDifferent: true)
                j += 1
            }
            let equal = (i, j)
            while i < old.count, j < new.count, !match.removed.contains(i), !match.inserted.contains(j) {
                i += 1
                j += 1
            }
            guard (i, j) != start else { break }
            let count = i - equal.0
            let isEnd = i == old.count && j == new.count
            let head = equal == (0, 0) ? 0 : limits.context, tail = isEnd ? 0 : limits.context
            // In place of a single line stands a line that says so.
            let leftOut = count > head + tail + 1 ? count - head - tail : 0
            for offset in 0..<count {
                if leftOut > 0, offset >= head, offset < head + leftOut {
                    if offset == head {
                        sides.old.leaveOut(leftOut)
                        sides.new.leaveOut(leftOut)
                    }
                    continue
                }
                sides.old.add(old[equal.0 + offset], isDifferent: false)
                sides.new.add(new[equal.1 + offset], isDifferent: false)
            }
        }
        return sides
    }

    /// The pieces of one text, up to the limits.
    private struct Side {
        private(set) var pieces: [Piece] = []
        private(set) var isCut = false
        private var lines: Int
        private var characters: Int

        init(_ limits: Limits) {
            lines = limits.lines
            characters = limits.characters
        }

        mutating func add(_ text: String, isDifferent: Bool) {
            guard !isCut else { return }
            guard lines > 0, characters > 0 else {
                isCut = true
                return
            }
            let shown = text.prefix(characters)
            isCut = shown.endIndex < text.endIndex
            characters -= shown.count
            if text.last?.isNewline == true { lines -= 1 }
            if let last = pieces.last, last.isDifferent == isDifferent, last.linesLeftOut == 0 {
                pieces[pieces.count - 1].text += shown
            } else {
                pieces.append(Piece(text: String(shown), isDifferent: isDifferent))
            }
        }

        mutating func leaveOut(_ count: Int) {
            guard !isCut else { return }
            pieces.append(Piece(text: "", isDifferent: false, linesLeftOut: count))
        }
    }
}

/// Which lines of two texts have no partner in the other one. A line is a
/// number here, the same for equal lines.
private struct LineMatch {
    let old: [Int]
    let new: [Int]
    private let limits: TextComparison.Limits
    private var work: Int
    private(set) var removed: Set<Int> = []
    private(set) var inserted: Set<Int> = []
    private(set) var isCoarse = false

    init(old: [Int], new: [Int], limits: TextComparison.Limits) {
        self.old = old
        self.new = new
        self.limits = limits
        work = limits.all
    }

    mutating func run() throws {
        var start = 0
        while start < min(old.count, new.count), old[start] == new[start] { start += 1 }
        var ends = (old: old.count, new: new.count)
        while ends.old > start, ends.new > start, old[ends.old - 1] == new[ends.new - 1] {
            ends.old -= 1
            ends.new -= 1
        }
        let (a, b) = (start..<ends.old, start..<ends.new)
        // Lines that both texts have once split a long body into parts, so two
        // small changes far apart do not make all between them one part.
        guard TextComparison.Limits.cost(a.count, b.count) > limits.part else { return try compare(a, b) }
        var from = (old: start, new: start)
        for line in linesOnce(in: a, b) {
            try compare(from.old..<line.old, from.new..<line.new)
            from = (line.old + 1, line.new + 1)
        }
        try compare(from.old..<ends.old, from.new..<ends.new)
    }

    private mutating func compare(_ a: Range<Int>, _ b: Range<Int>) throws {
        try Task.checkCancellation()
        let cost = TextComparison.Limits.cost(a.count, b.count)
        guard cost > 0, cost <= limits.part, cost <= work else {
            isCoarse = isCoarse || cost > 0
            removed.formUnion(a)
            inserted.formUnion(b)
            return
        }
        work -= cost
        for change in Array(new[b]).difference(from: Array(old[a])) {
            switch change {
            case let .remove(offset, _, _): removed.insert(a.lowerBound + offset)
            case let .insert(offset, _, _): inserted.insert(b.lowerBound + offset)
            }
        }
    }

    /// The longest row of lines that each text has once in its range and that
    /// come in the same order in both.
    private func linesOnce(in a: Range<Int>, _ b: Range<Int>) -> [(old: Int, new: Int)] {
        /// With nil for a line that is there again.
        func places(_ lines: [Int], _ range: Range<Int>) -> [Int: Int?] {
            var places: [Int: Int?] = [:]
            for place in range { places.updateValue(places.keys.contains(lines[place]) ? nil : place, forKey: lines[place]) }
            return places
        }
        let inNew = places(new, b)
        var pairs: [(old: Int, new: Int)] = []
        for (line, place) in places(old, a) {
            guard let place, let found = inNew[line], let other = found else { continue }
            pairs.append((old: place, new: other))
        }
        pairs.sort { $0.old < $1.old }
        // `ends[n]` is the pair that ends the lowest row of n + 1 lines.
        var ends: [Int] = []
        var earlier = [Int?](repeating: nil, count: pairs.count)
        for (index, pair) in pairs.enumerated() {
            var low = 0, high = ends.count
            while low < high {
                let middle = (low + high) / 2
                if pairs[ends[middle]].new < pair.new { low = middle + 1 } else { high = middle }
            }
            if low > 0 { earlier[index] = ends[low - 1] }
            if low == ends.count { ends.append(index) } else { ends[low] = index }
        }
        var row: [(old: Int, new: Int)] = []
        var next = ends.last
        while let index = next {
            row.append(pairs[index])
            next = earlier[index]
        }
        return row.reversed()
    }
}
