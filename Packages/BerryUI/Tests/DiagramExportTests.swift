import AppKit
import BerryDriverKit
import Foundation
import PDFKit
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

/// Saving a diagram, and dragging it to another app.
@MainActor
@Suite("Diagram export")
struct DiagramExportTests {
    private typealias Server = DiagramServer

    /// A folder and settings that nothing else uses.
    private final class Place {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramExport-\(UUID().uuidString)")
        let suite = "DiagramExport-\(UUID().uuidString)"
        let defaults: UserDefaults

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        deinit {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }

        var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
        func data(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
    }

    /// A diagram whose dialog is answered by `answer`.
    private func state(
        _ server: Server = Server.shop(), of table: String = "orders", in place: Place,
        answer: @escaping @MainActor (DiagramExportOptions) -> Void = { _ in }
    ) async throws -> DiagramTabState {
        let loader = DiagramLoader(
            .table(Server.object(table)), session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let exporter = DiagramExporter(defaults: place.defaults) { options, name in
            answer(options)
            return place.folder.appendingPathComponent("\(name).\(options.format.fileExtension)")
        }
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(), exporter: exporter)
        state.load()
        try await Server.wait { state.reading != nil }
        return state
    }

    private func save(_ state: DiagramTabState) async throws {
        state.export()
        try await Server.wait { state.message != nil || state.exporter.notice != nil }
    }

    // MARK: Files

