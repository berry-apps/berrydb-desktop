import AppKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// What typing and scrolling cost is measured by `make bench`: beside the other
/// suites, the times say how busy the machine is. The limits are three times
/// what the editor has to keep to.
private let benchEnabled = ProcessInfo.processInfo.environment["BERRYDB_BENCH"] != nil

@MainActor
@Suite("Speed of the line numbers", .serialized)
struct EditorLineNumberSpeedTests {
    private static let script = (1...50_000)
        .map { "SELECT id, name FROM orders WHERE id = \($0);" }.joined(separator: "\n")

    /// The same text view without the numbers.
    private struct PlainEditor {
        let textView: RunnableTextView
        let window: NSWindow
        let coordinator: SQLEditorTextView.Coordinator
    }

    private func plainEditor(_ text: String) -> PlainEditor {
        final class Script { var text = "" }
        let script = Script()
        let coordinator = SQLEditorTextView(
            text: Binding(get: { script.text }, set: { script.text = $0 }),
            onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {}
        ).makeCoordinator()
        let textView = RunnableTextView(usingTextLayoutManager: true)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.autoresizingMask = [.width]
        textView.delegate = coordinator
        coordinator.textView = textView
        textView.string = text
        coordinator.highlight(textView)
        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        window.layoutIfNeeded()
        return PlainEditor(textView: textView, window: window, coordinator: coordinator)
    }

    private func milliseconds(_ work: () -> Void) -> Double {
        let time = ContinuousClock().measure(work)
        return Double(time.components.attoseconds) / 1e15 + Double(time.components.seconds) * 1_000
    }

    /// The median and the value 95 of 100 stay under.
    private func summary(_ times: [Double]) -> (median: Double, p95: Double) {
        let sorted = times.sorted()
        return (sorted[sorted.count / 2], sorted[sorted.count * 95 / 100])
    }

