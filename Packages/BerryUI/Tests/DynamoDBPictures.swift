@testable import BerryCore
import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Pictures of the DynamoDB tab", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct DynamoDBPictures {
    private typealias Fixture = DynamoDBTabFixture

    private static let items = [
        Fixture.item(20_261_201, ["status": .string("open"), "total": .number("129.90"), "tags": .stringSet(["gift", "express"])]),
        Fixture.item(20_261_224, ["status": .string("shipped"), "total": .number("12345678901234567890.123456789"), "note": .string("")]),
        Fixture.item(20_261_225, ["address": .map(["city": .string("Đà Nẵng"), "lines": .list([.string("12 Bạch Đằng")])])]),
    ]

    private func write(_ name: String, _ fixture: Fixture, isReadOnly: Bool = false) async throws {
        let view = DynamoDBQueryTabView(state: fixture.state, session: fixture.session, tables: ["customers", "orders"])
            .environment(\.isReadOnlyConnection, isReadOnly)
        try await ViewSnapshot.write("dynamodb-\(name)", size: CGSize(width: 1000, height: 620), view)
        try await ViewSnapshot.write("dynamodb-\(name)-narrow", size: CGSize(width: 440, height: 620), view)
    }

    @Test func pictureOfAQuery() async throws {
        let fixture = Fixture([Fixture.page(Self.items, next: Self.items[2], units: 12.5, read: 100)])
        var filter = DynamoDBReadForm.FilterRow()
        filter.attribute = "total"
        filter.comparison = .between
        filter.type = .number
        filter.text = "10"
        filter.upperText = "500"
        fixture.state.form.filters = [filter]
        fixture.state.form.sortComparison = .greaterOrEqual
        fixture.state.form.sortText = "20261201"
        await fixture.query()
        try await write("query", fixture)
    }

    @Test func pictureOfAScanThatWaits() async throws {
        let fixture = Fixture()
        await fixture.state.loadDetails(of: "orders", on: fixture.session)
        fixture.state.form.isScan = true
        fixture.state.run(on: fixture.session)
        try await write("scan", fixture)
    }

    @Test func pictureOfJSONWithAProblem() async throws {
        let fixture = Fixture()
        await fixture.state.loadDetails(of: "orders", on: fixture.session)
        fixture.state.choose(.json)
        fixture.state.json += "}"
        fixture.state.run(on: fixture.session)
        try await write("json", fixture, isReadOnly: true)
    }

    @Test func pictureOfAnItem() async throws {
        let item = Self.items[1]
        let conflict = Fixture([
            Fixture.page([item], read: 1), Fixture.page([item], read: 1), Fixture.refusal("ConditionalCheckFailedException"),
        ])
        await conflict.query()
        conflict.state.openItem(at: 0)
        let editor = try #require(conflict.state.editor)
        await editor.reread(on: conflict.session)
        editor.text = editor.text.replacingOccurrences(of: "shipped", with: "returned")
        _ = await editor.save(on: conflict.session)
        for (name, width) in [("dynamodb-item", 640.0), ("dynamodb-item-narrow", 460.0)] {
            let sheet = DynamoDBItemSheet(editor: editor, session: conflict.session) { _ in }
            try await ViewSnapshot.write(name, size: CGSize(width: width, height: 480), settle: .milliseconds(600), sheet)
        }
    }
}