    @Test func everyFormatHasEveryTable() async throws {
        for format in DiagramFileFormat.allCases where format != .sql {
            let place = try Place()
            let state = try await self.state(in: place) { $0.format = format }
            try await save(state)

            let name = "orders.\(format.fileExtension)"
            #expect(place.files == [name])
            #expect(state.message == "\(name) saved.")
            let data = try place.data(name)
            let tables = ["addresses", "customers", "order_items", "orders"]
            switch format {
            case .png:
                let picture = try #require(NSBitmapImageRep(data: data))
                #expect(picture.pixelsWide == Int(try #require(state.drawing).picture.size.width * 2))
                // White behind it, whatever the app looks like.
                #expect(picture.colorAt(x: 2, y: 2)?.brightnessComponent == 1)
            case .pdf:
                let document = try #require(PDFDocument(data: data))
                for table in tables { #expect(!document.findString(table, withOptions: []).isEmpty) }
            case .svg, .mermaid, .dbml, .sql:
                let text = String(decoding: data, as: UTF8.self)
                for table in tables { #expect(text.contains(table)) }
            }
            state.cancel()
        }
    }

    @Test func theTablesOfASelectionCanBeSavedAlone() async throws {
        let place = try Place()
        var titles: [String] = []
        let state = try await self.state(in: place) { options in
            titles = options.contents.map(\.title)
            options.format = .mermaid
            options.part = 1
        }
        state.selection = .table(try #require(state.reading?.model.tables.first { $0.ref.name == "customers" }).id)
        try await save(state)
        #expect(titles == ["All 4 tables", "customers and 2 connected tables"])
        let text = String(decoding: try place.data("orders.mmd"), as: UTF8.self)
        #expect(text.contains("customers") && text.contains("addresses") && !text.contains("order_items"))
        state.cancel()
    }

    /// The tables of a selection stand together, and not where they were
    /// between the others.
    @Test func aSelectionIsLaidOutAgain() async throws {
        let place = try Place()
        var sizes: [CGSize] = []
        let state = try await self.state(Server.hub(children: 30), of: "hub", in: place) { sizes = $0.contents.map(\.picture.size) }
        let child = try #require(state.reading?.model.relationships.first)
        state.selection = .keys([child.id])
        try await save(state)
        #expect(sizes.count == 2 && sizes[1].height < sizes[0].height / 3)
        state.cancel()
    }

    /// The dialog is open all the while, and a second one would be behind it.
    @Test func oneSaveRunsAtATime() async throws {
        let place = try Place()
        var seen: [Bool] = []
        weak var asked: DiagramTabState?
        let state = try await self.state(in: place) { _ in seen.append(asked?.canExport ?? true) }
        asked = state
        #expect(state.canExport)
        try await save(state)
        #expect(seen == [false])
        try await Server.wait { state.canExport }
        state.cancel()
    }

    // MARK: Refusals

    private func options(_ size: CGSize, texts: [DiagramFileFormat: WrittenDiagram] = [.mermaid: .init(text: "", losses: [])], in place: Place) -> DiagramExportOptions {
        let content = DiagramFileContent(picture: DiagramPicture(size: size) { _, _ in }, texts: texts)
        return DiagramExportOptions([content], defaults: place.defaults)
    }

    @Test func aPictureThatIsTooLargeIsRefusedWithItsSize() async throws {
        let place = try Place()
        let options = self.options(CGSize(width: 6000, height: 5000), in: place)
        // The digits are grouped as the region of this Mac does.
        let size = DiagramText.pixels(CGSize(width: 12_000, height: 10_000))
        #expect(options.problem == "\(size) are too many for one picture. Choose a smaller size, or PDF, which is sharp at any size.")
        options.scale = 1
        #expect(options.problem == nil)

        let endless = self.options(CGSize(width: 60_000, height: 5000), in: place)
        #expect(endless.problem?.hasSuffix("Choose PDF, which is sharp at any size, or select a table first to save only the tables around it.") == true)
        let withSelection = DiagramExportOptions([endless.content, options.content], defaults: place.defaults)
        #expect(withSelection.problem?.hasSuffix("Choose PDF, which is sharp at any size, or only the selected tables.") == true)
        withSelection.part = 1
        withSelection.scale = 1
        #expect(withSelection.problem == nil)
        endless.format = .pdf
        #expect(endless.problem == nil)

        let exporter = DiagramExporter(defaults: place.defaults) { options, _ in
            (options.format, options.scale) = (.png, 3)
            return place.folder.appendingPathComponent("large.png")
        }
        #expect(await exporter.save(options.contents, named: "large") == nil)
        #expect(place.files == [])
    }

    @Test func aFolderThatCannotBeWrittenIsNamedAsTheReason() async throws {
        let place = try Place()
        try Data("before".utf8).write(to: place.folder.appendingPathComponent("orders.png"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: place.folder.path)
        let state = try await self.state(in: place)
        try await save(state)
        let failure = try #require(state.exporter.notice)
        #expect(failure.title == "“orders.png” was not saved.")
        #expect(failure.detail.contains("permission"))
        #expect(place.files == ["orders.png"])
        #expect(try place.data("orders.png") == Data("before".utf8))
        state.cancel()
    }

    // MARK: SQL

    private func save(
        _ made: @escaping @Sendable () async throws -> BackupService.Structure, without parents: [TableRef] = [], in place: Place
    ) async throws -> (String?, DiagramExporter) {
        let content = DiagramFileContent(picture: DiagramPicture(size: .zero) { _, _ in }, statements: made, missingParents: parents)
        let exporter = DiagramExporter(defaults: place.defaults) { options, _ in
            #expect(options.formats == [.png, .pdf, .sql])
            options.format = .sql
            return place.folder.appendingPathComponent("shop.sql")
        }
        return (await exporter.save([content], named: "shop"), exporter)
    }

    @Test func statementsAreMadeByTheServer() async throws {
        let place = try Place()
        let (file, exporter) = try await save({ .init(sql: "CREATE TABLE a (id int);", leftOut: []) }, in: place)
        #expect(file == "shop.sql" && exporter.notice == nil && exporter.file == nil)
        #expect(try place.data("shop.sql") == Data("CREATE TABLE a (id int);".utf8))
    }

    @Test func whatTheStatementsLackIsNamed() async throws {
        let place = try Place()
        let missing = (1...8).map { SchemaDump.LeftOut(kind: "table", name: "t\($0)", reason: .needs("orders")) }
        let (file, exporter) = try await save({ .init(sql: "", leftOut: missing) }, in: place)
        let notice = try #require(exporter.notice)
        #expect(file == nil && place.files == ["shop.sql"])
        #expect(notice.title == "“shop.sql” is saved, but it is not complete.")
        #expect(notice.detail.hasPrefix("table t1: It was not chosen, and orders needs it.\n"))
        #expect(notice.detail.hasSuffix("\nThe file names all 8."))
    }

    /// The dialog named the tables that keys lead to. What only the server
    /// knows comes after.
    @Test func whatTheDialogSaidIsNotSaidAgain() async throws {
        let place = try Place()
        let parents = [TableRef(database: "public", name: "regions"), TableRef(name: "products")]
        let foretold = ["public.regions", "products"].map { SchemaDump.LeftOut(kind: "table", name: $0, reason: .needs("orders")) }
        let (file, exporter) = try await save({ .init(sql: "", leftOut: foretold) }, without: parents, in: place)
        #expect(file == "shop.sql" && exporter.notice == nil)

        let gone = SchemaDump.LeftOut(kind: "table", name: "products", reason: .notFound)
        let (second, other) = try await save({ .init(sql: "", leftOut: foretold + [gone]) }, without: parents, in: place)
        #expect(second == nil)
        #expect(other.notice?.detail == "table products: It was not found, or its definition cannot be read.")
    }

    @Test func manyMissingTablesAreCounted() throws {
        let tables = (1...9).map { TableRef(name: "t\($0)") }
        #expect(DiagramText.incomplete(without: []) == nil)
        #expect(DiagramText.incomplete(without: tables)
            == "Not complete: foreign keys lead to t1, t2, t3, t4, t5, t6 and 3 more tables that this file does not make.")
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        for tables in [tables, Array(tables.prefix(1))] {
            #expect(DiagramText.incomplete(without: tables, bundle: vi)?.hasPrefix("Chưa đủ: ") == true)
        }
        for count in [1, 2] {
            let losses = [TextLoss(kind: .columnsLeftOut, subjects: Array(repeating: "t.a", count: count))]
            #expect(DiagramText.notIncluded(losses, ofFile: true, bundle: vi)
                == ["Không có trong văn bản: vị trí của các bảng, \(count) cột không thuộc khóa chính hay khóa ngoại."])
        }
    }

    @Test func noFileIsLeftWhenTheServerDoesNotAnswer() async throws {
        let place = try Place()
        let (file, exporter) = try await save({ throw DriverError.notConnected }, in: place)
        #expect(file == nil && place.files == [] && exporter.notice?.detail == DriverError.notConnected.localizedDescription)
    }

    // MARK: The dialog

    @Test func theNameEndsAsTheFormatDoes() {
        #expect(DiagramExportPanel.name("orders", as: .mermaid) == "orders.mmd")
        #expect(DiagramExportPanel.name("orders.mmd", as: .sql) == "orders.sql")
        #expect(DiagramExportPanel.name("shop v1.2.PNG", as: .pdf) == "shop v1.2.pdf")
        #expect(DiagramExportPanel.name("shop v1.2", as: .pdf) == "shop v1.2.pdf")
    }

    /// The person can choose another format after the name was suggested.
    @Test func aLongNameFitsEveryFormat() {
        let longest = DiagramFileFormat.allCases.map(\.fileExtension.utf8.count).max() ?? 0
        for format in DiagramFileFormat.allCases {
            let name = format.fileName(String(repeating: "x", count: 300))
            #expect(name.hasSuffix("x.\(format.fileExtension)"))
            #expect(name.utf8.count == 255 - longest + format.fileExtension.utf8.count)
        }
    }

    /// The panel shows the reason and stays open.
    @Test func thePanelDoesNotTakeAPictureThatIsTooLarge() throws {
        let options = self.options(CGSize(width: 6000, height: 5000), in: try Place())
        let panel = DiagramExportPanel(options)
        let url = URL(fileURLWithPath: "/large.png")
        let error = #expect(throws: DiagramExportError.self) { try panel.panel(panel, validate: url) }
        #expect(error?.localizedDescription == options.problem)
        options.format = .pdf
        #expect(throws: Never.self) { try panel.panel(panel, validate: url) }
    }

    @Test func theLastChoiceIsThereAgain() async throws {
        let place = try Place()
        #expect(options(.zero, in: place).format == .png && options(.zero, in: place).scale == 2)
        let png = options(.zero, in: place)
        png.scale = 3
        png.keep()
        let mermaid = options(.zero, in: place)
        #expect(mermaid.scale == 3)
        mermaid.format = .mermaid
        mermaid.keep()
        #expect(options(.zero, in: place).format == .mermaid)
        // Of groups there is only a picture, and that changes nothing.
        let content = DiagramFileContent(picture: DiagramPicture(size: .zero) { _, _ in })
        #expect(DiagramExportOptions([content], defaults: place.defaults).format == .png)
        #expect(options(.zero, in: place).format == .mermaid)
    }

    @Test func theDialogSaysWhatIsLeftOut() async throws {
        let place = try Place()
        var notes: [DiagramFileFormat: String] = [:]
        let state = try await self.state(in: place) { options in
            for format in options.formats {
                options.format = format
                notes[format] = options.note
            }
        }
        try await save(state)
        #expect(notes == [
            .mermaid: "Not included: the positions of the tables, 2 columns in no primary or foreign key, the schema name, 4 key names.",
            .dbml: "Not included: the positions of the tables, 2 columns in no primary or foreign key.", .sql: "With columns, keys, checks and indexes. Without triggers and rows."
                + " Not complete: foreign keys lead to tables that this file does not make: products.",
        ])
        state.cancel()
    }

