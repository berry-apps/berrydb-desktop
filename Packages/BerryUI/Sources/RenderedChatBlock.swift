import BerryCore
import Foundation

/// A `ChatBlock` with its inline markdown already converted to an
/// `AttributedString`. The conversion used to run inside the view body, once
/// per paragraph, heading and list item on every render, and a streamed
/// token re-renders every visible message. Converting once per parse moves
/// that cost onto the throttled reparse instead.
enum RenderedChatBlock: Equatable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    case code(language: String?, code: String)
    case mermaid(String)
    case bulletList([AttributedString])
    case orderedList(startIndex: Int, items: [AttributedString])
    case table(header: [String], rows: [[String]])
    case divider

    init(_ block: ChatBlock) {
        switch block {
        case let .heading(level, text): self = .heading(level: level, text: Self.inline(text))
        case let .paragraph(text): self = .paragraph(Self.inline(text))
        case let .code(language, code): self = .code(language: language, code: code)
        case let .mermaid(source): self = .mermaid(source)
        case let .bulletList(items): self = .bulletList(items.map(Self.inline))
        case let .orderedList(startIndex, items): self = .orderedList(startIndex: startIndex, items: items.map(Self.inline))
        case let .table(header, rows): self = .table(header: header, rows: rows)
        case .divider: self = .divider
        }
    }

    static func render(_ source: String) -> [RenderedChatBlock] {
        AIStreamSignposts.interval("parse markdown") {
            ChatMarkdown.parse(source).map(RenderedChatBlock.init)
        }
    }

    /// Inline-only markdown so a paragraph's **bold**/`code`/links render but
    /// its line breaks survive; falls back to plain text on a parse error.
    static func inline(_ markdown: String) -> AttributedString {
        (try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(markdown)
    }
}

/// Rendered blocks of settled messages, keyed by the full text so two
/// messages can never share an entry.
///
/// `MarkdownMessageView` keeps its blocks in `@State`, which starts empty
/// each time SwiftUI creates the view and is filled by `onChange(initial:)`
/// only after the first `body`. A row laid out from empty blocks measures
/// near zero and then grows, which moves everything under it while the
/// transcript scrolls. Reading this cache in that first render gives the row
/// its final height without parsing the same message again.
@MainActor
enum MarkdownRenderCache {
    /// Enough for the messages of a long conversation; each entry shares its
    /// key's string storage with the transcript.
    private static var settled = BoundedCache<String, [RenderedChatBlock]>(capacity: 256)

    /// `cacheable` is false while the text is still streaming: every
    /// streamed prefix is a distinct string, and caching them would evict the
    /// settled messages this cache exists for. `render` runs only on a miss.
    static func blocks(
        for text: String, cacheable: Bool,
        render: (String) -> [RenderedChatBlock] = RenderedChatBlock.render
    ) -> [RenderedChatBlock] {
        if let hit = settled[text] { return hit }
        let rendered = render(text)
        if cacheable { settled.insert(rendered, for: text) }
        return rendered
    }

    static func removeAll() {
        settled.removeAll()
    }
}
