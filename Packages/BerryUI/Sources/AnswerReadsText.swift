import BerryAI
import Foundation

/// The words for what the assistant ran for an answer. They say what was read
/// and never that the answer is right: nothing here compares the two.
enum AnswerReadsText {
    /// One line for all calls, or nil when there were none.
    static func summary(_ reads: AnswerReads) -> String? {
        guard !reads.calls.isEmpty else { return nil }
        let done = reads.calls.filter { $0.outcome == .done }
        let ran = done.filter { $0.isStatement && !$0.isPlanAlone }, read = ran.filter(\.gaveRows)
        let incomplete = reads.calls.filter { $0.isStatement && $0.outcome != .done }.count
        let count = read.compactMap(\.rows).reduce(0, +), areDocuments = read.allSatisfy { $0.areDocuments == true }
        let isExact = reads.isWhole && !done.contains { $0.hasMore || $0.canHaveUncountedRows }
        let source = statements(read.count, isWhole: reads.isWhole)
        var line: String, others = ran.count - read.count
        // "At least 0 rows" would say nothing.
        if !read.isEmpty, isExact || count > 0 {
            line = L("Read: \(isExact ? rows(count, areDocuments) : atLeast(count, areDocuments)) from \(source)")
        } else if read.contains(where: { $0.isPart }) {
            line = L("Read: a part of the result of \(source)")
        } else if !ran.isEmpty {
            (line, others) = (L("Ran: \(statements(ran.count, isWhole: reads.isWhole))"), 0)
        } else if reads.isWhole, done.contains(where: { $0.isPlanAlone }), done.allSatisfy({ ($0.isPlanAlone || isSchema($0)) && !$0.isPart }) {
            line = L("Read: a query plan")
        } else {
            return withoutRun(reads, done: done)
        }
        if others > 0 { line += " · " + (others == 1 ? L("1 other statement ran") : L("\(others) other statements ran")) }
        if incomplete > 0 {
            line += " · " + (incomplete == 1 ? L("1 statement did not complete") : L("\(incomplete) statements did not complete"))
        }
        return line
    }

    /// For calls of which none is known to have run a statement to its end.
    private static func withoutRun(_ reads: AnswerReads, done: [AnswerReads.Call]) -> String {
        if reads.isWhole {
            if !done.contains(where: { $0.isStatement }), reads.calls.contains(where: { $0.isStatement }) {
                return L("No statement gave a result.")
            }
            if !done.isEmpty, done.allSatisfy({ isSchema($0) && !$0.isPart }) { return L("Read: the schema") }
        }
        let steps = reads.calls.count + reads.leftOut
        return reads.hasUnlistedCalls ? L("Steps: at least \(steps)") : L("Steps: \(steps)")
    }

    private static func isSchema(_ call: AnswerReads.Call) -> Bool { call.tool == "get_schema" }

    /// What stands below the answer.
    /// - Parameter isCopied: for a text outside the conversation, where
    ///   nothing is further up.
    static func notes(_ reads: AnswerReads, hasList: Bool, isCopied: Bool = false) -> [String] {
        var notes: [String] = []
        if !reads.isNoAnswer {
            if ranNoStatement(reads) { notes.append(L("No statement ran for this answer.")) }
            if !hasList { notes += listNotes(reads, hasEveryCall: false) }
        }
        // In a copy also of a question that comes after another one.
        if reads.continuesEarlier, isCopied || !reads.isNoAnswer {
            notes.append(isCopied ? L("The steps before the question are not in this text.") : L("The steps before the question are listed further up."))
        }
        return notes
    }

    /// What stands at the end of the list of steps.
    /// - Parameter hasEveryCall: whether the list has the calls past those
    ///   that are kept with the answer too, as that of a turn on screen has.
    static func listNotes(_ reads: AnswerReads, hasEveryCall: Bool) -> [String] {
        var notes: [String] = []
        if reads.leftOut > 0, !hasEveryCall {
            notes.append(reads.leftOut == 1 ? L("1 more step is not listed.") : L("\(reads.leftOut) more steps are not listed."))
        }
        if reads.hasUnlistedCalls { notes.append(L("Other steps ran and are not listed.")) }
        return notes
    }

