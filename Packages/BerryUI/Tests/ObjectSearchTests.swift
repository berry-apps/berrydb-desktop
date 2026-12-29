import AppKit
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

@Suite("The search of the sidebar and of Quick Open", .oneKeyboard)
struct ObjectSearchTests {
    private static let legacy = SchemaObject(kind: .table, name: "T0471", database: "sales")
    private static let lines = SchemaObject(kind: .table, name: "DON_HANG_LINES", database: "sales")
    private static let resume = SchemaObject(kind: .view, name: "Résumé", database: "hr")
    private static let objects = [legacy, lines, resume]

    private func entry(
        _ value: String, for object: SchemaObject = Self.legacy, column: String? = nil, field: SchemaAnnotation.Field = .displayName,
        state: SchemaAnnotation.State = .confirmed, source: SchemaAnnotation.Source = .person
    ) -> SchemaAnnotation {
        SchemaAnnotation(
            place: SchemaAnnotation.Place(object: SchemaObjectKey(object), column: column), field: field, value: value, state: state,
            source: source, changedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private func search(_ entries: [SchemaAnnotation], engine: SchemaSnapshot.Engine = .postgres) -> ObjectSearch {
        ObjectSearch(Self.objects, given: ObjectSearch.givenNames(in: entries, of: Self.objects, engine: engine, collation: nil))
    }

    private func names(_ typed: String, in search: ObjectSearch, withSchema: Bool = false) -> [String] {
        search.found(typed, in: Self.objects, withSchema: withSchema).map(\.name)
    }

    @Test(arguments: ["don hang", "ĐƠN HÀNG", "Đơn hàng", "đơn HANG", "\u{110}o\u{31B}n ha\u{300}ng"])
    func caseAndAccentsDoNotMatterInAGivenName(typed: String) {
        #expect(search([entry("Đơn hàng")]).found(typed, in: [Self.legacy, Self.resume], withSchema: false) == [Self.legacy])
    }

    @Test func aBlankAndAnUnderscoreCountAlike() {
        #expect(names("don hang", in: search([entry("Đơn hàng")])) == ["DON_HANG_LINES", "T0471"])
        #expect(names("đơn_hàng", in: search([entry("Đơn hàng")])) == ["DON_HANG_LINES", "T0471"])
        #expect(names("sales.don hang", in: ObjectSearch(Self.objects), withSchema: true) == ["DON_HANG_LINES"])
        #expect(names("donhang", in: ObjectSearch(Self.objects)).isEmpty)
        // The one that is spelled as it was typed is what Return opens.
        let tables = ["DON_HANG", "DON HANG", "Đơn_hàng"].map { SchemaObject(kind: .table, name: $0) }
        func spelled(_ typed: String) -> [String] { ObjectSearch(tables).found(typed, in: tables, withSchema: false).map(\.name) }
        #expect(spelled("don hang") == ["DON HANG", "DON_HANG", "Đơn_hàng"])
        #expect(spelled("don_hang") == ["DON_HANG", "DON HANG", "Đơn_hàng"])
        #expect(spelled("đơn_hàng") == ["Đơn_hàng", "DON_HANG", "DON HANG"])
    }

    @Test func caseAndAccentsDoNotMatterInTheNameOfTheDatabase() {
        #expect(names("resume", in: ObjectSearch(Self.objects)) == ["Résumé"])
        #expect(names("t0471", in: ObjectSearch(Self.objects)) == ["T0471"])
        #expect(["Łódź", "Søren", "Straße", "日本語"].map(\.foldedForSearch) == ["lodz", "soren", "strasse", "日本語"])
    }

    /// The dotless i is a letter of its own, and its capital is the ASCII one.
    @Test func theLanguageOfTheSystemDoesNotMatter() {
        #expect(["IRMAK", "ırmak", "Irmak", "İRMAK", "irmak"].map(\.foldedForSearch).allSatisfy { $0 == "irmak" })
        let tables = ["IRMAK", "KAYIT"].map { SchemaObject(kind: .table, name: $0) }
        #expect(ObjectSearch(tables).found("ırmak", in: tables, withSchema: false) == [tables[0]])
        #expect(ObjectSearch(tables).found("kayıt", in: tables, withSchema: false) == [tables[1]])
    }

    /// The first one is what Return opens.
    @Test func theSameLettersComeFirst() {
        let tables = ["DON_VI", "Đơn_giá", "Résumé", "resume"].map { SchemaObject(kind: .table, name: $0, database: "sales") }
        func names(_ typed: String, withSchema: Bool = false) -> [String] {
            ObjectSearch(tables).found(typed, in: tables, withSchema: withSchema).map(\.name)
        }
        #expect(names("đơn") == ["Đơn_giá", "DON_VI"])
        #expect(names("ĐƠN") == ["Đơn_giá", "DON_VI"])
        #expect(names("don") == ["DON_VI", "Đơn_giá"])
        #expect(names("résumé") == ["Résumé", "resume"])
        #expect(names("resume") == ["resume", "Résumé"])
        #expect(names("sales.đơn", withSchema: true) == ["Đơn_giá", "DON_VI"])
    }

    @Test func theNameOfTheDatabaseComesFirst() {
        let found = search([entry("Lines of an order"), entry("Lines, by person", for: Self.resume)])
        #expect(names("lines", in: found) == ["DON_HANG_LINES", "T0471", "Résumé"])
        // One that has it in both names is there once.
        #expect(names("lines", in: search([entry("Lines", for: Self.lines)])) == ["DON_HANG_LINES"])
    }

    @Test func aSchemaIsSearchedWhereItIsAskedFor() {
        let found = ObjectSearch(Self.objects)
        #expect(names("sales.t0", in: found, withSchema: true) == ["T0471"])
        #expect(names("sales", in: found, withSchema: true) == ["T0471", "DON_HANG_LINES"])
        #expect(names("sales", in: found).isEmpty)
    }

    @Test func nothingTypedLeavesTheListAsItIs() {
        #expect(names("  ", in: search([entry("Orders", for: Self.resume)])) == Self.objects.map(\.name))
    }

    /// A list that was not prepared, such as that of a past schema.
    @Test func objectsThatAreNotKnownAreFoundToo() {
        #expect(names("resume", in: ObjectSearch()) == ["Résumé"])
    }

    @Test func onlyANameThatSomebodyStandsBehindCounts() {
        let later = SchemaAnnotation.State(rawValue: "approved")
        let counting = [entry("Orders"), entry("Orders", source: .rule), entry("Orders", state: later)]
        #expect(counting.allSatisfy { search([$0]).givenName(of: Self.legacy) == "Orders" })
        let others = [
            entry("Orders", state: .suggested, source: .rule), entry("Orders", state: .suggested, source: .assistant),
            // Its table lost the name to another one.
            entry("Orders", state: .suggested, source: .person), entry("Orders", state: later, source: .rule),
            entry("Orders", field: .description), entry("Orders", column: "id"), entry(""),
        ]
        for other in others { #expect(search([other]).givenName(of: Self.legacy) == nil, "\(other)") }
    }

    /// The store has the name as it was written when the table was named.
    @Test func aTableIsFoundInTheSpellingOfTheServer() {
        let shouted = SchemaObject(kind: .table, name: "t0471", database: "sales")
        #expect(search([entry("Orders", for: shouted)], engine: .sqlite).givenName(of: Self.legacy) == "Orders")
        #expect(search([entry("Orders", for: shouted)], engine: .postgres).givenName(of: Self.legacy) == nil)
    }

    @Test func aRowSpeaksBothNames() {
        let named = search([entry("Đơn hàng")])
        #expect(named.spokenName(of: Self.legacy) == "T0471, Đơn hàng")
        #expect(named.spokenName(of: Self.lines) == "DON_HANG_LINES")
        #expect(named.tooltip(of: Self.legacy) == "T0471, Đơn hàng" && named.tooltip(of: Self.lines).isEmpty)
    }

    /// How often the server was asked, and what is then shown for `T0471`.
    private struct Reading: Equatable {
        let asked: Int
        let name: String?
    }

    @MainActor private final class Questions { var count = 0 }

    @MainActor private func reading(
        _ written: String, engine: SchemaSnapshot.Engine = .sqlserver, known: String? = nil, answer: String? = nil
    ) async throws -> Reading {
        let store = try BerryStore(path: ":memory:"), profile = ConnectionProfile(driverID: "sqlserver", name: "Shop")
        try store.save(profile)
        let table = SchemaObjectKey(database: "sales", name: written, kind: "table")
        let edit = SchemaAnnotations.Edit(place: SchemaAnnotation.Place(object: table), field: .displayName, value: "Orders", former: nil)
        let names = SchemaAnnotations(store: store, profileID: profile.id, catalog: "shop", engine: engine)
        #expect(try names.confirm([edit], by: nil, seen: [:], at: Date()).isEmpty)
        let questions = Questions()
        let reader = GivenNamesReader(store: store, profileID: profile.id, catalog: "shop", engine: engine, objects: Self.objects)
        let shown = try await reader.names(collation: known) {
            questions.count += 1
            return answer
        }
        return Reading(asked: questions.count, name: shown[Self.legacy]?.text)
    }

    @MainActor @Test func aServerIsAskedOnlyWhereCaseDecides() async throws {
        #expect(try await reading("T0471") == Reading(asked: 0, name: "Orders"))
        #expect(try await reading("gone") == Reading(asked: 0, name: nil))
        #expect(try await reading("t0471", answer: "Latin1_General_CI_AS") == Reading(asked: 1, name: "Orders"))
        #expect(try await reading("t0471", answer: "Latin1_General_CS_AS") == Reading(asked: 1, name: nil))
        #expect(try await reading("t0471", known: "Latin1_General_CI_AS") == Reading(asked: 0, name: "Orders"))
        #expect(try await reading("t0471", known: "Latin1_General_CS_AS") == Reading(asked: 0, name: nil))
        #expect(try await reading("t0471", engine: .postgres) == Reading(asked: 0, name: nil))
        // As in production, where there is no answer.
        #expect(try await reading("t0471") == Reading(asked: 1, name: nil))
    }

    /// Each letter that is typed filters the lists more than once. The bounds
    /// are far above what it takes, for a machine under load.
    @Test(arguments: [0, 5000])
    func twentyThousandTablesAreFilteredQuickly(named: Int) {
        let objects = (0..<20_000).map { SchemaObject(kind: .table, name: "T\($0)_ORDERS", database: "sales", catalog: "shop") }
        let entries = objects.prefix(named).map { entry("Đơn hàng \($0.name.dropFirst())", for: $0) }
        let clock = ContinuousClock()
        var search = ObjectSearch()
        let prepared = clock.measure {
            search = ObjectSearch(objects, given: ObjectSearch.givenNames(in: entries, of: objects, engine: .postgres, collation: nil))
        }
        #expect(prepared < .seconds(2), "\(prepared)")
        for (typed, count) in [("o", 20_000), ("hang", named), ("nothing", 0)] {
            var found = 0
            let took = clock.measure { found = search.found(typed, in: objects, withSchema: true).count }
            #expect(found == count)
            #expect(took < .seconds(1), "\(typed): \(took)")
        }
    }
}

/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Given names in the lists of a window", .serialized, .oneKeyboard)
struct GivenNamesTests {
    private func name(_ value: String, over former: String? = nil, in workspace: WorkspaceViewModel) async throws {
        let listed = try #require(workspace.objects.first { $0.name == "t" })
        let table = SchemaAnnotation.Place(object: SchemaObjectKey(listed))
        let edit = SchemaAnnotations.Edit(place: table, field: .displayName, value: value, former: former)
        let conflicts = try await workspace.changeAnnotations { try $0.confirm([edit], by: nil, seen: [:], at: Date()) }
        #expect(conflicts?.isEmpty == true)
    }

    private func shown(in workspace: WorkspaceViewModel) async throws -> String? {
        await workspace.givenNamesReading?.value
        return workspace.nameSearch.givenName(of: try #require(workspace.objects.first { $0.name == "t" }))
    }

    @Test func aChangedNameIsReadAgainAndAnUnchangedListIsNot() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            #expect(try await shown(in: workspace) == nil && workspace.nameSearch.given.isEmpty)
            let first = try #require(workspace.givenNamesReading)
            try await workspace.refreshObjects()
            #expect(workspace.givenNamesReading == first)

            try await name("Đơn hàng", in: workspace)
            #expect(try await shown(in: workspace) == "Đơn hàng")
            #expect(workspace.nameSearch.found("don hang", in: workspace.objects, withSchema: true).map(\.name) == ["t"])
            let second = workspace.givenNamesReading
            #expect(second != first)
            try await workspace.refreshObjects()
            #expect(workspace.givenNamesReading == second)

            try await name("", over: "Đơn hàng", in: workspace)
            #expect(try await shown(in: workspace) == nil)
        }
    }

    @Test func theNamesOfOneConnectionAreNotThoseOfTheNext() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            let shop = try await fixture.profile("shop"), other = try await fixture.profile("other")
            try await fixture.connect(shop)
            try await name("Orders", in: workspace)
            #expect(try await shown(in: workspace) == "Orders")
            // Both have a table of this name.
            try await fixture.connect(other)
            #expect(try await shown(in: workspace) == nil)
            try await fixture.connect(shop)
            #expect(try await shown(in: workspace) == "Orders")
            workspace.disconnect()
            #expect(workspace.nameSearch.given.isEmpty && workspace.givenNamesReading == nil)
        }
    }
}

