import AppKit
import SwiftUI
import Testing
@testable import BerryUI

/// A folder like the one in an app bundle. `Fixtures/Acknowledgements` is
/// written by `scripts/third-party/generate-notices.py`; the script's own
/// tests compare the two (`test_app_fixture_is_what_the_script_writes`).
private enum Fixture {
    static func generated() throws -> AcknowledgementsFolder {
        AcknowledgementsFolder(url: try #require(
            Bundle.module.url(forResource: "Acknowledgements", withExtension: nil, subdirectory: "Fixtures")))
    }

    static func component(
        _ id: String, name: String? = nil, version: String? = nil, spdx: String = "MIT", parent: String? = nil, paths: [String] = []
    ) -> [String: Any] {
        var component: [String: Any] = [
            "id": id, "name": name ?? id, "kind": "swiftpm", "spdx": spdx, "url": "https://example.invalid/\(id)",
            "texts": paths.map { ["role": "license", "path": $0, "sha256": ""] },
        ]
        component["version"] = version
        component["parent"] = parent
        return component
    }

    static func index(_ components: [[String: Any]], schemaVersion: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": schemaVersion, "variant": "appstore", "components": components])
    }

    /// Runs `body` with an `Acknowledgements` folder that holds `index` and
    /// the given files, and removes it afterwards.
    @MainActor
    static func withFolder(
        index: Data?, files: [String: String] = [:], _ body: (AcknowledgementsFolder) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("berrydb-ack-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("Acknowledgements", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("licenses"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try index?.write(to: folder.appendingPathComponent("Acknowledgements.json"))
        for (path, content) in files {
            try Data(content.utf8).write(to: folder.appendingPathComponent(path))
        }
        try await body(AcknowledgementsFolder(url: folder))
    }
}

@Suite("Acknowledgements index")
struct AcknowledgementsIndexTests {
    @Test func decodesGeneratedIndex() throws {
        let folder = try Fixture.generated()
        let components = try folder.index().components
        #expect(Set(components.map(\.id)) == [
            "alpha", "alpha/widget", "alpha/part", "sparkle", "freetds", "mermaid", "npm/dompurify@3.4.12", "npm/lodash-es@4.18.1",
        ])

        let freetds = try #require(components.first { $0.id == "freetds" })
        #expect(freetds.name == "FreeTDS")
        #expect(freetds.version == "1.6.5")
        #expect(freetds.spdx == "LGPL-2.0-or-later")
        #expect(freetds.url == "https://www.freetds.org/")
        #expect(freetds.copyright == ["Copyright (C) 1998 Brian Bruns"])
        #expect(freetds.sourceOffer == "https://www.freetds.org/files/stable/freetds-1.6.5.tar.bz2")
        #expect(freetds.texts.map(\.role) == ["license", "notice"])

        let alpha = try #require(components.first { $0.id == "alpha" })
        #expect(alpha.upstream == "https://github.com/original/alpha")
        #expect(alpha.revision?.count == 40)

        let part = try #require(components.first { $0.id == "alpha/part" })
        #expect(part.parent == "alpha")
        #expect(part.version == nil)

        for component in components {
            #expect(!component.texts.isEmpty, "\(component.id)")
            for text in component.texts {
                #expect(try !folder.text(at: text.path).isEmpty, "\(text.path)")
            }
        }
    }

    /// The texts are shown as they are, so nothing is trimmed or replaced.
    @Test func readsATextUnchanged() throws {
        let folder = try Fixture.generated()
        let path = "licenses/NOTICE-FreeTDS.txt"
        let expected = try Data(contentsOf: folder.url.appendingPathComponent(path))
        #expect(try Data(folder.text(at: path).utf8) == expected)
    }

    /// A build run without packaging has no folder, and a damaged one must
    /// not end the app or show a partial list.
    @MainActor
    @Test func missingIndexYieldsUnavailableState() async throws {
        for folder in [nil, AcknowledgementsFolder(url: URL(fileURLWithPath: "/nonexistent/Acknowledgements"))] {
            let model = AcknowledgementsViewModel(folder: folder)
            await model.load()
            #expect(model.state == .unavailable)
            #expect(model.items.isEmpty)
        }
        let damaged: [Data?] = [
            nil,
            Data(),
            Data("{\"schemaVersion\": 1, \"components\": [".utf8),
            Data("[]".utf8),
            Data("{\"schemaVersion\": 1, \"components\": [{\"id\": \"a\"}]}".utf8),
            try Fixture.index([]),
            try Fixture.index([Fixture.component("a")], schemaVersion: 2),
        ]
        for index in damaged {
            try await Fixture.withFolder(index: index) { folder in
                let model = AcknowledgementsViewModel(folder: folder)
                await model.load()
                #expect(model.state == .unavailable, "\(index.map { String(decoding: $0, as: UTF8.self) } ?? "no index")")
                #expect(model.items.isEmpty)
            }
        }
    }

    /// The index names every file the window reads, so a name must not lead
    /// out of the folder of the license texts.
    @Test(arguments: [
        "", "licenses", "licenses/", "licenses/.", "licenses/..", "../secret.txt", "licenses/../../secret.txt", "/etc/hosts",
        "licenses//etc/hosts", "licenses/more/a.txt", "Acknowledgements.json", "licenses/link.txt", "other/a.txt",
    ])
    @MainActor
    func rejectsAPathOutsideTheLicenses(path: String) async throws {
        try await Fixture.withFolder(index: nil, files: ["licenses/a@1+b.txt": "inside", "../secret.txt": "outside"]) { folder in
            try FileManager.default.createDirectory(at: folder.url.appendingPathComponent("licenses/more"), withIntermediateDirectories: true)
            try Data("nested".utf8).write(to: folder.url.appendingPathComponent("licenses/more/a.txt"))
            try FileManager.default.createSymbolicLink(
                at: folder.url.appendingPathComponent("licenses/link.txt"),
                withDestinationURL: folder.url.deletingLastPathComponent().appendingPathComponent("secret.txt"))
            #expect(throws: AcknowledgementsFolder.ReadError.pathNotAllowed(path)) { try folder.text(at: path) }
            #expect(try folder.text(at: "licenses/a@1+b.txt") == "inside")
        }
    }
}

