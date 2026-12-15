import Foundation
import Testing

@testable import BerryUI

@Suite("Bounded cache")
struct BoundedCacheTests {
    @Test func returnsWhatWasInserted() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache.insert(1, for: "a")
        #expect(cache["a"] == 1)
        #expect(cache["b"] == nil)
    }

    @Test func evictsTheOldestEntryPastCapacity() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache.insert(1, for: "a")
        cache.insert(2, for: "b")
        cache.insert(3, for: "c")
        #expect(cache["a"] == nil)
        #expect(cache["b"] == 2)
        #expect(cache["c"] == 3)
        #expect(cache.count == 2)
    }

    @Test func replacingAKeyDoesNotGrowTheCache() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache.insert(1, for: "a")
        cache.insert(2, for: "a")
        cache.insert(3, for: "b")
        #expect(cache["a"] == 2)
        #expect(cache.count == 2)
    }
}

/// A message row inside the transcript's `LazyVStack` used to measure near
/// zero on its first layout, because blocks were parsed only in
/// `onChange(initial:)` after that layout. These pin the pieces that let the
/// first render already carry the final content.
@MainActor
@Suite("Markdown first-render blocks")
struct MarkdownRenderCacheTests {
    @Test func inlineMarkdownIsConvertedAtRenderTime() {
        let blocks = RenderedChatBlock.render("Use **bold** here.")
        #expect(blocks == [.paragraph(RenderedChatBlock.inline("Use **bold** here."))])
        guard case let .paragraph(text) = blocks.first else {
            Issue.record("expected a paragraph")
            return
        }
        #expect(String(text.characters) == "Use bold here.")
    }

    @Test func listItemsAndHeadingsAreConvertedToo() {
        let blocks = RenderedChatBlock.render("## A `t`\n- one\n1. two")
        #expect(blocks == [
            .heading(level: 2, text: RenderedChatBlock.inline("A `t`")),
            .bulletList([RenderedChatBlock.inline("one")]),
            .orderedList(startIndex: 1, items: [RenderedChatBlock.inline("two")]),
        ])
    }

    @Test func settledTextIsCachedForTheNextFirstRender() {
        let text = "Settled \(UUID().uuidString)"
        let first = MarkdownRenderCache.blocks(for: text, cacheable: true)
        #expect(MarkdownRenderCache.cached(text) == first)
        #expect(MarkdownRenderCache.blocks(for: text, cacheable: true) == first)
    }

    /// Every streamed prefix of a reply is a distinct string; caching them
    /// would evict the settled messages the cache exists for.
    @Test func streamingTextIsNotCached() {
        let text = "Streaming \(UUID().uuidString)"
        #expect(!MarkdownRenderCache.blocks(for: text, cacheable: false).isEmpty)
        #expect(MarkdownRenderCache.cached(text) == nil)
    }

    @Test func mermaidHeightStartsAtTheDefaultAndThenUsesTheMeasuredOne() {
        let source = "graph TD\n  A-->B \(UUID().uuidString)"
        #expect(MermaidBlock.initialHeight(source: source, isDark: false) == MermaidBlock.defaultHeight)
        MermaidBlock.recordHeight(180, source: source, isDark: false)
        #expect(MermaidBlock.initialHeight(source: source, isDark: false) == 180)
        // The dark theme lays the diagram out separately.
        #expect(MermaidBlock.initialHeight(source: source, isDark: true) == MermaidBlock.defaultHeight)
    }
}