    // MARK: Printing

    /// What is printed when `picture` is, as a file: no dialog, no printer.
    private func printed(_ picture: DiagramPicture, in place: Place) async throws -> (page: PDFPage, info: NSPrintInfo, title: String?) {
        var asked: [NSPrintOperation] = []
        let exporter = DiagramExporter(defaults: place.defaults, runPrint: { operation, _ in
            asked.append(operation)
            return true
        })
        await exporter.print(picture, named: "orders", on: nil)
        let operation = try #require(asked.first)
        #expect(asked.count == 1 && exporter.notice == nil)
        let file = place.folder.appendingPathComponent("printed.pdf")
        Self.save(operation, to: file)
        #expect(operation.run())
        let document = try #require(PDFDocument(url: file))
        #expect(document.pageCount == 1)
        return (try #require(document.page(at: 0)), operation.printInfo, operation.jobTitle)
    }

    /// Makes the operation write a file and ask nothing.
    private static func save(_ operation: NSPrintOperation, to file: URL) {
        operation.printInfo.jobDisposition = .save
        operation.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
    }

    /// The part of a page that is not white, in points from its lower left.
    private func drawn(on page: PDFPage) throws -> CGRect {
        let size = page.bounds(for: .mediaBox).size
        let (width, height) = (Int(size.width), Int(size.height))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        page.draw(with: .mediaBox, to: context)
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var area = CGRect.null
        for y in 0..<height {
            for x in 0..<width where pixels[y * width + x] < 250 {
                area = area.union(CGRect(x: x, y: height - 1 - y, width: 1, height: 1))
            }
        }
        return area
    }

    @Test(arguments: [CGSize(width: 3000, height: 1000), CGSize(width: 500, height: 4000), CGSize(width: 200, height: 100)])
    func aPrintFitsOnOnePage(size: CGSize) async throws {
        let picture = DiagramPicture(size: size) { context, _ in
            context.setFillColor(gray: 0.3, alpha: 1)
            context.fill(CGRect(origin: .zero, size: size))
        }
        let shared = NSPrintInfo.shared.orientation
        let (page, info, title) = try await printed(picture, in: Place())
        #expect(title == "orders" && NSPrintInfo.shared.orientation == shared)
        let isWide = size.width > size.height
        let orientation: NSPrintInfo.PaperOrientation = isWide ? .landscape : .portrait
        #expect(info.orientation == orientation)
        let paper = page.bounds(for: .mediaBox)
        let isWidePaper = paper.width > paper.height
        #expect(isWidePaper == isWide)

        // All of it is on the paper, in its own shape, as large as fits.
        let area = try drawn(on: page)
        #expect(paper.insetBy(dx: 5, dy: 5).contains(area), "\(area) on \(paper)")
        let shape: CGFloat = area.width / area.height
        let wanted: CGFloat = size.width / size.height
        #expect(abs(shape - wanted) < 0.15, "\(area)")
        if size.width < 300 {
            #expect(abs(area.width - size.width) < 3, "\(area)")
        } else {
            let share: CGFloat = max(area.width / paper.width, area.height / paper.height)
            #expect(share > 0.85, "\(area) on \(paper)")
        }
        #expect(abs(area.midX - paper.midX) < 25, "\(area) on \(paper)")
        #expect(abs(area.midY - paper.midY) < 25, "\(area) on \(paper)")
    }

    @Test func aPrintedDiagramHasItsTablesOnWhite() async throws {
        let place = try Place()
        let state = try await self.state(in: place)
        let picture = try #require(state.drawing).picture
        let (page, _, _) = try await printed(picture, in: place)
        let text = try #require(page.string)
        for table in ["addresses", "customers", "order_items", "orders"] { #expect(text.contains(table), "\(table)") }
        let image = page.thumbnail(of: page.bounds(for: .mediaBox).size, for: .mediaBox)
        let pixels = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let edge = try #require(pixels.colorAt(x: pixels.pixelsWide / 2, y: 2)?.usingColorSpace(.deviceRGB))
        #expect(edge.brightnessComponent > 0.98)
        state.cancel()
    }

    /// Nothing is printed before there is a diagram, and once for each time
    /// it is asked for.
    @Test func theTabPrintsAFinishedDiagram() async throws {
        let place = try Place()
        var titles: [String?] = []
        let loader = DiagramLoader(
            .table(Server.object("orders")), session: Server.shop().session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let exporter = DiagramExporter(defaults: place.defaults, runPrint: { operation, _ in
            titles.append(operation.jobTitle)
            return true
        })
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(), exporter: exporter)
        state.print()
        state.load()
        try await Server.wait { state.reading != nil }
        #expect(titles.isEmpty)
        state.print()
        #expect(!state.canExport)
        try await Server.wait { state.canExport }
        #expect(titles == ["orders"])
        state.cancel()
    }

    @Test func aDiagramThatCannotBeDrawnIsNotPrinted() async throws {
        var count = 0
        let exporter = DiagramExporter(defaults: try Place().defaults, runPrint: { _, _ in
            count += 1
            return true
        })
        await exporter.print(DiagramPicture(size: .zero) { _, _ in }, named: "orders", on: nil)
        #expect(count == 0)
        #expect(exporter.notice?.title == "“orders” was not printed.")
    }

    private static let square = DiagramPicture(size: CGSize(width: 200, height: 200)) { context, _ in
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
    }

    /// The dialog belongs to the window of the click, and a second click asks
    /// for no second one.
    @Test(.timeLimit(.minutes(5))) func onePrintAtATimeInTheWindowOfTheClick() async throws {
        let (dialogs, dialog) = AsyncStream.makeStream(of: Void.self)
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        var windows: [NSWindow?] = []
        let exporter = DiagramExporter(defaults: try Place().defaults, runPrint: { _, window in
            windows.append(window)
            dialog.yield()
            for await _ in answers { break }
            return true
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let first = Task { await exporter.print(Self.square, named: "orders", on: window) }
        for await _ in dialogs { break }
        #expect(exporter.isBusy)
        await exporter.print(Self.square, named: "orders", on: nil)
        answer.yield()
        await first.value
        #expect(windows.count == 1 && windows.first == window)
        #expect(!exporter.isBusy && exporter.notice == nil)
    }

    /// Without the window of the click nothing is printed, and the tab says
    /// so. The operation asks nothing here: it writes a file.
    @Test(.timeLimit(.minutes(5))) func printingNeedsItsWindowAndEndsWithTheSheet() async throws {
        _ = NSApplication.shared
        let place = try Place()
        let file = place.folder.appendingPathComponent("sheet.pdf")
        let window = NSWindow(contentRect: CGRect(x: -9_000, y: -9_000, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let exporter = DiagramExporter(defaults: place.defaults, runPrint: { operation, window in
            Self.save(operation, to: file)
            return await DiagramPrint.run(operation, on: window)
        })
        for missing in [nil, window] {
            await exporter.print(Self.square, named: "orders", on: missing)
            #expect(exporter.notice?.title == "“orders” was not printed.")
            #expect(!FileManager.default.fileExists(atPath: file.path))
            exporter.notice = nil
        }

        window.orderFrontRegardless()
        defer { window.close() }
        await exporter.print(Self.square, named: "orders", on: window)
        #expect(exporter.notice == nil && !exporter.isBusy)
        #expect(PDFDocument(url: file)?.pageCount == 1)
    }

    // MARK: Dragging

    /// A click slips a little; from four points on it is a drag.
    @Test func aClickOpensTheDialogAndADragTakesThePicture() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        let view = DiagramDragView(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        window.contentView = view
        var (clicks, drags) = (0, 0)
        view.onClick = { clicks += 1 }
        view.promise = {
            drags += 1
            return nil
        }
        func send(_ type: NSEvent.EventType, x: CGFloat) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 20), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            switch type {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            default: view.mouseUp(with: event)
            }
        }
        for (end, expected) in [(CGFloat(23), (1, 0)), (60, (1, 1))] {
            try send(.leftMouseDown, x: 20)
            try send(.leftMouseDragged, x: end)
            try send(.leftMouseDragged, x: end)
            try send(.leftMouseUp, x: end)
            #expect(clicks == expected.0 && drags == expected.1)
        }
        // Let go beside the button.
        try send(.leftMouseDown, x: 99)
        try send(.leftMouseUp, x: 101)
        #expect(clicks == 1)
    }

    /// The data would be drawn on the main thread, where AppKit asks for it.
    @Test func aDraggedPictureIsAFileMadeOffTheMainThread() async throws {
        let place = try Place()
        let state = try await self.state(in: place)
        let promise = try #require(state.promise())
        #expect(promise.fileName == "orders.png" && promise.fileType == "public.png")
        let types = promise.writableTypes(for: .withUniqueName())
        #expect(!types.isEmpty && !types.contains(.png) && !types.contains(.pdf))
        #expect(promise.operationQueue(for: promise) != .main)

        let url = place.folder.appendingPathComponent(promise.fileName)
        let error: (any Error)? = await withCheckedContinuation { done in
            promise.filePromiseProvider(promise, writePromiseTo: url) { done.resume(returning: $0) }
        }
        #expect(error == nil)
        #expect(NSBitmapImageRep(data: try place.data("orders.png")) != nil)
        state.cancel()
    }

    @Test func aDragThatCannotBeWrittenSaysWhy() async throws {
        let place = try Place()
        let state = try await self.state(in: place)
        let promise = try #require(state.promise())
        let url = place.folder.appendingPathComponent("gone/orders.png")
        let hasFailed: Bool = await withCheckedContinuation { done in
            promise.filePromiseProvider(promise, writePromiseTo: url) { done.resume(returning: $0 != nil) }
        }
        #expect(hasFailed)
        try await Server.wait { state.exporter.notice != nil }
        #expect(place.files == [])
        state.cancel()
    }

    /// The Finder hides a file whose name starts with a dot, and 255 bytes are
    /// the most that every file system takes.
    @Test func aNameFromTheServerMakesAFileThatIsSeen() async throws {
        let exporter = DiagramExporter(defaults: try Place().defaults) { _, _ in nil }
        func name(_ table: String) -> String {
            exporter.promise(of: DiagramFileContent(picture: DiagramPicture(size: .zero) { _, _ in }), named: table).fileName
        }
        #expect(name("..hidden") == "hidden.png" && name("...") == "_.png" && name("v1.2") == "v1.2.png")
        let long = name(String(repeating: "注", count: 128))
        #expect(long.utf8.count <= 255 && long.utf8.count > 245 && long.hasSuffix("注.png"))
    }

    /// A text would be a surprise on a slide, and there is no dialog to refuse
    /// a picture in.
    @Test func aDragIsAlwaysAPicture() async throws {
        let place = try Place()
        place.defaults.set("dbml", forKey: "diagram.export.format")
        let exporter = DiagramExporter(defaults: place.defaults) { _, _ in nil }
        func name(_ side: CGFloat) -> String {
            exporter.promise(of: DiagramFileContent(picture: DiagramPicture(size: CGSize(width: side, height: side), svg: { "" }) { _, _ in }), named: "a/b").fileName
        }
        #expect(name(100) == "a_b.png")
        #expect(name(10_000) == "a_b.pdf")
        place.defaults.set("svg", forKey: "diagram.export.format")
        #expect(name(100) == "a_b.svg")
    }
}
