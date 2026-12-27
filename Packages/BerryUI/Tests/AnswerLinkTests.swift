import AppKit
import Foundation
import Testing

@testable import BerryUI

/// Which links an answer has, and what is shown before one opens.
@MainActor
@Suite("Links of an answer")
struct AnswerLinkTests {
    private func links(_ blocks: [RenderedChatBlock]) -> [String] {
        blocks.flatMap { block -> [String] in
            guard case .paragraph(let text) = block else { return [] }
            return text.runs.compactMap { $0.link?.absoluteString }
        }
    }

    @Test(arguments: [
        "file:///Applications/Notes.app", "smb://server/share", "x-apple.systempreferences:", "berrydb-screen://item/0",
        "berrydb-mention://object?id=1", "javascript:alert",
    ])
    func anyOtherLinkIsPlainText(address: String) {
        let blocks = RenderedChatBlock.render("See [the docs](\(address)) first.")
        #expect(links(blocks).isEmpty)
        guard case .paragraph(let text)? = blocks.first else {
            Issue.record("expected a paragraph")
            return
        }
        #expect(String(text.characters) == "See the docs first.")
    }

    @Test(arguments: ["https://example.com/a?b=c", "http://example.com", "HTTPS://example.com", "mailto:a@example.com"])
    func pagesAndMailStayLinks(address: String) {
        #expect(links(RenderedChatBlock.render("See [the docs](\(address)).")).count == 1)
    }

    /// One text can be both a message and an answer, and the cache keeps them
    /// apart.
    @Test func onlyAMessageOfThePersonKeepsMentions() {
        let text = "[@orders](berrydb-mention://object?id=1) \(UUID().uuidString)"
        #expect(links(MarkdownRenderCache.blocks(for: text, cacheable: true, keepsMentions: true)).count == 1)
        #expect(links(MarkdownRenderCache.blocks(for: text, cacheable: true)).isEmpty)
        #expect(links(MarkdownRenderCache.blocks(for: text, cacheable: true, keepsMentions: true)).count == 1)
    }

    @Test func theQuestionShowsTheWholeAddress() throws {
        let path = String(repeating: "part/", count: 200)
        let url = try #require(URL(string: "https://docs.example.com@example.org/\(path)?q=1"))
        let alert = AnswerLink.question(about: url)
        #expect(alert.messageText == L("Open a page on “\("example.org")”?"))
        let address = (alert.accessoryView as? NSScrollView)?.documentView as? NSTextView
        #expect(address?.string == url.absoluteString)
        #expect(alert.buttons.map(\.title) == [L("Open"), L("Cancel")])
    }

    @Test(arguments: ["en", "vi"])
    func escapeClosesTheQuestion(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path)), url = try #require(URL(string: "https://example.org"))
        let buttons = AnswerLink.question(about: url, bundle: bundle).buttons
        #expect(buttons.map(\.title) == ["Open", "Cancel"].map { bundle.localizedString(forKey: $0, value: nil, table: nil) })
        #expect(buttons.map(\.keyEquivalent) == ["\r", "\u{1b}"])
    }

    @Test func nothingElseIsAskedAbout() throws {
        var asked: [URL] = []
        let page = try #require(URL(string: "https://example.com"))
        let file = try #require(URL(string: "file:///tmp/a"))
        #expect(AnswerLink.ask(about: page) { asked.append($0) })
        #expect(!AnswerLink.ask(about: file) { asked.append($0) })
        #expect(asked == [page])
    }
}