@MainActor
@Suite("Acknowledgements view model")
struct AcknowledgementsViewModelTests {
    @Test func listsEveryComponentOfTheIndexByName() async throws {
        let folder = try Fixture.generated()
        let model = AcknowledgementsViewModel(folder: folder)
        #expect(model.state == .loading)
        await model.load()
        #expect(model.state == .available)
        #expect(model.matches.map(\.component.name) == [
            "Alpha", "dompurify", "FreeTDS", "lodash-es", "Mermaid", "part", "Sparkle", "widget",
        ])
        #expect(try model.items.count == folder.index().components.count)
        #expect(model.items.first { $0.id == "alpha/widget" }?.parentName == "Alpha")
        #expect(model.items.first { $0.id == "alpha" }?.parentName == nil)
        #expect(model.selectedItem?.id == "alpha")
    }

    @Test func leadingSignsDoNotDecideTheOrder() async throws {
        let components = ["b", "@scope/a", "_Array", "C", "1st"].map { Fixture.component($0) }
        try await Fixture.withFolder(index: Fixture.index(components)) { folder in
            let model = AcknowledgementsViewModel(folder: folder)
            await model.load()
            #expect(model.items.map(\.id) == ["1st", "_Array", "b", "C", "@scope/a"])
        }
    }

    /// Two components with one `id` are a mistake of the index, not a reason
    /// to end the app.
    @Test func repeatedIDsAreListedOnce() async throws {
        try await Fixture.withFolder(index: Fixture.index([Fixture.component("a"), Fixture.component("a"), Fixture.component("b", parent: "a")])) { folder in
            let model = AcknowledgementsViewModel(folder: folder)
            await model.load()
            #expect(model.items.map(\.id) == ["a", "b"])
        }
    }

    @Test func searchFiltersByNameAndLicense() async throws {
        let model = AcknowledgementsViewModel(folder: try Fixture.generated())
        await model.load()
        model.search = "FREE"
        #expect(model.matches.map(\.id) == ["freetds"])
        model.search = " mit "
        #expect(model.matches.map(\.id) == ["alpha", "alpha/part", "sparkle"])
        model.search = "lgpl"
        #expect(model.matches.map(\.id) == ["freetds"])
        model.search = "nothing has this name"
        #expect(model.matches.isEmpty)
        #expect(model.selectedItem?.id == "alpha", "a search does not close the text being read")
        model.search = "  "
        #expect(model.matches.count == model.items.count)
    }

    @Test func textsAreReadForTheSelectedComponentOnly() async throws {
        let folder = try Fixture.generated()
        let model = AcknowledgementsViewModel(folder: folder)
        await model.load()
        #expect(model.texts == nil)

        model.selection = "freetds"
        await model.loadTexts()
        #expect(model.texts == [
            .init(role: "license", content: "The LGPL text\n"),
            .init(role: "notice", content: try folder.text(at: "licenses/NOTICE-FreeTDS.txt")),
        ])

        model.selection = nil
        await model.loadTexts()
        #expect(model.texts == nil)
    }

    /// The text of the component selected before must not stand under the
    /// name of the one selected now, also when its read ends last.
    @Test func aLateReadDoesNotReplaceTheTextsOfTheSelection() async throws {
        let model = AcknowledgementsViewModel(folder: try Fixture.generated())
        await model.load()
        model.selection = "freetds"
        let first = Task { await model.loadTexts() }
        await Task.yield()
        model.selection = "sparkle"
        #expect(model.texts == nil)
        await first.value
        // The two texts of FreeTDS were read, and dropped.
        #expect(model.texts?.count != 2)
        await model.loadTexts()
        #expect(model.texts?.count == 1)
        #expect(model.texts?.first?.content?.contains("Sparkle Maker") == true)
    }

    @Test func anUnreadableTextIsReported() async throws {
        let component = Fixture.component("a", paths: ["licenses/missing.txt", "../Acknowledgements.json", "licenses/a.txt"])
        try await Fixture.withFolder(index: Fixture.index([component]), files: ["licenses/a.txt": "text"]) { folder in
            let model = AcknowledgementsViewModel(folder: folder)
            await model.load()
            await model.loadTexts()
            #expect(model.texts?.map(\.content) == [nil, nil, "text"])
        }
    }
}

