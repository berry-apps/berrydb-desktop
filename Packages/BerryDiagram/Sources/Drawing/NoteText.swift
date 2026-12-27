import CoreGraphics
import Foundation

/// The words of a note in lines. Emphasis, code, links and the points of a
/// list are drawn; what else Markdown has stays as it was typed. Nothing is
/// loaded: an image is its words.
struct NoteText: Sendable, Equatable {
    struct Piece: Sendable, Equatable {
        let text: DiagramScene.Text
        let link: URL?
    }

    static let padding: CGFloat = 10
    static let widest: CGFloat = 220
    static let lineHeight: CGFloat = 17
    /// A note is short. The rest is read where it is written.
    static let lineLimit = 30

    /// From the upper left corner of the note.
    private(set) var pieces: [Piece] = []
    private(set) var size = CGSize.zero

    init(_ markdown: String, measuring: some DiagramTextMeasuring) {
        var (x, line, width) = (CGFloat.zero, 0, CGFloat.zero), isCut = false
        func middle(_ line: Int) -> CGFloat { Self.padding + Self.lineHeight * (CGFloat(line) + 0.5) }
        /// Adds to the piece before where nothing changes between them, so
        /// that a line is drawn and exported as one text.
        func add(_ word: String, _ role: DiagramTextRole, _ link: URL?) {
            guard !word.isEmpty else { return }
            if let last = pieces.last, last.text.role == role, last.link == link, last.text.middle == middle(line) {
                let whole = last.text.string + word
                let room = measuring.width(of: whole, as: role)
                if last.text.x - Self.padding + room <= Self.widest {
                    pieces.removeLast()
                    pieces.append(Piece(text: .init(string: whole, role: role, x: last.text.x, width: room, middle: middle(line)), link: link))
                    x = last.text.x - Self.padding + room
                    width = max(width, x)
                    return
                }
            }
            let room = measuring.width(of: word, as: role)
            if x > 0, x + room > Self.widest { (x, line) = (0, line + 1) }
            // A word longer than a line is cut, like a long name on a card.
            let shown = min(room, Self.widest)
            // No line starts with the space between two words.
            guard line < Self.lineLimit, x > 0 || word != " " else { return isCut = isCut || word != " " }
            pieces.append(Piece(text: .init(string: word, role: role, x: Self.padding + x, width: shown, middle: middle(line)), link: link))
            x += shown
            width = max(width, x)
        }

        var isAtStart = true
        for run in Self.runs(markdown) {
            for (index, part) in run.text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { (x, line, isAtStart) = (0, line + 1, true) }
                var text = String(part)
                if isAtStart, text.hasPrefix("- ") { text = "• " + text.dropFirst(2) }
                if !text.isEmpty { isAtStart = false }
                var word = ""
                for character in text {
                    word.append(character)
                    if character == " " {
                        add(String(word.dropLast()), run.role, run.link)
                        add(" ", run.role, run.link)
                        word = ""
                    }
                }
                add(word, run.role, run.link)
            }
        }
        if isCut, let last = pieces.popLast() {
            let cut = last.text.string + "…"
            pieces.append(Piece(
                text: .init(string: cut, role: last.text.role, x: last.text.x, width: measuring.width(of: cut, as: last.text.role), middle: last.text.middle),
                link: last.link
            ))
        }
        size = CGSize(
            width: max(width, 40).rounded(.up) + 2 * Self.padding, height: Self.lineHeight * CGFloat(min(line + 1, Self.lineLimit)) + 2 * Self.padding
        )
    }

    private static func runs(_ markdown: String) -> [(text: String, role: DiagramTextRole, link: URL?)] {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )
        let text = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        return text.runs.map { run in
            let intent = run.inlinePresentationIntent ?? []
            let role: DiagramTextRole = intent.contains(.code) ? .noteCode
                : intent.contains(.stronglyEmphasized) ? .noteStrong : intent.contains(.emphasized) ? .noteEmphasis : .note
            return (String(text[run.range].characters), role, run.link.flatMap { TextLink.opens($0) ? $0 : nil })
        }
    }
}

/// The links of a text that the person did not write: a note of a diagram,
/// which can come from anyone with access to the file, or an answer of the
/// assistant.
public enum TextLink {
    /// Whether a click may open it. A link can also start a program or open
    /// a file.
    public static func opens(_ url: URL) -> Bool { ["https", "http", "mailto"].contains(url.scheme?.lowercased()) }
}
