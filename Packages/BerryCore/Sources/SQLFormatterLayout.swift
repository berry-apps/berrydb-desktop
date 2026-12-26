import BerryDriverKit
import Foundation

/// Chooses the white space for each gap and the case of each word.
struct SQLFormatterLayout {
    private let source: SQLFormatterText
    private let words: SQLFormatterWords
    private let style: SQLFormatter.Style
    private let isTransactSQL: Bool
    /// The first token of each statement.
    private let starts: Set<Int>
    /// Those that stay on a line of their own though no `;` stands before
    /// them.
    private var ownLines: Set<Int> = []
    /// For each token, what the lines of its statement begin with.
    private var margins: [String]
    /// Gaps on either side of a client command, which has its line to itself.
    private var aroundCommands: Set<Int> = []
    private var insideCommands: Set<Int> = []
    /// For each gap, whether the token behind it is of a statement that
    /// stays as it is written.
    private var keeping: [Keeping]
    /// For each token, the depth of the line it starts, if it starts one.
    private var breaks: [Int?]
    /// The depth of its line when a line break has to stand before it.
    private var depths: [Int]
    /// Commas between the lines of a list, not those of a call.
    private var listCommas: Set<Int> = []
    private var closesCase: Set<Int> = []

    private enum Keeping { case nothing, first, following }

    /// - Parameters:
    ///   - starts: the first token of each statement.
    ///   - kept: the tokens of the statements that stay as they are written.
    init(
        _ source: SQLFormatterText, driver: DriverID?, style: SQLFormatter.Style, starts: [Int], kept: [ClosedRange<Int>]
    ) {
        self.source = source
        self.style = style
        isTransactSQL = driver == .sqlserver
        var first = Set(starts)
        if driver == .sqlserver { first.formUnion(source.transactSQLStarts) }
        self.starts = first
        margins = Array(repeating: "", count: source.pieces.count)
        keeping = Array(repeating: .nothing, count: source.gaps.count)
        for tokens in kept {
            for index in tokens { keeping[index] = index == tokens.lowerBound ? .first : .following }
        }
        words = SQLFormatterWords(source, driver: driver)
        breaks = Array(repeating: nil, count: source.pieces.count)
        depths = Array(repeating: 0, count: source.pieces.count)
        for command in source.clientCommands(for: driver) {
            aroundCommands.formUnion([command.lowerBound, command.upperBound + 1])
            insideCommands.formUnion(command.dropFirst())
        }
        readStructure()
    }

    /// The edits, in order, that lie within `part`. A gap or a word that
    /// reaches beyond it stays as it is.
    /// - Parameter tokens: those of `part` where they are known, so that a
    ///   text of many statements is not walked for each of them.
    func edits(within part: Range<String.Index>, of tokens: ClosedRange<Int>? = nil) -> [SQLFormatterEdit] {
        func isInside(_ range: Range<String.Index>) -> Bool {
            part.lowerBound <= range.lowerBound && range.upperBound <= part.upperBound
        }
        func isAtEdge(_ gap: SQLFormatterText.Gap) -> Bool {
            gap.isEmpty && (gap.range.lowerBound == part.lowerBound || gap.range.upperBound == part.upperBound)
        }
        var edits: [SQLFormatterEdit] = []
        let indices: Range<Int> = tokens.map { $0.lowerBound..<($0.upperBound + 1) } ?? source.gaps.indices
        for index in indices {
            let gap = source.gaps[index]
            if keeping[index] != .following, isInside(gap.range), !isAtEdge(gap), !insideCommands.contains(index),
               !source.joinsStrings(before: index) {
                edits += self.edits(of: gap, before: index)
            }
            guard style.uppercasesKeywords, keeping[index] == .nothing,
                  let piece = source.piece(index), let word = piece.word, word != piece.text
            else { continue }
            if isInside(piece.range), words.isKeyword(index) || closesCase.contains(index) {
                edits.append(SQLFormatterEdit(range: piece.range, text: word))
            }
        }
        return edits
    }

    // MARK: - White space

    private func edits(of gap: SQLFormatterText.Gap, before index: Int) -> [SQLFormatterEdit] {
        let spaces: [(Substring.UnicodeScalarView, String)] = gap.core.isEmpty
            ? [(gap.leading, plainSpace(gap, before: index))]
            : [(gap.leading, spaceBeforeComment(gap, before: index)), (gap.trailing, spaceAfterComment(gap, before: index))]
        return spaces.compactMap { old, new in
            // One empty line between two statements stays.
            let isParted = new.hasPrefix("\n") && isBetweenStatements(index) && old.lazy.filter { $0 == "\n" }.count > 1
            let text = isParted ? "\n" + new : new
            return old.elementsEqual(text.unicodeScalars) ? nil : SQLFormatterEdit(range: old.startIndex..<old.endIndex, text: text)
        }
    }

