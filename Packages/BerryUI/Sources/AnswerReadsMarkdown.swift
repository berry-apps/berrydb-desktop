import BerryAI
import BerryCore
import Foundation

extension AnswerReads {
    /// Whether a step of the answer is listed, or known to have run. Words
    /// that are no answer have only those that are listed.
    var hasSteps: Bool { !calls.isEmpty || !isNoAnswer && (hasUnlistedCalls || continuesEarlier) }
}

extension AnswerReadsText {
    /// An answer with the statements that ran for it and how each ended, to
    /// paste into a ticket. It is made of the record that is kept with the
    /// answer, also for a turn on screen: the steps of that one hold whole
    /// arguments and the words of the server. What the record leaves out is
    /// said in the text. The connection is not named.
    /// - Parameter time: writes when a step was asked for.
    static func markdown(
        _ answer: String, isComplete: Bool, reads: AnswerReads, time: (Date) -> String = { ReadTime.withDay($0) }
    ) -> String {
        var parts = [whole(answer)]
        if !isComplete { parts.append(notComplete) }
        if hasPlaceholders(answer) { parts.append(placeholderNote) }
        parts += notes(reads, hasList: !reads.calls.isEmpty, isCopied: true)
        guard let line = summary(reads) else { return parts.joined(separator: "\n\n") + "\n" }
        parts.append("**\(line)**")
        for (index, call) in reads.calls.enumerated() {
            // The table of a sample is in the block below, where no sign in
            // its name has a meaning.
            let facts = [time(call.startedAt), result(call, namesTable: false)].joined(separator: " · ")
            parts.append("**\(index + 1). \(AIToolDisplay.label(for: call.tool))** · \(facts)")
            if let text = call.text { parts.append(block(text)) }
            parts += missing(in: call)
        }
        parts += listNotes(reads, hasEveryCall: false)
        if reads.calls.contains(where: \.gaveRows) { parts.append(L("The results themselves are not in this text.")) }
        if reads.calls.contains(where: { timeNote(for: $0) != nil }) { parts.append(timeNote) }
        return parts.joined(separator: "\n\n") + "\n"
    }

    /// The answer alone, to copy: as it is, or with a remark when it is not
    /// complete, since neither the error on screen nor that more of it is still
    /// being written is in the text.
    static func message(_ answer: String, isComplete: Bool, isStreaming: Bool = false) -> String {
        if isComplete, !isStreaming { return answer }
        let remark = isStreaming ? L("The assistant is still answering.") : notComplete
        return [whole(answer), remark].joined(separator: "\n\n") + "\n"
    }

    private static var notComplete: String { L("The answer was stopped before it was complete.") }

    /// `answer` with nothing open that would take in what follows it.
    private static func whole(_ answer: String) -> String {
        answer.trimmingCharacters(in: .newlines) + (closingFence(of: answer) ?? "")
    }

    /// What is not kept of a call, or not as it was.
    private static func missing(in call: AnswerReads.Call) -> [String] {
        var notes: [String] = []
        if call.isStatementLeftOut { notes.append(L("The text of this statement is not kept.")) }
        if call.isTextCut { notes.append(L("Only the start of this text is kept.")) }
        if call.text?.contains(SQLSecretRedactor.mask) == true { notes.append(L("A password in this text is masked.")) }
        if call.outcome == .failed { notes.append(L("The error message is not kept.")) }
        return notes
    }

    /// `text` in a code block. Its fence is longer than any run of backticks
    /// in the text, which would end it otherwise
    /// (https://spec.commonmark.org/0.31.2/#fenced-code-blocks).
    private static func block(_ text: String) -> String {
        let longest = text.unicodeScalars.split { $0 != "`" }.map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return [fence, text.trimmingCharacters(in: .newlines), fence].joined(separator: "\n")
    }

    /// The line that ends a code block which `text` leaves open, as an answer
    /// does that was stopped in one. What follows would be a part of the block.
    /// The line is indented as the first one, so that it is in the same item
    /// of a list. A block also ends with its list item or quote.
    private static func closingFence(of text: String) -> String? {
        let start = /((?:[ >]|[*+\-] |[0-9]+[.)] )*)(.*)/, itemStart = /[^ >]+ +/, fenceLine = /(`{3,}|~{3,})(.*)/
        var open: (indent: String, fence: Substring, item: Int)?
        // The columns where the texts of the open list items begin, each in the
        // one before it.
        var items: [Int] = []
        for line in text.split(whereSeparator: \.isNewline).map(tabsAsSpaces) {
            guard let (_, marks, rest) = line.wholeMatch(of: start)?.output, !rest.isEmpty else { continue }
            let depth = line.prefix { " >".contains($0) }.count
            if let block = open, depth < block.item || block.indent.contains(">") && !marks.contains(">") { open = nil }
            if open == nil {
                items.removeAll { $0 > depth }
                items += marks.matches(of: itemStart).map { marks.distance(from: marks.startIndex, to: $0.range.upperBound) }
            }
            guard let (_, fence, info) = rest.wholeMatch(of: fenceLine)?.output else { continue }
            if let block = open {
                let ends = fence.first == block.fence.first && fence.count >= block.fence.count
                if ends, info.allSatisfy(\.isWhitespace) { open = nil }
            } else if fence.first == "~" || !info.contains("`") {
                open = (String(marks.map { $0 == ">" ? $0 : " " }), fence, items.last ?? 0)
            }
        }
        return open.map { "\n\($0.indent)\($0.fence)" }
    }

    /// `line` with spaces up to the next fourth column for each tab, as an
    /// indent is measured (https://spec.commonmark.org/0.31.2/#tabs).
    private static func tabsAsSpaces(_ line: Substring) -> String {
        guard line.contains("\t") else { return String(line) }
        var text = "", column = 0
        for sign in line {
            let width = sign == "\t" ? 4 - column % 4 : 1
            text += sign == "\t" ? String(repeating: " ", count: width) : String(sign)
            column += width
        }
        return text
    }
}
