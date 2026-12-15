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
    }

    /// Counting a replaced key twice would evict "a" when "b" arrives.
    @Test func replacingAKeyDoesNotGrowTheCache() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache.insert(1, for: "a")
        cache.insert(2, for: "a")
        cache.insert(3, for: "b")
        #expect(cache["a"] == 2)
        #expect(cache["b"] == 3)
    }

    @Test func removeAllEmptiesTheCacheAndItsEvictionOrder() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache.insert(1, for: "a")
        cache.insert(2, for: "b")
        cache.removeAll()
        #expect(cache["a"] == nil)
        #expect(cache["b"] == nil)
        // A stale eviction order would drop "c" or "d" here.
        cache.insert(3, for: "c")
        cache.insert(4, for: "d")
        #expect(cache["c"] == 3)
        #expect(cache["d"] == 4)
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

    /// Counts the renders `MarkdownRenderCache.blocks` asks for, which
    /// happen only on a cache miss.
    private final class RenderCounter {
        var count = 0

        func render(_ text: String) -> [RenderedChatBlock] {
            count += 1
            return RenderedChatBlock.render(text)
        }
    }

    @Test func settledTextIsCachedForTheNextFirstRender() {
        let text = "Settled \(UUID().uuidString)"
        let counter = RenderCounter()
        let first = MarkdownRenderCache.blocks(for: text, cacheable: true, render: counter.render)
        let second = MarkdownRenderCache.blocks(for: text, cacheable: true, render: counter.render)
        #expect(counter.count == 1)
        #expect(second == first)
        #expect(first == RenderedChatBlock.render(text))
    }

    /// Every streamed prefix of a reply is a distinct string; caching them
    /// would evict the settled messages the cache exists for.
    @Test func streamingTextIsNotCached() {
        let text = "Streaming \(UUID().uuidString)"
        let counter = RenderCounter()
        #expect(!MarkdownRenderCache.blocks(for: text, cacheable: false, render: counter.render).isEmpty)
        _ = MarkdownRenderCache.blocks(for: text, cacheable: false, render: counter.render)
        #expect(counter.count == 2)
    }

    /// The panel clears the cache when another conversation opens.
    @Test func removeAllDropsSettledEntries() {
        let text = "Cleared \(UUID().uuidString)"
        let counter = RenderCounter()
        _ = MarkdownRenderCache.blocks(for: text, cacheable: true, render: counter.render)
        MarkdownRenderCache.removeAll()
        _ = MarkdownRenderCache.blocks(for: text, cacheable: true, render: counter.render)
        #expect(counter.count == 2)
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
