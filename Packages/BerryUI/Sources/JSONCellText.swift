import AppKit
import BerryCore
import Observation

/// The text of the JSON tab of a cell viewer: the value laid out with one
/// entry per line, and whether what is typed there is a valid document.
@MainActor
@Observable
final class JSONCellText {
    var text = "" {
        didSet { if text != oldValue { check() } }
    }
    /// False until the first layout is made, which happens off the main
    /// thread.
    private(set) var isOpen = false
    /// Nil while `text` is a valid document, as far as it is checked.
    private(set) var problem: JSONText.Problem?
    /// Whether `problem` is about `text` as it stands.
    private(set) var isChecked = false

    /// The value the text was made of, and that text.
    @ObservationIgnored private var source = ""
    @ObservationIgnored private var opened = ""
    @ObservationIgnored private(set) var openings = 0
    @ObservationIgnored private var checking: Task<Void, Never>?

    var isValid: Bool { isOpen && isChecked && problem == nil }
    var isColored: Bool { !JSONSyntaxHighlighter.isTooLong(text) }

    /// The value with the edits made here. One that was only looked at is the
    /// value as it is stored and not as it is laid out.
    var value: String { text == opened ? source : text }

    func open(_ source: String) async {
        guard !isOpen || source != value else { return }
        isOpen = false
        openings += 1
        let opening = openings
        let shown = await Task.detached { JSONText.laidOut(source, .indented) ?? source }.value
        // A longer text that was opened before can take longer.
        guard opening == openings else { return }
        self.source = source
        opened = shown
        text = shown
        check()
        isOpen = true
    }

    /// What is staged; nil when the text is no valid document.
    func staged(compact: Bool) async -> String? {
        guard isValid else { return nil }
        let value = value
        guard compact else { return value }
        // Too deep to be laid out is also too deep to be made compact.
        return await Task.detached { JSONText.laidOut(value, .compact) ?? value }.value
    }

    /// At once where that is too fast to notice. A longer text is checked off
    /// the main thread when the typing pauses.
    private func check() {
        checking?.cancel()
        let text = text
        guard JSONSyntaxHighlighter.isTooLong(text) else {
            problem = JSONText.problem(in: text)
            isChecked = true
            return
        }
        isChecked = false
        checking = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let found = await Task.detached { JSONText.problem(in: text) }.value
            guard let self, !Task.isCancelled else { return }
            problem = found
            isChecked = true
        }
    }
}

extension JSONText.Problem {
    var message: String { L("Line \(line), column \(column): \(reason.message)") }
}

extension JSONText.Problem.Reason {
    var message: String {
        switch self {
        case .noValue: L("a value is missing here")
        case .noComma: L("a comma or a closing bracket is missing here")
        case .noColon: L("a colon is missing after the key")
        case .noKey: L("a key in double quotes is expected here")
        case .commaAtEnd: L("this comma has nothing after it")
        case .badWord: L("text needs double quotes; only true, false and null stand without them")
        case .badNumber: L("this is not a valid number")
        case .badEscape: L("this backslash sequence is not valid")
        case .controlCharacter: L("a tab or another control character in a text has to be written as an escape, such as \\t")
        case .unclosedString: L("the text that starts here has no closing quote")
        case .unclosedArray: L("a closing ] is missing")
        case .unclosedObject: L("a closing } is missing")
        case .textAfterEnd: L("the document has ended before this")
        }
    }
}

enum JSONSyntaxHighlighter {
    /// Colors are made on the main thread for the whole text.
    static func isTooLong(_ text: String) -> Bool { text.utf16.count > MongoShellTextView.highlightLimit }

    /// A text in quotes, with the colon that makes it a key; a number; a word.
    /// The possessive quantifiers keep a long text from filling the stack of
    /// the regular expression.
    private static let token = try! NSRegularExpression(
        pattern: #"("[^"\\\n]*+(?:\\.[^"\\\n]*+)*+")(\s*+:)?|(-?\b\d[\d.eE+-]*+)|\b(true|false|null)\b"#
    )

    @MainActor
    static func highlight(_ storage: NSTextStorage) {
        plain(storage)
        guard storage.length <= MongoShellTextView.highlightLimit else { return }
        storage.beginEditing()
        token.enumerateMatches(in: storage.string, range: NSRange(location: 0, length: storage.length)) { match, _, _ in
            guard let match else { return }
            func has(_ group: Int) -> Bool { match.range(at: group).location != NSNotFound }
            let color: NSColor
            if has(1) {
                color = has(2) ? SQLSyntaxHighlighter.quotedIdentifierColor : SQLSyntaxHighlighter.stringColor
            } else {
                color = has(3) ? SQLSyntaxHighlighter.numberColor : SQLSyntaxHighlighter.keywordColor
            }
            storage.addAttribute(.foregroundColor, value: color, range: has(1) ? match.range(at: 1) : match.range)
        }
        storage.endEditing()
    }

    @MainActor
    static func plain(_ storage: NSTextStorage) {
        storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: storage.length))
    }
}
