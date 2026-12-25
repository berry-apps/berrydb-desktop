import BerryDriverKit
import Foundation
import os
import Testing
import zlib

@testable import BerryCore

/// An exported workbook read back the way a spreadsheet reads it: the zip
/// directory, every entry inflated and checked against its checksum, and
/// every part parsed as XML.
struct WorkbookFile {
    struct Cell: Equatable {
        var type: String?
        var style: String?
        var value: String
    }

    let parts: [String: Data]
    /// The cells of the sheet by reference, such as `B2`.
    let cells: [String: Cell]
    let sheet: XMLElement

    init(_ url: URL) throws {
        let file = try Data(contentsOf: url)
        var parts: [String: Data] = [:]
        let end = try #require(file.lastRange(of: Data([0x50, 0x4B, 0x05, 0x06])))
        let count = Int(file.uint16(at: end.lowerBound + 10))
        var record = Int(file.uint32(at: end.lowerBound + 16))
        #expect(Int(file.uint32(at: end.lowerBound + 12)) == end.lowerBound - record, "the directory ends where the end record starts")
        for _ in 0 ..< count {
            #expect(file.uint32(at: record) == 0x0201_4B50)
            let (checksum, packed, size) = (file.uint32(at: record + 16), Int(file.uint32(at: record + 20)), Int(file.uint32(at: record + 24)))
            let nameLength = Int(file.uint16(at: record + 28))
            let name = try #require(String(data: file[record + 46 ..< record + 46 + nameLength], encoding: .utf8))
            let local = Int(file.uint32(at: record + 42))
            #expect(file.uint32(at: local) == 0x0403_4B50)
            let data = local + 30 + Int(file.uint16(at: local + 26)) + Int(file.uint16(at: local + 28))
            let content = try Self.inflate(file[data ..< data + packed], size: size)
            #expect(content.count == size, "\(name)")
            #expect(UInt32(content.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }) == checksum, "\(name)")
            // The data descriptor repeats what the directory says.
            #expect(file.uint32(at: data + packed) == 0x0807_4B50)
            #expect(file.uint32(at: data + packed + 4) == checksum)
            #expect(Int(file.uint32(at: data + packed + 8)) == packed)
            #expect(Int(file.uint32(at: data + packed + 12)) == size)
            parts[name] = content
            record += 46 + nameLength
        }
        self.parts = parts
        for (name, part) in parts where name != "xl/worksheets/sheet1.xml" {
            #expect(throws: Never.self, "\(name)") { try XMLDocument(data: part) }
        }
        let document = try XMLDocument(data: try #require(parts["xl/worksheets/sheet1.xml"]), options: [.nodePreserveWhitespace])
        sheet = try #require(document.rootElement())
        var cells: [String: Cell] = [:]
        for row in sheet.elements(forName: "sheetData").flatMap({ $0.elements(forName: "row") }) {
            for cell in row.elements(forName: "c") {
                let reference = try #require(cell.attribute(forName: "r")?.stringValue)
                let text = cell.elements(forName: "is").first?.elements(forName: "t").first?.stringValue
                cells[reference] = Cell(
                    type: cell.attribute(forName: "t")?.stringValue, style: cell.attribute(forName: "s")?.stringValue,
                    value: try #require(text.map(Self.unescaped) ?? cell.elements(forName: "v").first?.stringValue)
                )
            }
        }
        self.cells = cells
    }

    func text(_ name: String) throws -> String { String(decoding: try #require(parts[name]), as: UTF8.self) }

    /// `_xHHHH_` is how a workbook writes a character XML has no place for
    /// (ECMA-376 part 1, 22.9.2.19).
    private static func unescaped(_ text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let start = rest.range(of: "_x") {
            result += rest[..<start.lowerBound]
            let digits = rest[start.upperBound...].prefix(4)
            if digits.count == 4, rest[start.upperBound...].dropFirst(4).first == "_", let code = UInt32(digits, radix: 16),
               let scalar = Unicode.Scalar(code) {
                result.unicodeScalars.append(scalar)
                rest = rest[start.upperBound...].dropFirst(5)
            } else {
                result += "_x"
                rest = rest[start.upperBound...]
            }
        }
        return result + rest
    }

    private static func inflate(_ packed: Data, size: Int) throws -> Data {
        var stream = z_stream()
        try #require(inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { inflateEnd(&stream) }
        var output = Data(count: size + 1)
        let status = packed.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { space in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = space.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(space.count)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        #expect(status == Z_STREAM_END)
        return output.prefix(Int(stream.total_out))
    }
}

private extension Data {
    func uint16(at offset: Int) -> UInt16 { UInt16(self[startIndex + offset]) | UInt16(self[startIndex + offset + 1]) << 8 }
    func uint32(at offset: Int) -> UInt32 { UInt32(uint16(at: offset)) | UInt32(uint16(at: offset + 2)) << 16 }
}

@Suite("Export as an Excel workbook")
struct WorkbookExportTests {
    private func temporaryFile() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "berry-workbook-\(UUID().uuidString).xlsx")
    }

    private func columns(_ names: [String]) -> [ColumnMeta] { names.map { ColumnMeta(name: $0, declaredType: "") } }

    private func exported(
        _ names: [String], _ rows: [[BerryValue]]
    ) async throws -> (workbook: WorkbookFile, outcome: ExportOutcome) {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let outcome = try await ExportEngine.outcome(ofExporting: columns(names), rows: rows, to: url, format: .xlsx)
        return (try WorkbookFile(url), outcome)
    }

    private func day(_ year: Int, _ month: Int, _ day: Int) -> BerryValue {
        .date(DateComponents(year: year, month: month, day: day))
    }

    @Test func everyKindOfValueKeepsItsType() async throws {
        let seen = Date(timeIntervalSince1970: 1_704_105_000) // 2024-01-01 10:30:00 UTC
        let key = UUID()
        let (workbook, outcome) = try await exported(
            ["id", "price", "ratio", "ok", "born", "seen", "note", "nothing", "doc", "key", "raw"],
            [[
                .int(-42), .decimal("12.50"), .double(0.25), .bool(true), day(2024, 1, 1), .timestamp(seen, hasTimezone: true),
                .text("0012"), .null, .json(#"{"a":1}"#), .uuid(key), .bytes(Data([0xCA, 0xFE])),
            ]]
        )

        #expect(outcome == ExportOutcome(rowCount: 1, columnsWrittenAsText: []))
        #expect(workbook.cells["A1"] == .init(type: "inlineStr", value: "id"))
        #expect(workbook.cells["K1"] == .init(type: "inlineStr", value: "raw"))
        #expect(workbook.cells["A2"] == .init(value: "-42"))
        #expect(workbook.cells["B2"] == .init(value: "12.50"))
        #expect(workbook.cells["C2"] == .init(value: "0.25"))
        #expect(workbook.cells["D2"] == .init(type: "b", value: "1"))
        #expect(workbook.cells["E2"] == .init(style: "1", value: "45292"))
        #expect(workbook.cells["F2"] == .init(style: "2", value: "45292.4375"))
        // Text that reads as a number stays text, so a code keeps its zeros.
        #expect(workbook.cells["G2"] == .init(type: "inlineStr", value: "0012"))
        #expect(workbook.cells["H2"] == nil)
        #expect(workbook.cells["I2"] == .init(type: "inlineStr", value: #"{"a":1}"#))
        #expect(workbook.cells["J2"] == .init(type: "inlineStr", value: key.uuidString.lowercased()))
        #expect(workbook.cells["K2"] == .init(type: "inlineStr", value: BerryValue.bytes(Data([0xCA, 0xFE])).fullText ?? ""))
    }

    @Test func theHeaderRowStaysInViewAndDatesHaveAFormat() async throws {
        let (workbook, _) = try await exported(["id"], [[.int(1)]])

        let pane = try #require(workbook.sheet.elements(forName: "sheetViews").first?.elements(forName: "sheetView").first?.elements(forName: "pane").first)
        #expect(pane.attribute(forName: "ySplit")?.stringValue == "1")
        #expect(pane.attribute(forName: "state")?.stringValue == "frozen")
        // A reader stops at an element it does not expect in this place.
        #expect(workbook.sheet.children?.compactMap(\.name) == ["sheetViews", "sheetFormatPr", "sheetData"])
        let styles = try workbook.text("xl/styles.xml")
        #expect(styles.contains(#"formatCode="yyyy-mm-dd""#))
        #expect(styles.contains(#"formatCode="yyyy-mm-dd hh:mm:ss""#))
        #expect(Set(workbook.parts.keys) == [
            "[Content_Types].xml", "_rels/.rels", "xl/workbook.xml", "xl/_rels/workbook.xml.rels", "xl/styles.xml",
            "xl/worksheets/sheet1.xml",
        ])
    }

    @Test(arguments: ["=1+1", "+1", "-1", "@SUM(A1)", "\t=cmd|' /C calc'!A0", "=HYPERLINK(\"http://example.com\")"])
    func textThatReadsAsAFormulaStaysText(text: String) async throws {
        let (workbook, _) = try await exported([text], [[.text(text)]])

        #expect(workbook.cells["A1"] == .init(type: "inlineStr", value: text))
        #expect(workbook.cells["A2"] == .init(type: "inlineStr", value: text))
        #expect(try !workbook.text("xl/worksheets/sheet1.xml").contains("<f"))
    }

    @Test func numbersWithMoreDigitsThanASheetHoldsAreTextAndTheirColumnsAreNamed() async throws {
        let (workbook, outcome) = try await exported(
            ["fits", "id", "exact", "huge", "odd"],
            [
                [.int(999_999_999_999_999), .int(1_234_567_890_123_456), .decimal("0.1234567890123456"), .decimal("1"), .double(1.5)],
                [.int(1_000_000_000_000_000), .int(7), .decimal("00012.5000"), .decimal("1e999"), .double(.infinity)],
                [.decimal("-.5"), .int(.min), .decimal("5."), .decimal("NaN"), .double(.nan)],
            ]
        )

        #expect(outcome.columnsWrittenAsText == ["id", "exact", "huge", "odd"])
        #expect(workbook.cells["A2"] == .init(value: "999999999999999"))
        #expect(workbook.cells["A3"] == .init(value: "1000000000000000"))
        #expect(workbook.cells["A4"] == .init(value: "-0.5"))
        #expect(workbook.cells["B2"] == .init(type: "inlineStr", value: "1234567890123456"))
        #expect(workbook.cells["B3"] == .init(value: "7"))
        #expect(workbook.cells["B4"] == .init(type: "inlineStr", value: String(Int64.min)))
        #expect(workbook.cells["C2"] == .init(type: "inlineStr", value: "0.1234567890123456"))
        #expect(workbook.cells["C3"] == .init(value: "12.5000"))
        #expect(workbook.cells["C4"] == .init(value: "5"))
        #expect(workbook.cells["D2"] == .init(value: "1"))
        #expect(workbook.cells["D3"] == .init(type: "inlineStr", value: "1e999"))
        #expect(workbook.cells["D4"] == .init(type: "inlineStr", value: "NaN"))
        #expect(workbook.cells["E2"] == .init(value: "1.5"))
        #expect(workbook.cells["E3"] == .init(type: "inlineStr", value: "inf"))
        #expect(workbook.cells["E4"] == .init(type: "inlineStr", value: "nan"))
    }

    /// A sheet counts days from 1900 and takes 1900 for a leap year, so days
    /// before March of that year would shift by one.
    @Test func datesASheetCannotCountAreText() async throws {
        let early = Date(timeIntervalSince1970: -3_000_000_000)
        let (workbook, outcome) = try await exported(
            ["day", "time", "fine"],
            [
                [day(1900, 2, 28), .timestamp(early, hasTimezone: false), day(1900, 3, 1)],
                [day(10000, 1, 1), .null, day(9999, 12, 31)],
                [.date(DateComponents(year: 2024)), .null, .null],
            ]
        )

        #expect(outcome.columnsWrittenAsText == ["day", "time"])
        #expect(workbook.cells["A2"] == .init(type: "inlineStr", value: "1900-02-28"))
        #expect(workbook.cells["A3"] == .init(type: "inlineStr", value: "10000-01-01"))
        #expect(workbook.cells["A4"]?.type == "inlineStr")
        #expect(workbook.cells["B2"] == .init(type: "inlineStr", value: BerryValue.timestamp(early, hasTimezone: false).fullText ?? ""))
        #expect(workbook.cells["C2"] == .init(style: "1", value: "61"))
        #expect(workbook.cells["C3"] == .init(style: "1", value: "2958465"))
    }

    @Test(arguments: [
        "line one\nline two\r\nline three\rend", "\ttabbed  and  spaced ", "a\u{0}b\u{1}c\u{8}d\u{B}e\u{C}f\u{1F}g",
        "_x0041_ and _x000D_ and _xZZZZ_ and _x12", "<tag attr=\"1\">&amp;</tag> 'single'", "edge\u{FFFE}and\u{FFFF}",
        "Tiếng Việt 日本語 🫐 e\u{301}", "",
    ])
    func textComesBackAsItWas(text: String) async throws {
        let (workbook, _) = try await exported(["note"], [[.text(text)], [.text(String(repeating: text, count: 3))]])

        #expect(workbook.cells["A2"] == .init(type: "inlineStr", value: text))
        #expect(workbook.cells["A3"]?.value == String(repeating: text, count: 3))
    }

    @Test func aCellLongerThanASheetAllowsStopsTheExportAndLeavesNoFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let longest = String(repeating: "é", count: 32_767)
        try await ExportEngine.export(columns: columns(["note"]), rows: [[.text(longest)]], to: url, format: .xlsx)
        #expect(try WorkbookFile(url).cells["A2"]?.value == longest)

        await #expect(throws: WorkbookExportError.cellTooLong(column: "note", row: 2, length: 32_768)) {
            try await ExportEngine.export(
                columns: columns(["id", "note"]), rows: [[.int(1), .text("short")], [.int(2), .text(longest + "é")]], to: url,
                format: .xlsx
            )
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aResultTooLargeForOneSheetStopsBeforeWriting() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("kept".utf8).write(to: url)

        await #expect(throws: WorkbookExportError.tooManyColumns(16_385)) {
            try await ExportEngine.export(columns: columns((0 ... 16_384).map { "c\($0)" }), rows: [], to: url, format: .xlsx)
        }
        await #expect(throws: WorkbookExportError.tooManyRows) {
            try await ExportEngine.export(
                columns: columns(["id"]), rows: Array(repeating: [.int(1)], count: 1_048_576), to: url, format: .xlsx
            )
        }
        #expect(try Data(contentsOf: url) == Data("kept".utf8))

        // The widest sheet has a last column named XFD.
        try await ExportEngine.export(columns: columns((1 ... 16_384).map { "c\($0)" }), rows: [], to: url, format: .xlsx)
        #expect(try WorkbookFile(url).cells["XFD1"]?.value == "c16384")
    }

    @Test func aResultWithoutColumnsIsAnEmptySheet() async throws {
        let (workbook, outcome) = try await exported([], [])

        #expect(outcome.rowCount == 0)
        #expect(workbook.cells.isEmpty)
        #expect(workbook.sheet.elements(forName: "sheetData").count == 1)
    }

    @Test func aLaterResultSetReplacesTheEarlierOne() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let stream = AsyncThrowingStream<ResultEvent, Error> { continuation in
            continuation.yield(.columns(columns(["first"])))
            continuation.yield(.rows([[.int(1)], [.int(2)]]))
            continuation.yield(.columns(columns(["second", "third"])))
            continuation.yield(.rows([[.text("a"), .text("b")]]))
            continuation.finish()
        }

        #expect(try await ExportEngine.export(stream: stream, to: url, format: .xlsx) == 1)
        let workbook = try WorkbookFile(url)
        #expect(workbook.cells.keys.sorted() == ["A1", "A2", "B1", "B2"])
        #expect(workbook.cells["A1"]?.value == "second")
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledWorkbookLeavesNoFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let (stream, continuation) = AsyncThrowingStream<ResultEvent, Error>.makeStream()
        continuation.yield(.columns(columns(["id"])))
        continuation.yield(.rows([[.int(1)]]))

        let export = Task { try await ExportEngine.export(stream: stream, to: url, format: .xlsx) }
        while !FileManager.default.fileExists(atPath: url.path) { try await Task.sleep(nanoseconds: 1_000_000) }
        export.cancel()

        await #expect(throws: CancellationError.self) { try await export.value }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        continuation.finish()
    }

    /// One row more than a sheet has, read from a stream that makes each
    /// batch when it is asked for. The file grows while the rows arrive, so
    /// they are not collected first, and it is gone once the row that does
    /// not fit has come.
    @Test(.timeLimit(.minutes(5)))
    func aMillionRowsAreWrittenAsTheyArriveAndOneTooManyLeavesNoFile() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let batch = 4096
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let header = columns(["id", "name", "amount"])
        let stream = AsyncThrowingStream<ResultEvent, Error>(unfolding: {
            let call = calls.withLock { value in
                defer { value += 1 }
                return value
            }
            if call == 0 { return .columns(header) }
            guard call <= 256 else { return nil }
            return .rows(((call - 1) * batch + 1 ... call * batch).map { [.int(Int64($0)), .text("name \($0)"), .double(Double($0) / 4)] })
        })
        let sizes = OSAllocatedUnfairLock(initialState: [Int: Int]())
        let start = WorkbookMemory.footprint()
        let peak = OSAllocatedUnfairLock(initialState: start)

        await #expect(throws: WorkbookExportError.tooManyRows) {
            try await ExportEngine.export(stream: stream, to: url, format: .xlsx) { rowCount in
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                sizes.withLock { $0[rowCount] = size }
                peak.withLock { $0 = max($0, WorkbookMemory.footprint()) }
            }
        }

        #expect(!FileManager.default.fileExists(atPath: url.path))
        let written = sizes.withLock { $0 }
        let (quarter, half, last) = (written[batch * 64] ?? 0, written[batch * 128] ?? 0, written[batch * 255] ?? 0)
        #expect(quarter > 500_000)
        #expect(half > quarter + 500_000)
        #expect(last > half + 500_000)
        WorkbookMemory.record(growth: Int(peak.withLock { $0 }) - Int(start))
    }

    /// A workbook to open by hand in the spreadsheet programs, written only
    /// when `BERRYDB_PICTURES` names a folder.
    @Test(.enabled(if: WorkbookMemory.folder != nil))
    func aSampleToOpenByHand() async throws {
        let folder = try #require(WorkbookMemory.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let seen = Date(timeIntervalSince1970: 1_704_105_000.5)
        var rows: [[BerryValue]] = [
            [.int(1), .text("=1+1"), .decimal("12.50"), .bool(true), day(2024, 1, 1), .timestamp(seen, hasTimezone: true), .int(1_234_567_890_123_456_789)],
            [.int(2), .text("+84 28 1234"), .decimal("0.1234567890123456789"), .bool(false), day(1899, 12, 31), .null, .int(2)],
            [.int(3), .text("line one\nline two\r\nthree"), .double(-0.5), .null, day(9999, 12, 31), .null, .null],
            [.int(4), .text("ctl\u{1}and _x0041_ <&> 🫐 Tiếng Việt"), .double(.nan), .null, .null, .null, .null],
            [.int(5), .text("@SUM(A1:A4)"), .decimal("-7"), .null, .null, .null, .null],
            [.int(6), .text("-2+3"), .decimal("007"), .null, .null, .null, .null],
        ]
        rows += (7 ... 3000).map { [.int(Int64($0)), .text("row \($0)"), .double(Double($0) / 8), .bool($0.isMultiple(of: 2)), .null, .null, .null] }
        try await ExportEngine.export(
            columns: columns(["id", "note", "amount", "ok", "day", "seen", "big"]), rows: rows,
            to: folder.appendingPathComponent("sample.xlsx"), format: .xlsx
        )
    }
}

/// The memory of the test process, written down for a person when
/// `BERRYDB_PICTURES` names a folder. Nothing is asserted on it: other suites
/// run in the same process at the same time.
enum WorkbookMemory {
    static let folder = ProcessInfo.processInfo.environment["BERRYDB_PICTURES"].map { URL(fileURLWithPath: $0) }

    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    static func record(growth: Int) {
        guard let folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data("peak growth of the footprint while exporting 1,048,576 rows: \(growth / 1024) KiB\n".utf8)
            .write(to: folder.appendingPathComponent("workbook-memory.txt"))
    }
}