@MainActor
@Suite("License text view")
struct LicenseTextViewTests {
    private func textView(in view: NSView) -> NSTextView? {
        (view as? NSTextView) ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
    }

    /// The text can be copied, cannot be changed, and gets the height of all
    /// its lines, wrapped ones included: a scroll view would cut the rest.
    @Test func showsTheWholeTextAsItIs() throws {
        let text = "    <b>Indented</b>\n\n" + String(repeating: "word ", count: 200) + "\n%@ **end**\n"
        let hosting = NSHostingView(rootView: LicenseTextView(text: text).frame(width: 300).fixedSize(horizontal: false, vertical: true))
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        let view = try #require(textView(in: hosting))
        #expect(view.string == text)
        #expect(view.isSelectable)
        #expect(!view.isEditable)

        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        layout.ensureLayout(for: container)
        let lineHeight = layout.defaultLineHeight(for: try #require(view.font))
        #expect(layout.usedRect(for: container).height > 10 * lineHeight)
        #expect(view.frame.height >= layout.usedRect(for: container).height)
        #expect(view.frame.width == 300)
    }

    /// SwiftUI places what is below the text, and lets it be clicked, by the
    /// height it was told, so that height has to follow the text's width.
    @Test func takesTheHeightOfItsTextAtEveryWidth() throws {
        let text = String(repeating: "word ", count: 200)
        func content(width: CGFloat) -> some View {
            LicenseTextView(text: text).frame(width: width).fixedSize(horizontal: false, vertical: true)
        }
        let hosting = NSHostingView(rootView: content(width: 300))
        var heights: [CGFloat] = []
        for width in [300, 200, 400] as [CGFloat] {
            hosting.rootView = content(width: width)
            let size = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            let view = try #require(textView(in: hosting))
            let layout = try #require(view.layoutManager)
            let used = layout.usedRect(for: try #require(view.textContainer)).height
            #expect(used > 0)
            #expect(size.height >= used, "width \(width)")
            #expect(view.frame.height >= used, "width \(width)")
            #expect(view.frame.origin == .zero, "width \(width)")
            heights.append(size.height)
        }
        #expect(heights[1] > heights[0])
        #expect(heights[2] < heights[0])
    }
}

@MainActor
@Suite("Scrolling a page by keys")
struct PageScrollerTests {
    @Test func keysMoveWithinTheText() {
        let scroller = PageScroller()
        scroller.extent = .init(offset: 100, page: 500, end: 700)
        #expect(scroller.target(of: .space) == 560)
        #expect(scroller.target(of: .pageDown) == 560)
        #expect(scroller.target(of: .space, shift: true) == 0)
        #expect(scroller.target(of: .pageUp) == 0)
        #expect(scroller.target(of: .downArrow) == 140)
        #expect(scroller.target(of: .upArrow) == 60)
        #expect(scroller.target(of: .home) == 0)
        #expect(scroller.target(of: .end) == 700)
        #expect(scroller.target(of: .tab) == nil)
        scroller.extent.offset = 690
        #expect(scroller.target(of: .space) == 700)
    }

    /// A text shorter than the window has nowhere to go.
    @Test func aShortTextStays() {
        let scroller = PageScroller()
        scroller.extent = .init(offset: 0, page: 500, end: 0)
        for key in PageScroller.keys { #expect(scroller.target(of: key) == 0) }
    }

    @Observable
    @MainActor
    final class Rows {
        struct End: Hashable {
            let row: Int
            let isFound: Bool?
        }

        var count = 10
        /// Of most rows before the wanted one.
        var height: CGFloat = 20
        /// Runs once the wanted row was in sight for the first time.
        var onSight: (() -> Void)?
        var wanted: Int? = 200
        var wantedHeight: CGFloat = 20
        var anchor: UnitPoint? = .center
        var ends: [End] = []
    }

    /// On its way to the wanted row from the first moment.
    private struct RowsPage: View {
        let rows: Rows
        let scroller: PageScroller

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<rows.count, id: \.self) { row in
                            Text(verbatim: "\(row)").frame(height: row == rows.wanted ? rows.wantedHeight : row < 10 ? 120 : row < 190 ? rows.height : 20)
                                .background { if row == rows.wanted { ViewSnapshot.Marker() } }
                                .comesIntoSight(as: row, of: scroller)
                                .onGeometryChange(for: Bool.self) { view in
                                    view.bounds(of: .scrollView).map { $0.minY <= 0 && $0.maxY >= view.size.height } ?? false
                                } action: { isInSight in
                                    guard isInSight, row == rows.wanted, let onSight = rows.onSight else { return }
                                    rows.onSight = nil
                                    onSight()
                                }
                        }
                    }
                }
                .scrolledByKeys(scroller)
                .task(id: rows.wanted) {
                    guard let row = rows.wanted else { return }
                    let isFound = await scroller.bring(row, anchor: rows.anchor, by: proxy)
                    rows.ends.append(Rows.End(row: row, isFound: isFound))
                }
            }
        }
    }

    /// The first step leads nowhere whatever SwiftUI guesses, since the row is
    /// not there yet. So one step is not enough.
    @Test(arguments: [1, 20]) func aRowThatIsNotThereYetIsFoundByTheNextStep(most: Int) async throws {
        let rows = Rows(), scroller = PageScroller(most: most)
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty || scroller.steps > 1 }
            rows.count = 300
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty }
        }
        #expect(rows.ends == [Rows.End(row: 200, isFound: most > 1)], "after \(scroller.steps) steps")
    }

    /// SwiftUI drops a row of a lazy stack that a later layout moves far away,
    /// and what the row said last stays as it was. That layout can come some
    /// looks of the scroller after the row was in sight.
    @Test(arguments: [true, false], [0, 8]) func aRowThatIsPushedAwayIsNotTakenForInSight(isStillThere: Bool, looks: Int) async throws {
        let rows = Rows(), scroller = PageScroller(most: isStillThere ? 20 : 6)
        rows.count = 300
        rows.onSight = {
            Task {
                for _ in 0..<looks { try? await Task.sleep(for: .milliseconds(16)) }
                if isStillThere { rows.height = 60 } else { rows.count = 150 }
            }
        }
        var frame: CGRect?
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty && (rows.height == 60 || rows.count == 150) }
            try await Task.sleep(for: .milliseconds(50))
            view.layoutSubtreeIfNeeded()
            frame = ViewSnapshot.markedFrame(in: view)
        }
        #expect(rows.ends == [Rows.End(row: 200, isFound: isStillThere)] && rows.onSight == nil, "after \(scroller.steps) steps")
        let isInSight = frame.map { $0.minY >= 0 && $0.maxY <= 300 } ?? false
        #expect(isInSight == isStillThere, "\(String(describing: frame)) after \(scroller.steps) steps")
    }

    /// Its top is where a person begins to read, and the page stays there.
    @Test func aRowHigherThanThePageIsShownFromItsTop() async throws {
        let rows = Rows(), scroller = PageScroller()
        (rows.count, rows.wantedHeight, rows.anchor) = (300, 700, nil)
        var frame: CGRect?
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty }
            frame = ViewSnapshot.markedFrame(in: view)
        }
        #expect(rows.ends == [Rows.End(row: 200, isFound: true)] && scroller.steps < 6, "after \(scroller.steps) steps")
        // The window counts from its lower edge.
        #expect(frame.map { abs($0.maxY - 300) < 1 } == true, "\(String(describing: frame))")
    }

    /// Neither does it wait for a layout that does not come.
    @Test func aRowThatNeverComesEndsTheWay() async throws {
        let rows = Rows(), scroller = PageScroller(most: 3)
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty }
        }
        #expect(rows.ends == [Rows.End(row: 200, isFound: false)] && scroller.steps == 3 && scroller.goal == nil)
    }

    @Test func aKeyEndsTheWay() async throws {
        let rows = Rows(), scroller = PageScroller(most: 1_000)
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { scroller.steps > 0 }
            #expect(scroller.scroll(.home) == .handled)
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty }
        }
        #expect(rows.ends == [Rows.End(row: 200, isFound: nil)] && scroller.timesMoved == 1, "after \(scroller.steps) steps")
    }

    /// As when the page goes away. It is not said to be out of sight then.
    @Test func aCancelledTaskEndsTheWay() async throws {
        let rows = Rows(), scroller = PageScroller(most: 1_000)
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { scroller.steps > 0 }
            let steps = scroller.steps
            rows.wanted = nil
            try await ViewSnapshot.wait(for: view) { !rows.ends.isEmpty }
            #expect(scroller.steps <= steps + 1 && scroller.goal == nil)
        }
        #expect(rows.ends == [Rows.End(row: 200, isFound: nil)])
    }

    @Test func anotherRowTakesThePlaceOfTheFirst() async throws {
        let rows = Rows(), scroller = PageScroller(most: 1_000)
        _ = try await ViewSnapshot.picture(of: RowsPage(rows: rows, scroller: scroller), size: CGSize(width: 300, height: 300)) { view in
            try await ViewSnapshot.wait(for: view) { scroller.steps > 0 }
            (rows.count, rows.wanted) = (300, 250)
            try await ViewSnapshot.wait(for: view) { rows.ends.count == 2 }
        }
        #expect(Set(rows.ends) == [Rows.End(row: 200, isFound: nil), Rows.End(row: 250, isFound: true)], "after \(scroller.steps) steps")
    }
}

@Suite("Acknowledgements wording")
struct AcknowledgementsWordingTests {
    static let keys = [
        "Acknowledgements", "Licenses:", "Search by name or license", "No matches", "Select a component", "Version", "License", "Project",
        "Forked from", "Contained in", "Source code", "Copyright", "Notice", "in %@", "Loading…", "View on GitHub",
        "This text could not be read from the app.",
        "Acknowledgements Not Available",
        "This copy of BerryDB carries no list of the third-party software in it. The list is also published with the source code.",
    ]

    @Test(arguments: ["en", "vi"])
    func stringsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in Self.keys {
            let value = try #require(strings[key], "\(key)")
            #expect(!value.isEmpty)
            #expect(value.contains("%@") == key.contains("%@"), "\(key)")
        }
    }

    @Test func noticesLinkIsTheRepositorysFile() {
        #expect(BerryLinks.thirdPartyNotices.absoluteString == "https://github.com/berry-apps/berrydb-desktop/blob/main/THIRD-PARTY-NOTICES.md")
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../THIRD-PARTY-NOTICES.md").standardizedFileURL
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
