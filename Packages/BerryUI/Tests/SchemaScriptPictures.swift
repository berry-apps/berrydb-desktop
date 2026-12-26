import BerryDriverKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// Every state of the script for schema differences, for a person to look at.
@MainActor
@Suite("Schema script pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaScriptPictures {
    private static let wide = CGSize(width: 1_100, height: 600)
    private static let narrow = CGSize(width: 620, height: 420)

    private func ready(_ target: ScriptTarget, gentle: Bool = false) async throws -> SchemaScriptModel {
        let model = try target.model(editor: { { _ in } })
        await model.appear()
        try await settled(model)
        if gentle {
            model.isGentle = true
            try await settled(model)
        }
        return model
    }

    private func settled(_ model: SchemaScriptModel) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while model.phase != .done {
            guard ContinuousClock.now < deadline else {
                Issue.record("the script was not written")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func write(_ name: String, _ model: SchemaScriptModel) async throws {
        for (suffix, size) in [("", Self.wide), ("-narrow", Self.narrow)] {
            let view = SchemaScriptView(model: model, compareAgain: {}).scrollsSideways(under: 620)
            try await ViewSnapshot.write("script\(suffix)-\(name)", size: size, settle: .milliseconds(400), view)
        }
    }

    @Test func everyState() async throws {
        try await write("usual", ready(.shops()))
        try await write("gentle", ready(.shops(), gentle: true))

        let deleting = try await ready(.shops())
        for item in deleting.groups.flatMap(\.items) where item.deletesData { deleting.set(item, isChosen: true) }
        try await settled(deleting)
        try await write("deleting", deleting)
        deleting.showsWayBack = true
        try await write("way-back", deleting)

        let empty = try await ready(.shops())
        empty.chooseNone()
        try await write("nothing", empty)

        let order = ScriptTarget(
            [ComparedShops.table("orders", [("id", "bigint"), ("total", "bigint")])], [ComparedShops.table("orders", [("total", "bigint"), ("id", "bigint")])]
        )
        try await write("no-statement", ready(order))

        let changed = ScriptTarget.shops()
        let outdated = try await ready(changed)
        changed.objects = []
        await outdated.checkTarget()
        try await write("outdated", outdated)

        let away = ScriptTarget.shops()
        away.error = DriverError.connectionLost("The server closed the connection.")
        let failed = try away.model()
        try await write("failed", failed)
    }
}
