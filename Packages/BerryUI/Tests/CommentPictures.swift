import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The field and the review of a comment of the database, for a person to
/// look at. The page itself is among the pictures of names.
@MainActor
@Suite("Comment pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct CommentPictures {
    private func write(_ name: String, _ size: CGSize, _ view: some View) async throws {
        try await ViewSnapshot.write("comment-\(name)", size: size, looks: ViewSnapshot.Look.allCases, settle: .milliseconds(400), view)
    }

    private func writeField(_ name: String, _ draft: CommentDraft) async throws {
        try await write(name, CGSize(width: 520, height: 360), CommentSheet(draft: draft) {})
    }

    @Test func theField() async throws {
        try await writeField("field", CommentDraft(place: "public.orders · status", work: .init(
            read: { .text("How far the order is: open, paid or sent.\nA cancelled order keeps the last state.") }, review: { _ in }
        )))
        try await writeField("field-empty", CommentDraft(place: "public.orders", work: .init(read: { .absent }, review: { _ in })))
        try await writeField("field-not-read", CommentDraft(place: "public.orders", work: .init(read: { .notRead }, review: { _ in })))
        let refusal = DriverError.queryFailed(message: "permission denied for table orders", code: nil)
        try await writeField("field-refused", CommentDraft(place: "public.orders", work: .init(read: { throw refusal }, review: { _ in })))
    }

    @Test func theFieldAfterAChangeInTheDatabase() async throws {
        for (name, now) in [("changed", String(repeating: "How far the order is. ", count: 30) + "Added at the end."), ("removed", nil)] as [(String, String?)] {
            let status = CommentEdit(object: CommentedOrders.orders.object, kind: .table, column: "status", old: now)
            let draft = CommentDraft(place: "public.orders · status", work: .init(
                read: { .text("How far the order is.") }, review: { _ in throw CommentsChangedMeanwhile(edits: [status]) }
            ))
            await draft.load()
            draft.text = "Open, paid or sent."
            draft.startReview()
            await draft.planning?.value
            try await write("field-\(name)", CGSize(width: 520, height: 520), CommentSheet(draft: draft) {})
        }
    }

    @Test func aReviewWithARefusedEdit() async throws {
        try await CommentedOrders.with([.init(comment: "Old"), .init(), .init(mayComment: false)]) { shop in
            let review = try await shop.review([CommentedOrders.orders, CommentedOrders.note, CommentedOrders.lines])
            try await write("review-one-refused", CGSize(width: 820, height: 600), ReviewChangesSheet(model: review))
        }
    }

    private static let codes = (1...10).map { "\($0) = state \($0) of the order" }.joined(separator: "\n")

    /// What "Show More" on the page leads to.
    @Test func aWholeComment() async throws {
        let lines = CommentLines(text: CommentText.onPage(Self.codes, description: nil), column: "status", showsAll: true)
        for (suffix, width) in [("", 900.0), ("-narrow", 320)] {
            try await write("whole\(suffix)", CGSize(width: width, height: 220), lines.padding().frame(maxWidth: .infinity, alignment: .leading))
        }
    }

    /// The comments of columns on a page where nobody has named anything, and
    /// comments that were not read.
    @Test func thePageWithoutNames() async throws {
        let commented = try NamedOrders()
        commented.setComment("How far the order is: open, paid or sent. A cancelled order keeps the last state.", of: "status")
        let listing = try NamedOrders()
        listing.setComment(Self.codes, of: "status")
        let unread = try NamedOrders(), refusal = DriverError.queryFailed(message: "permission denied for table orders", code: nil)
        unread.server.fail(.rules, with: refusal)
        unread.server.fail(.stats, with: refusal)
        for (name, orders) in [("columns", commented), ("long", listing), ("not-read", unread)] {
            let page = await orders.page()
            for (suffix, width) in [("", 900.0), ("-narrow", 320)] {
                try await write("page-\(name)\(suffix)", CGSize(width: width, height: 720), ObjectTabView(state: page, isConnectionLost: false) { _ in })
            }
        }
    }

    /// The page as it is on a read-only connection, beside the ordinary one
    /// of `AnnotationPictures`.
    @Test func thePage() async throws {
        let page = await (try NamedOrders()).page()
        for (suffix, isReadOnly) in [("", false), ("-read-only", true)] {
            try await write(
                "page\(suffix)", CGSize(width: 320, height: 720),
                ObjectTabView(state: page, isConnectionLost: false) { _ in }.environment(\.isReadOnlyConnection, isReadOnly)
            )
        }
    }
}