    private func isBetweenStatements(_ index: Int) -> Bool {
        guard let left = source.piece(index - 1), index < source.pieces.count else { return true }
        return aroundCommands.contains(index) || left.isPunctuation(";") || ownLines.contains(index)
    }

    private func newLine(before index: Int) -> String {
        guard depths.indices.contains(index) else { return "\n" }
        return "\n" + margins[index] + String(repeating: " ", count: style.indent * (breaks[index] ?? depths[index]))
    }

    /// What the last line of `space` begins with.
    private static func margin(of space: Substring.UnicodeScalarView) -> String {
        guard let lineBreak = space.lastIndex(where: SQLFormatterText.Gap.isLineBreak) else { return "" }
        return String(Substring(space[space.index(after: lineBreak)...]))
    }

    /// A comment stays at the end of its line, or on a line of its own.
    private func spaceBeforeComment(_ gap: SQLFormatterText.Gap, before index: Int) -> String {
        if index == 0 || gap.leading.isEmpty { return "" }
        if isTransactSQL, ownLines.contains(index), gap.leading.contains(where: SQLFormatterText.Gap.isLineBreak) {
            return "\n" + Self.margin(of: gap.leading)
        }
        return gap.leading.contains(where: SQLFormatterText.Gap.isLineBreak) ? newLine(before: index) : " "
    }

    /// A line break after a comment stays: without it a `--` comment takes in
    /// the code that follows.
    private func spaceAfterComment(_ gap: SQLFormatterText.Gap, before index: Int) -> String {
        if index == source.pieces.count || gap.trailing.isEmpty { return "" }
        let startsLine = breaks[index] != nil && source.piece(index - 1)?.isPunctuation(",") == false
        let isBroken = gap.startsLine || aroundCommands.contains(index) || startsLine
        return isBroken ? newLine(before: index) : " "
    }

    private func plainSpace(_ gap: SQLFormatterText.Gap, before index: Int) -> String {
        guard let left = source.piece(index - 1), let right = source.piece(index) else { return "" }
        if aroundCommands.contains(index) { return "\n" }
        let asWritten = gap.isEmpty ? "" : " "
        let isFree = source.mayTouchOrNot(before: index)
        if breaks[index] != nil, isFree || !gap.isEmpty { return newLine(before: index) }
        guard isFree else { return asWritten }
        if left.isPunctuation(",") { return " " }
        if left.isPunctuation(";") {
            // `;;` can be a delimiter of the mysql client.
            let endsStatement = left.depth == 0 && !(gap.isEmpty && right.word == nil)
            return endsStatement ? newLine(before: index) : asWritten
        }
        if left.isPunctuation("(") || right.isPunctuation(")") || right.isPunctuation(",") || right.isPunctuation(";") { return "" }
        if source.isSpacedOperator(at: index - 1) || source.isSpacedOperator(at: index) { return " " }
        if right.isPunctuation("("), words.isKeyword(index - 1) { return " " }
        return asWritten
    }

    // MARK: - Structure

    /// A statement, or what a parenthesis or `CASE` opens in one.
    private struct Frame {
        enum Kind {
            /// Its clauses start lines, and so do the items after a comma.
            case query
            /// A statement without clauses, such as `CREATE TABLE`.
            case plain
            /// The columns of a table, one on each line.
            case columns
            /// `OVER (…)` with more than one part.
            case window
            case caseExpression
            /// Goes on in its line.
            case inline
        }

        var kind: Kind
        /// The depth of its lines.
        var depth: Int
        var clause: String?
        var hasItems = false
        /// The next `AND` belongs to a `BETWEEN`.
        var isInBetween = false

        var itemDepth: Int { clause == "WITH" ? depth : depth + 1 }
        /// The depth from which what is opened here is counted.
        var anchor: Int { kind == .query && (clause == "SELECT" || hasItems) ? itemDepth : depth }
    }

    /// What is known of the statement so far.
    private struct Statement {
        var lead: String?
        var isOfTable = false
        var hasColumns = false
    }

    /// The blocks of T-SQL that are open, and where the lines of the
    /// statement begin.
    private struct Script {
        var blocks = 0
        var margin = ""
    }