    /// Not said where it is not known: an MCP server and a menu item can
    /// run a statement, also when the call failed. Beside rows of a tab or of
    /// a kept result it would read as if nothing was read.
    private static func ranNoStatement(_ reads: AnswerReads) -> Bool {
        reads.isWhole && !reads.continuesEarlier && !reads.calls.contains {
            $0.isStatement || $0.canHaveUncountedRows || $0.tool.hasPrefix("mcp:") || $0.tool == "perform_ui_action"
        }
    }

    /// What is to be said of the time of a call. Nil for one that runs no
    /// statement, where nothing waits for an approval.
    static func timeNote(for call: AnswerReads.Call) -> String? { call.isStatement ? timeNote : nil }
    static var timeNote: String { L("The time is when the assistant asked. A statement that needs approval runs later.") }

    /// Whether an answer has words in it that stand for what was not sent.
    static func hasPlaceholders(_ answer: String) -> Bool { answer.contains(/(VALUE|NAME)_[0-9]/) }
    static var placeholderNote: String { L("Words such as VALUE_1 and NAME_1 stand for what was not sent.") }

    /// How a call ended, with the number of rows it gave, and whether it
    /// changed data where the number does not say so.
    static func result(_ call: AnswerReads.Call, namesTable: Bool = true) -> String {
        let ending = ending(call, namesTable: namesTable)
        return call.changedData == true && (call.rowsAffected ?? 0) == 0 ? "\(ending) · \(L("changed data"))" : ending
    }

    private static func ending(_ call: AnswerReads.Call, namesTable: Bool) -> String {
        switch call.outcome {
        case .denied: return L("Denied")
        case .failed: return L("Failed")
        case .stopped: return L("Stopped")
        case .done: break
        }
        if call.isPart { return L("only a part was read") }
        if let count = call.rows {
            let areDocuments = call.areDocuments == true
            if call.hasMore, areDocuments {
                return count == 1 ? L("first document, there are more") : L("first \(count) documents, there are more")
            }
            if call.hasMore { return count == 1 ? L("first row, there are more") : L("first \(count) rows, there are more") }
            guard namesTable, call.tool == "get_sample_rows", let table = call.text else { return rows(count, areDocuments) }
            return count == 1 ? L("1 sample row of \(table)") : L("\(count) sample rows of \(table)")
        }
        if let tables = call.tables { return tables == 1 ? L("1 table") : L("\(tables) tables") }
        if let affected = call.rowsAffected { return L("\(Int(affected)) row(s) affected") }
        return L("Completed")
    }

    /// A call as one sentence, for VoiceOver.
    static func spoken(_ call: AnswerReads.Call, time: String) -> String {
        [AIToolDisplay.label(for: call.tool), time, result(call)].joined(separator: ", ")
    }

    /// Nil when the result opened, which is seen.
    static func problem(_ opened: OpenedResult) -> String? {
        switch opened {
        case .opened: nil
        case .noLongerKept: L("This version is no longer kept on this Mac.")
        case .notFound: L("This result could not be opened.")
        }
    }

    private static func statements(_ count: Int, isWhole: Bool) -> String {
        if isWhole { return count == 1 ? L("1 statement") : L("\(count) statements") }
        return count == 1 ? L("at least 1 statement") : L("at least \(count) statements")
    }

    private static func rows(_ count: Int, _ areDocuments: Bool) -> String {
        guard areDocuments else { return HistoryView.rows(count) }
        return count == 1 ? L("1 document") : L("\(count) documents")
    }

    private static func atLeast(_ count: Int, _ areDocuments: Bool) -> String {
        if areDocuments { return count == 1 ? L("at least 1 document") : L("at least \(count) documents") }
        return count == 1 ? L("at least 1 row") : L("at least \(count) rows")
    }
}

extension AIToolAction {
    /// A call of an answer that was opened again, of which nothing else is
    /// left.
    init(_ call: AnswerReads.Call) {
        let status: Status = switch call.outcome {
        case .done: .completed
        case .denied: .denied
        case .failed: .failed
        case .stopped: .stopped
        }
        self.init(name: call.tool, status: status, payload: call.text, isPayloadCut: call.isTextCut, calls: [call])
    }

    /// One for each statement it ran. The statements of a tab are not among
    /// the arguments of the tool, so there also a single one comes from here.
    var statements: [AIToolAction] {
        calls.count > 1 || payload == nil && calls.first?.text != nil ? calls.map { AIToolAction($0) } : [self]
    }
}
