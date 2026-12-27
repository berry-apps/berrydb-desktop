import AppKit
import BerryDriverKit
import Testing

@testable import BerryCore
@testable import BerryUI

/// What a card says about the text it asks for, and that all of the text can
/// be reached.
@MainActor
@Suite("Text of an approval card")
struct ApprovalTextTests {
    private typealias Card = AIPanelController.PendingApproval

    private func asked(_ sql: String, danger: DangerLevel = .safe, statements: Int = 1, planOnly: Bool = false) -> Card {
        Card(
            sql: sql, danger: danger, planOnly: planOnly, statementCount: statements,
            operations: DangerGuard.classify(sql, driver: .postgres)
        )
    }

    private func makeBox(_ text: String, size: CGSize? = nil) -> ReviewBox {
        let box = ReviewBox()
        box.show(text)
        box.frame.size = size ?? CGSize(width: 300, height: box.height(atWidth: 300))
        box.tile()
        box.layout()
        return box
    }

    @Test func aWriteIsMarkedOnEveryConnection() {
        let writes = [
            "INSERT INTO t VALUES (1)", "UPDATE t SET a = 1 WHERE id = 2", "GRANT SELECT ON t TO reader",
            "CREATE TABLE u (id int)",
        ]
        for sql in writes {
            let card = asked(sql)
            #expect(card.warnedLevel == .confirm(.write), "\(sql)")
            #expect(!card.isDangerous, "\(sql)")
            // The gate is still answered with the level it asked for.
            #expect(card.danger == .safe)
        }
    }

    /// The red button is for what cannot be taken back, has no WHERE, or is
    /// not understood.
    @Test func whatCannotBeUndoneLooksLikeIt() {
        let statements = [
            "DROP TABLE t", "TRUNCATE t", "DELETE FROM t WHERE id = 2", "DELETE FROM t", "UPDATE t SET a = 1",
            "ALTER TABLE t DROP COLUMN a", "DROP ROLE reader", "DO $$ BEGIN PERFORM 1; END $$",
            "INSERT INTO t VALUES (1);\nDROP TABLE t",
        ]
        for sql in statements {
            let card = asked(sql)
            #expect(card.isDangerous, "\(sql)")
            #expect(card.warnedLevel != .safe, "\(sql)")
        }
        #expect(asked("INSERT INTO t VALUES (1);\nDROP TABLE t").warnedLevel == .confirm(.dropObject))
    }

    /// A connection that asks before every write makes no INSERT look worse.
    @Test func theLevelOfTheGateDecidesOnlyWhereItSaysMore() {
        let insert = "INSERT INTO t VALUES (1)"
        #expect(!asked(insert, danger: .confirm(.write)).isDangerous)
        #expect(asked(insert, danger: .confirm(.writeOnProduction)).isDangerous)
        #expect(asked(insert, danger: .typedConfirm(objectName: "shop", reason: .batchOnProduction(count: 2))).isDangerous)
    }

    @Test func aSharperWarningStays() {
        let level = DangerLevel.confirm(.deleteWithoutWhere)
        #expect(asked("DELETE FROM t", danger: level).warnedLevel == level)
    }

    @Test func aReadBeforeAWriteDoesNotHideIt() {
        let card = asked("SELECT 1;\nUPDATE t SET a = 1 WHERE id = 2", statements: 2)
        #expect(card.warnedLevel == .confirm(.write))
        #expect(card.details == [L("\(2) statements"), "1 × UPDATE"])
        let caption = ApprovalText.caption(for: card.sql, details: card.details)
        #expect(caption == [ObjectText.lines(2), L("\(2) statements"), "1 × UPDATE"].joined(separator: " · "))
    }

    @Test func aSingleReadHasNothingBesideIt() {
        let card = asked("SELECT * FROM t")
        #expect(!card.isDangerous)
        #expect(ApprovalText.caption(for: card.sql, details: card.details) == nil)
    }

    @Test func aPlanWarnsOfNothing() {
        let card = asked("UPDATE t SET a = 1 WHERE id = 2", planOnly: true)
        #expect(!card.isDangerous)
        #expect(card.details.isEmpty)
    }

    // MARK: The box

    @Test func theLastOfThirtyLinesIsReached() throws {
        let text = (1...30).map { "SELECT \($0) AS a_column_with_a_long_name_\($0), 'and more to the right of it';" }.joined(separator: "\n")
        let box = makeBox(text)
        #expect(box.textView.string == text)
        #expect(box.hasVerticalScroller && box.hasHorizontalScroller)
        let content = box.textView.frame.size
        #expect(content.height > box.contentSize.height)
        #expect(content.width > box.contentSize.width)
        #expect(!box.isSeen)

        scroll(box, to: CGPoint(x: 0, y: content.height - box.contentSize.height))
        let layout = try #require(box.textView.layoutManager)
        let last = layout.lineFragmentRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
        #expect(box.documentVisibleRect.maxY >= last.maxY)
        #expect(!box.isSeen, "The end of the longest line was not in view yet")

        scroll(box, to: CGPoint(x: content.width - box.contentSize.width, y: 0))
        #expect(box.isSeen)
    }

    @Test func aShortTextIsSeenAtOnce() {
        let box = makeBox("DELETE FROM orders")
        #expect(box.isSeen)
        box.show((1...30).map(String.init).joined(separator: "\n"))
        #expect(!box.isSeen, "Another text starts again")
    }

    /// The card says why Return waits, but never for a text that fits.
    @Test func theBoxSaysWhetherMoreFollows() async {
        func reports(of text: String, scrollsToEnd: Bool = false, until last: Bool) async -> [Bool] {
            var reports: [Bool] = []
            let box = ReviewBox()
            box.onReview = { reports.append($0) }
            box.show(text)
            box.frame.size = CGSize(width: 300, height: box.height(atWidth: 300))
            box.tile()
            box.layout()
            if scrollsToEnd {
                for _ in 0..<30_000 where reports.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
                let end = box.textView.frame.height - box.contentSize.height
                scroll(box, to: CGPoint(x: 0, y: end))
            }
            for _ in 0..<30_000 where reports.last != last { try? await Task.sleep(for: .milliseconds(5)) }
            return reports
        }
        let long = (1...30).map(String.init).joined(separator: "\n")
        #expect(await reports(of: long, until: false) == [false])
        #expect(await reports(of: long, scrollsToEnd: true, until: true) == [false, true])
        #expect(await reports(of: "SELECT 1", until: true) == [true])
    }

    @Test func theBoxGrowsUpToItsLimit() {
        let one = makeBox("SELECT 1").height(atWidth: 300)
        let three = makeBox("SELECT 1,\n2,\n3").height(atWidth: 300)
        let eight = makeBox((1...8).map(String.init).joined(separator: "\n")).height(atWidth: 300)
        let thirty = makeBox((1...30).map(String.init).joined(separator: "\n")).height(atWidth: 300)
        #expect(one < three)
        #expect(three < eight)
        #expect(abs(eight - thirty) <= 1)
    }

    private func scroll(_ box: ReviewBox, to point: CGPoint) {
        box.contentView.scroll(to: point)
        box.reflectScrolledClipView(box.contentView)
    }
}