    /// A letter moves no line, so only a new line includes drawing the
    /// numbers. `EditorLineNumberTests` checks that this is so. The keys go
    /// to both editors in turn, so that other work on the machine slows both.
    @Test(.enabled(if: benchEnabled), arguments: [("letters", 0), ("every fifth key a new line", 5)])
    func typingInFiftyThousandLines(_ name: String, _ lineEvery: Int) {
        let plain = plainEditor(Self.script)
        let host = EditorHost(Self.script, width: 900, height: 700)
        for (textView, window) in [(plain.textView, plain.window), (host.textView, host.window)] {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length / 2, length: 0))
            textView.scrollRangeToVisible(textView.selectedRange())
            window.layoutIfNeeded()
        }
        var without: [Double] = [], with: [Double] = []
        for key in 0..<200 {
            let isNewLine = lineEvery > 0 && key % lineEvery == 0
            let typed = isNewLine ? "\n" : "x"
            without.append(milliseconds {
                plain.textView.insertText(typed, replacementRange: plain.textView.selectedRange())
                plain.window.layoutIfNeeded()
            })
            with.append(milliseconds {
                host.textView.insertText(typed, replacementRange: host.textView.selectedRange())
                host.window.layoutIfNeeded()
                if isNewLine { host.drawGutter() }
            })
        }
        let before = summary(without), after = summary(with)
        print("BENCH typing, \(name), median and p95 in ms: without numbers \(before), with numbers \(after)")
        #expect(after.p95 - before.p95 < 6)
    }

    /// All of the text is marked for the views, which draw what is on screen,
    /// and one statement far from the caret for the document, which compares
    /// the text on every key.
    @Test(.enabled(if: benchEnabled)) func aMarkedStatementInFiftyThousandLines() throws {
        let length = Self.script.utf16.count
        let whole = try #require(ErrorMark(
            .init(sql: Self.script, range: NSRange(location: 0, length: length)), place: NSRange(location: 0, length: length), among: [], in: Self.script,
            driver: .sqlite
        ))
        let plain = EditorHost(Self.script, width: 900, height: 700), marked = EditorHost(Self.script, width: 900, height: 700)
        marked.editor.errorMark = whole
        marked.layOut()
        #expect(marked.textView.errorUnderlines.count > 20)
        var scrolled: [[Double]] = [[], []], typed: [[Double]] = [[], []]
        for step in 0..<200 {
            for (index, host) in [plain, marked].enumerated() {
                let y = host.textView.bounds.height * CGFloat(step * 37 % 100) / 100
                scrolled[index].append(milliseconds {
                    host.textView.scroll(NSPoint(x: 0, y: y))
                    host.window.layoutIfNeeded()
                })
            }
        }
        for host in [plain, marked] {
            host.select(length / 2)
            host.textView.scrollRangeToVisible(host.textView.selectedRange())
            host.layOut()
        }
        for _ in 0..<200 {
            for (index, host) in [plain, marked].enumerated() {
                typed[index].append(milliseconds {
                    host.textView.insertText("x", replacementRange: host.textView.selectedRange())
                    host.window.layoutIfNeeded()
                })
            }
        }
        let all = try StatementSplitter.split(Self.script, driver: .sqlite), last = try #require(all.last)
        var mark = try #require(ErrorMark(last, place: nil, among: all, in: Self.script, driver: .sqlite)), text = plain.textView.string
        let keys = (0..<100).map { _ in
            plain.textView.insertText("x", replacementRange: plain.textView.selectedRange())
            let next = plain.textView.string
            let time = milliseconds { mark = mark.moved(from: text, to: next) ?? mark }
            text = next
            return time
        }
        #expect(mark.statement.location == last.range.location + 100)
        let found = milliseconds { _ = ErrorMark(last, place: nil, among: all, in: Self.script, driver: .sqlite) }
        print("BENCH marked statement, median and p95 in ms: scrolling \(summary(scrolled[0])), marked \(summary(scrolled[1]))")
        print("BENCH marked statement, median and p95 in ms: typing \(summary(typed[0])), marked \(summary(typed[1])), following a key \(summary(keys)), finding it once \(found)")
        #expect(summary(typed[1]).p95 - summary(typed[0]).p95 < 6)
        #expect(summary(scrolled[1]).p95 - summary(scrolled[0]).p95 < 6)
        #expect(summary(keys).p95 < 6)
    }

    /// Every line has two matches, and the text is not ASCII only, which
    /// costs more to read.
    @Test(.enabled(if: benchEnabled)) func searchingInSeveralMegabytes() async throws {
        let script = (1...70_000).map { "SELECT mã, tên FROM đơn_hàng WHERE mã = \($0); -- khách ở Đà Nẵng" }.joined(separator: "\n")
        let plain = EditorHost(script, width: 900, height: 700), searched = EditorHost(script, width: 900, height: 700)
        for host in [plain, searched] {
            host.select(script.utf16.count / 2)
            host.textView.scrollRangeToVisible(host.textView.selectedRange())
            host.layOut()
        }
        searched.editor.perform(.find)
        let finder = try #require(searched.editor.finder)
        /// The longest time the main thread was not free, and the time until
        /// the text was read.
        func search(_ start: () -> Void) async throws -> (blocked: Double, all: Double) {
            var last = ContinuousClock.now, longest = Duration.zero
            let begin = last
            start()
            repeat {
                longest = max(longest, .now - last)
                last = .now
                await Task.yield()
            } while finder.isSearching && .now - begin < .seconds(240)
            try #require(!finder.isSearching)
            longest = max(longest, .now - last)
            return (longest / .milliseconds(1), (ContinuousClock.now - begin) / .milliseconds(1))
        }
        finder.bar.field.stringValue = "mã"
        let found = try await search { finder.queryChanged() }
        #expect(finder.matches.count == 140_000)
        searched.layOut()
        #expect(searched.textView.findHighlights.count > 20)
        var typed: [[Double]] = [[], []]
        for _ in 0..<200 {
            for (index, host) in [plain, searched].enumerated() {
                typed[index].append(milliseconds {
                    host.textView.insertText("x", replacementRange: host.textView.selectedRange())
                    host.window.layoutIfNeeded()
                })
            }
        }
        let again = try await search {}
        finder.bar.replaceField.stringValue = "id_số"
        let replaced = try await search { finder.replaceAll() }
        // The number is written as the language of the machine writes it.
        #expect(finder.bar.status.stringValue == L("\(140_000) replaced"))
        let without = summary(typed[0]), with = summary(typed[1])
        print("BENCH find in \(script.utf8.count) bytes, ms: typing \(without), with 140,000 matches \(with)")
        print("BENCH find, main thread blocked and time in all, ms: first \(found), after typing \(again), replace all \(replaced)")
        #expect(with.p95 - without.p95 < 6)
    }

    @Test(.enabled(if: benchEnabled)) func scrollingThroughFiftyThousandLines() {
        let plain = plainEditor(Self.script)
        let host = EditorHost(Self.script, width: 900, height: 700)
        func times(_ textView: NSTextView, _ window: NSWindow) -> (median: Double, p95: Double) {
            summary((0..<100).map { step in
                let y = textView.bounds.height * CGFloat(step * 37 % 100) / 100
                return milliseconds {
                    textView.scroll(NSPoint(x: 0, y: y))
                    window.layoutIfNeeded()
                }
            })
        }
        let before = times(plain.textView, plain.window), after = times(host.textView, host.window)
        let gutter = host.editor.gutter
        let drawing = summary((0..<100).map { step in
            host.textView.scroll(NSPoint(x: 0, y: host.textView.bounds.height * CGFloat(step * 37 % 100) / 100))
            host.window.layoutIfNeeded()
            return milliseconds { host.drawGutter() }
        })
        print("BENCH scrolling, median and p95 in ms: without numbers \(before), with numbers \(after), drawing \(gutter.lines.count) numbers \(drawing)")
        #expect(drawing.p95 < 48)
    }

    /// The first edit after a jump moves the line starts between the two
    /// places. No other key may depend on the length of the text.
    @Test func aKeyCostsTheSameInAShortAndInALongText() {
        func cost(_ lines: Int) -> Double {
            let text = NSMutableString(string: String(repeating: "SELECT 1;\n", count: lines))
            var index = LineStartIndex(text)
            var place = text.length / 2
            return summary((0..<2_000).map { _ in
                text.insert("\n", at: place)
                place += 1
                return milliseconds {
                    index.textChanged(in: NSRange(location: place - 1, length: 1), changeInLength: 1, of: text)
                }
            }).p95
        }
        let short = cost(50), long = cost(500_000)
        print("BENCH line index, p95 of a key in ms: 50 lines \(short), 500,000 lines \(long)")
        #expect(long < 0.1)
    }
}