    /// Places the first token of a statement. Behind the `//` of a MySQL
    /// script and in T-SQL, where few write a `;`, a line break is all that
    /// parts it from the one before, so it stays. T-SQL is indented by hand
    /// to show what belongs to an `IF` or a block, so there the statement
    /// also keeps what its first line begins with. Behind a query, which is
    /// laid out over several lines, it gets a line in any case.
    private mutating func startStatement(_ index: Int, isParted: Bool, followsQuery: Bool, in script: inout Script) {
        if aroundCommands.contains(index) { script.blocks = 0 }
        let gap = source.gaps[index]
        let isFree = isParted && script.blocks == 0
        if isFree {
            script.margin = ""
        } else if index > 0, gap.startsLine {
            breaks[index] = 0
            ownLines.insert(index)
            if isTransactSQL { script.margin = Self.margin(of: gap.core.isEmpty ? gap.leading : gap.trailing) }
        } else if isTransactSQL, followsQuery {
            breaks[index] = 0
        }
        guard isTransactSQL, source.pieces[index].word == "BEGIN" else { return }
        let isBlock = !["TRAN", "TRANSACTION", "DISTRIBUTED", "DIALOG", "CONVERSATION"].contains(source.piece(index + 1)?.word)
        if isBlock { script.blocks += 1 }
    }

    /// Whether the word is the `ELSE` of an `IF` or the `END` of a block, on
    /// a line of its own. Neither starts a statement for the lexer.
    private func partsTransactSQL(_ index: Int, in frames: [Frame]) -> Bool {
        guard isTransactSQL, frames.count == 1, source.pieces[index].depth == 0, source.gaps[index].startsLine else { return false }
        return ["ELSE", "END"].contains(source.pieces[index].word)
    }

    private mutating func readStructure() {
        var frames = [Frame(kind: .plain, depth: 0)]
        var statement = Statement()
        var script = Script()
        for index in source.pieces.indices {
            let piece = source.pieces[index]
            let isParted = aroundCommands.contains(index)
                || (piece.depth == 0 && source.piece(index - 1)?.isPunctuation(";") == true)
            if isParted || starts.contains(index) || partsTransactSQL(index, in: frames) {
                startStatement(index, isParted: isParted, followsQuery: frames[0].kind == .query, in: &script)
                frames = [Frame(kind: .plain, depth: 0)]
                statement = Statement()
            }
            margins[index] = script.margin
            if isTransactSQL, frames.count == 1, piece.word == "END", source.piece(index + 1)?.word != "CONVERSATION" {
                script.blocks = max(0, script.blocks - 1)
            }
            var frame: Frame {
                get { frames[frames.count - 1] }
                set { frames[frames.count - 1] = newValue }
            }
            depths[index] = frame.depth
            if source.piece(index - 1)?.isPunctuation(",") == true { placeItem(index, in: &frame) }

            switch piece.kind {
            case .punctuation("("), .punctuation("["), .punctuation("{"):
                let kind = piece.isPunctuation("(") ? opened(at: index, in: frames, of: statement) : .inline
                if kind == .columns { statement.hasColumns = true }
                frames.append(Frame(kind: kind, depth: frame.anchor + (kind == .inline ? 0 : 1)))
                if kind == .columns || kind == .window, index + 1 < breaks.count { breaks[index + 1] = frame.depth }
            case .punctuation(")"), .punctuation("]"), .punctuation("}"):
                guard let open = frames.lastIndex(where: { $0.kind != .caseExpression }), open > 0 else { continue }
                if frames[open].kind != .inline { breaks[index] = frames[open].depth - 1 }
                depths[index] = max(0, frames[open].depth - (frames[open].kind == .inline ? 0 : 1))
                frames.removeSubrange(open...)
            case .punctuation(","):
                let isList = frame.kind == .columns || (frame.kind == .query && !["LIMIT", "OFFSET"].contains(frame.clause))
                guard isList else { continue }
                listCommas.insert(index)
                frame.hasItems = frame.kind == .query
                if style.commasLead { breaks[index] = frame.kind == .query ? frame.itemDepth : frame.depth }
            case .word:
                statement.lead = statement.lead ?? piece.word
                if piece.word == "TABLE", frames.count == 1 { statement.isOfTable = true }
                readWord(index, lead: statement.lead, in: &frames)
            default:
                continue
            }
        }
    }

    /// What follows a comma starts a line in a list. Anywhere else it does
    /// where it did, so that long lists of values keep their lines.
    private mutating func placeItem(_ index: Int, in frame: inout Frame) {
        let comma = index - 1
        guard listCommas.contains(comma) else {
            depths[index] = frame.depth + 1
            if source.gaps[index].startsLine { breaks[index] = frame.depth + 1 }
            return
        }
        let depth = frame.kind == .query ? frame.itemDepth : frame.depth
        depths[index] = depth
        // A comma behind a `--` comment is on a line of its own already.
        let startsLine = !source.gaps[comma].core.isEmpty && source.gaps[comma].startsLine
        if !style.commasLead, !startsLine { breaks[index] = depth }
    }

