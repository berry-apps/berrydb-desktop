import BerryDriverKit
import BerryGraph
import BerryStore
import SwiftUI
import Testing

@testable import BerryUI

/// Names and descriptions in every state, for a person to look at.
@MainActor
@Suite("Annotation pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct AnnotationPictures {
    private typealias Spot = AnnotationEditor.Spot

    /// The narrowest pane a window can have, and an ordinary one.
    private static let sizes = [("", CGSize(width: 900, height: 720)), ("-narrow", CGSize(width: 320, height: 720))]

    private func write(_ name: String, _ page: ObjectTabState) async throws {
        for (suffix, size) in Self.sizes {
            try await ViewSnapshot.write(
                "names-\(name)\(suffix)", size: size, looks: ViewSnapshot.Look.allCases, settle: .milliseconds(400),
                ObjectTabView(state: page, isConnectionLost: false) { _ in }
            )
        }
    }

    private func named() async throws -> (orders: NamedOrders, page: ObjectTabState, editor: AnnotationEditor) {
        let orders = try NamedOrders()
        orders.setComment("open, paid or sent", of: "status")
        let page = await orders.page(), editor = try #require(page.names)
        let texts: [(Spot, String)] = [
            (Spot(column: nil, field: .displayName), "Purchases"),
            (Spot(column: nil, field: .description), "What a customer ordered, from the basket until it is delivered. Returns are in refunds."),
            (Spot(column: "status", field: .displayName), "State"),
            (Spot(column: "status", field: .description), "How far the order is. A cancelled order keeps the last state."),
            (Spot(column: "total", field: .description), "With tax"),
        ]
        for (spot, text) in texts { await NamedOrders.type(text, at: spot, in: editor) }
        return (orders: orders, page: page, editor: editor)
    }

    /// Nothing may move between this one and `object-overview`.
    @Test func nothing() async throws {
        let page = await (try NamedOrders()).page()
        try await write("nothing", page)
        page.names?.toggleNaming()
        try await write("nothing-naming", page)
    }

    @Test func withNames() async throws {
        let (orders, page, editor) = try await named()
        try await write("shown", page)
        orders.server.change { $0.history = ObjectSamples.history() }
        page.read()
        await page.waitUntilRead()
        try await write("shown-with-a-change", page)
        editor.edit(Spot(column: "status", field: .description))
        try await write("typing", page)
        editor.draft?.text = "How far it is"
        try orders.write("Open, paid or sent", over: "How far the order is. A cancelled order keeps the last state.", at: Spot(column: "status", field: .description))
        editor.save()
        await editor.saving?.value
        try await write("changed-in-another-window", page)
        editor.takeOther()
        try await write("the-other-text-taken", page)
    }

    /// One that a rule made, and a description that says what the database
    /// says.
    @Test func suggested() async throws {
        let orders = try NamedOrders(), key = SchemaObjectKey(orders.object)
        let entry = SchemaAnnotation(
            place: SchemaAnnotation.Place(object: key, column: "customer_id"), field: .description, value: "Who ordered it", state: .suggested,
            source: .rule, changedAt: ObjectSamples.day
        )
        _ = try orders.names.apply(orders.names.merge(AnnotationFile.Contents(engine: .postgres, database: "shop", annotations: [entry])))
        let page = await orders.page(), editor = try #require(page.names)
        await NamedOrders.type(try #require(ObjectSamples.stats.comment), at: Spot(column: nil, field: .description), in: editor)
        try await write("suggested", page)
    }

    @Test func columnsThatCannotBeRead() async throws {
        let (orders, _, _) = try await named()
        orders.server.fail(.detail, with: DriverError.queryFailed(message: "permission denied for table orders", code: nil))
        try await write("columns-not-read", await orders.page())
    }

    // MARK: Questions

    @Test func beforeSomethingGoes() throws {
        let label = AnnotationScreenText.label(.description, of: "orders.status")
        var closing = UnsavedWork(step: .closingTabs, items: [.annotation(label)])
        closing.save = { nil }
        try ViewSnapshot.write("names-question-closing", UnsavedWorkAlert.make(for: closing))
        var contents = ConnectionContents()
        contents.annotations = 42
        var deleting = UnsavedWork(step: .deletingConnection("Shop"), items: [], contents: contents)
        deleting.export = {}
        try ViewSnapshot.write("names-question-deleting-a-connection", UnsavedWorkAlert.make(for: deleting))
    }

    @Test func whoConfirmsAndWhoDid() async throws {
        for (suffix, isChange) in [("", false), ("-changed", true)] {
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            field.stringValue = "An Nguyen"
            try ViewSnapshot.write("names-question-author\(suffix)", AnnotationAlerts.authorAlert(field, isChange: isChange))
        }
        let people = ["An Nguyen", "Binh"]
        let exports = [
            ("", AnnotationExport(people: people)), ("-not-shown", AnnotationExport(people: people, notShown: 3)),
            ("-before-deletion", AnnotationExport(notShown: 3, isBeforeDeletion: true)),
            ("-row-values", AnnotationExport(people: people, withRowValues: 2, notShown: 3, isBeforeDeletion: true, database: "shop")),
        ]
        for (suffix, export) in exports {
            let authors = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            let rowValues = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            let notShown = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            let alert = AnnotationAlerts.exportAlert(export, authors: authors, rowValues: rowValues, notShown: notShown)
            try ViewSnapshot.write("names-question-export\(suffix)", alert)
        }
        let notes = [("", nil), ("-not-checked", AnnotationScreenText.standingNotKnown)] as [(String, String?)]
        for (suffix, note) in notes {
            let mark = ConfirmationMark(Self.entry("How far the order is", "orders", "status", author: "Binh"), of: "status", note: note)
            try await ViewSnapshot.write("names-who-confirmed\(suffix)", size: CGSize(width: 340, height: 180), mark.panel)
        }
    }

    @Test func outOfDate() async throws {
        let (orders, page, _) = try await named()
        orders.server.change {
            $0.detail = ObjectSamples.detail("orders", [ObjectSamples.column("id", "bigint", isKey: true), ObjectSamples.column("status", "integer")])
        }
        page.read()
        await page.waitUntilRead()
        try await write("out-of-date", page)
        try orders.giveAway("status")
        await page.names?.load()
        try await write("of-a-dropped-column", page)
    }

    @Test func notices() async throws {
        let (orders, _, _) = try await named()
        try orders.moveConnection()
        orders.offer = AnnotationEditor.Offer(database: "shop_old", count: 42)
        orders.server.fail(.rules, with: DriverError.queryFailed(message: "permission denied for table orders", code: nil))
        try await write("notices", await orders.page())
        // One at a time, so this one comes when the other is answered.
        orders.offer = nil
        try await write("notices-elsewhere", await orders.page())
    }

    // MARK: Sheets

    private static func entry(_ value: String, _ table: String, _ column: String? = nil, author: String?) -> SchemaAnnotation {
        SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(database: "public", name: table, kind: "table"), column: column),
            field: .description, value: value, state: .confirmed, source: .person, author: author, changedAt: ObjectSamples.day
        )
    }

    private func writeSheet(_ name: String, _ view: some View) async throws {
        try await ViewSnapshot.write(
            "names-\(name)", size: CGSize(width: 520, height: 640), looks: ViewSnapshot.Look.allCases, settle: .milliseconds(400), view
        )
    }

    @Test func anImportWithAConflict() async throws {
        let (orders, _, _) = try await named(), names = orders.names
        let file = AnnotationFile.Contents(engine: .postgres, database: "shop", annotations: [
            Self.entry("The state of the order: open, paid, sent or cancelled", "orders", "status", author: "Binh"),
            Self.entry("Without tax", "orders", "total", author: nil), Self.entry("Who buys", "customers", author: "Binh"),
            Self.entry("Notes of the first shop", "old_notes", author: "Binh"),
        ])
        let snapshot = SchemaSnapshot(
            engine: .postgres, version: "17.2", readAt: ObjectSamples.day, schemas: ["public"],
            objects: ["orders", "customers"].map {
                SchemaSnapshot.Object(key: SchemaObjectKey(database: "public", name: $0, kind: "table"), definition: nil, rules: nil)
            }
        )
        var work = AnnotationImport.Work()
        work.read = { file }
        work.merge = { (merge: try names.merge($0, in: snapshot), basis: .tables(recorded: nil)) }
        work.apply = { try names.apply($0) }
        var placing = AnnotationPlacing.Work()
        placing.find = {
            let texts = try names.all().filter { $0.place.object.name == "old_notes" }
            let target = SchemaAnnotation.Place(object: SchemaObjectKey(database: "public", name: "customers", kind: "table"))
            let old = Self.entry("Bills of the first shop", "invoices", author: "Binh")
            let rows = texts.map {
                AnnotationPlacing.Row(place: $0.place, texts: [$0], target: target, because: AnnotationScreenText.proposal(.similarName))
            }
            return AnnotationPlacing.Found(
                rows: rows + [.init(place: old.place, in: "shop_old", texts: [old])], basis: .tables(recorded: ObjectSamples.day)
            )
        }
        let model = AnnotationImport(
            source: L("the file “\("shop.berrynames.json")”"), otherSide: L("From the file"), destination: "Shop · shop", work: work,
            placing: AnnotationPlacing(work: placing)
        )
        await model.load()
        try await writeSheet("import-conflict", AnnotationImportSheet(model: model) {})
        model.chooseAll(theirs: true)
        model.save()
        await model.saving?.value
        try await writeSheet("import-done", AnnotationImportSheet(model: model) {})
        try await writeSheet("without-a-place", AnnotationPlacingSheet(model: model.placing) {})
    }
}