/// For a person to look at.
@MainActor
@Suite("Given name pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct GivenNamePictures {
    private static let names = [
        ("T0471", "Đơn hàng"), ("T0472", "Đơn hàng của những khách hàng đã ngừng hợp đồng trước năm nay"),
        ("DON_HANG_LOG", nil), ("CUSTOMER_CONTACT_ADDRESSES_ARCHIVE", "Địa chỉ cũ"), ("T0500", nil),
    ] as [(String, String?)]

    private func withNames(_ body: (WorkspaceViewModel) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let connection = try #require(workspace.session?.connection)
            for (table, _) in Self.names {
                for try await _ in connection.execute("CREATE TABLE \(table) (id INTEGER PRIMARY KEY)") {}
            }
            try await workspace.refreshObjects()
            let edits = try Self.names.compactMap { table, name -> SchemaAnnotations.Edit? in
                guard let name else { return nil }
                let listed = try #require(workspace.objects.first { $0.name == table })
                let place = SchemaAnnotation.Place(object: SchemaObjectKey(listed))
                return SchemaAnnotations.Edit(place: place, field: .displayName, value: name, former: nil)
            }
            _ = try await workspace.changeAnnotations { try $0.confirm(edits, by: nil, seen: [:], at: Date()) }
            await workspace.givenNamesReading?.value
            try await body(workspace)
        }
    }

    /// From a row with room for one name to one with room for both.
    @Test func aRowThatGetsWider() async throws {
        let rows = VStack(alignment: .leading, spacing: 6) {
            ForEach([80, 100, 104, 140, 220, 360] as [CGFloat], id: \.self) { width in
                ForEach(Self.names.indices, id: \.self) { index in
                    HStack(spacing: 0) {
                        ObjectNameText(name: Self.names[index].0, given: Self.names[index].1)
                        Spacer(minLength: 0)
                    }
                    .frame(width: width).border(.separator)
                }
            }
        }
        .padding()
        try await ViewSnapshot.write("given-names-rows", size: CGSize(width: 400, height: 760), rows)
    }

    private func enter(_ text: String, in host: NSView) async throws {
        guard !text.isEmpty else { return }
        try ViewSnapshot.editor(in: host).insertText(text, replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test(arguments: [("all", ""), ("filtered", "don hang")])
    func sidebarAndQuickOpen(name: String, typed: String) async throws {
        try await withNames { viewModel in
            let (workspace, window) = try WorkspacePanes.openSmallestWindow(viewModel)
            defer {
                window.contentViewController = nil
                window.orderOut(nil)
            }
            try await ViewSnapshot.write(
                "given-names-sidebar-\(name)", size: WorkspaceView.minimumSize, settle: .milliseconds(400),
                prepare: { try await enter(typed, in: $0) }, workspace
            )
            let quickOpen = QuickOpenView(
                objects: viewModel.objects, collections: [], search: viewModel.nameSearch, onSelect: { _ in }, onCancel: {}
            )
            try await ViewSnapshot.write(
                "given-names-quick-open-\(name)", size: CGSize(width: 420, height: 260), prepare: { try await enter(typed, in: $0) }, quickOpen
            )
        }
    }
}