    private func opened(at index: Int, in frames: [Frame], of statement: Statement) -> Frame.Kind {
        if startsQuery(index + 1) { return .query }
        if startsWindowPart(index + 1), hasSeveralParts(index) { return .window }
        guard frames.count == 1, frames[0].kind == .plain, statement.isOfTable, !statement.hasColumns else { return .inline }
        let left = source.piece(index - 1)?.word
        let isOfPartition = ["BY", "OF", "IN", "FROM", "VALUES", "AS"].contains(left)
        return ["CREATE", "DECLARE"].contains(statement.lead) && !isOfPartition ? .columns : .inline
    }

    /// Whether the window that `(` at `index` opens has more than one of
    /// `PARTITION BY`, `ORDER BY` and a frame.
    private func hasSeveralParts(_ index: Int) -> Bool {
        var open = 0
        var parts = 0
        for next in source.pieces.indices[index...] {
            if source.pieces[next].isPunctuation("(") { open += 1 }
            if source.pieces[next].isPunctuation(")") { open -= 1 }
            if open == 0 { break }
            if open == 1, startsWindowPart(next) { parts += 1 }
        }
        return parts > 1
    }

    private func startsWindowPart(_ index: Int) -> Bool {
        guard let next = source.piece(index + 1)?.word, words.standsAlone(index) else { return false }
        switch source.pieces[index].word {
        case "PARTITION", "ORDER": return next == "BY"
        case "ROWS", "RANGE", "GROUPS": return ["BETWEEN", "UNBOUNDED", "CURRENT"].contains(next)
        default: return false
        }
    }

    private mutating func readWord(_ index: Int, lead: String?, in frames: inout [Frame]) {
        let word = source.pieces[index].word
        var frame = frames[frames.count - 1]
        defer { frames[frames.count - 1] = frame }
        if frame.kind == .caseExpression, let word, words.standsAlone(index) {
            switch word {
            case "WHEN", "ELSE": return breaks[index] = frame.depth
            case "END":
                breaks[index] = frame.depth - 1
                closesCase.insert(index)
                frames.removeLast()
                return frame = frames[frames.count - 1]
            default: break
            }
        }
        if word == "CASE", words.isKeyword(index) {
            let opened = Frame(kind: .caseExpression, depth: frame.anchor + 1)
            frames[frames.count - 1] = frame
            frames.append(opened)
            return frame = opened
        }
        switch frame.kind {
        case .window:
            if startsWindowPart(index) { breaks[index] = frame.depth }
        case .plain where startsQuery(index) && !["GRANT", "REVOKE", "DENY"].contains(lead):
            frame.kind = .query
            startClause(index, in: &frame)
        case .plain where lead == "MERGE":
            frame.kind = .query
        case .query:
            if words.startsClause(index), !goesOn(index) { startClause(index, in: &frame) }
            readCondition(index, lead: lead, in: &frame)
        default: break
        }
    }

    /// Each condition of a clause has its line.
    private mutating func readCondition(_ index: Int, lead: String?, in frame: inout Frame) {
        switch source.pieces[index].word {
        case "BETWEEN": frame.isInBetween = true
        case "AND" where frame.isInBetween: frame.isInBetween = false
        case "AND", "OR":
            guard ["WHERE", "HAVING", "ON"].contains(frame.clause), words.isKeyword(index) else { return }
            breaks[index] = frame.depth + 1
        case "WHEN" where lead == "MERGE":
            startClause(index, in: &frame)
        default: break
        }
    }

    private mutating func startClause(_ index: Int, in frame: inout Frame) {
        if index > 0 { breaks[index] = frame.depth }
        frame.clause = source.pieces[index].word
        frame.hasItems = false
        frame.isInBetween = false
    }

    private func startsQuery(_ index: Int) -> Bool {
        guard let word = source.piece(index)?.word, words.startsClause(index), !goesOn(index) else { return false }
        return word == "WITH" || ["SELECT", "INSERT", "UPDATE", "DELETE", "VALUES"].contains(word)
    }

    /// Whether the word belongs to what stands before it, as in
    /// `FOR UPDATE`, `ON DELETE CASCADE` and `IS DISTINCT FROM`.
    private func goesOn(_ index: Int) -> Bool {
        let left = source.piece(index - 1), word = source.piece(index)?.word
        if left?.isPunctuation("=") == true { return true }
        switch word {
        case "UPDATE", "DELETE", "INSERT", "VALUES", "SET":
            return ["FOR", "KEY", "DO", "ON", "THEN", "UPDATE", "DELETE"].contains(left?.word)
        case "SELECT": return left?.word == "FOR" && source.piece(index + 1)?.isPunctuation("(") == true
        case "FROM", "ON": return left?.word == "DISTINCT"
        case "GROUP", "ORDER": return source.piece(index + 1)?.word != "BY"
        case "WITH":
            let next = source.piece(index + 2)
            return !(source.piece(index + 1)?.word == "RECURSIVE" || next?.word == "AS" || next?.isPunctuation("(") == true)
        default: return false
        }
    }
}
