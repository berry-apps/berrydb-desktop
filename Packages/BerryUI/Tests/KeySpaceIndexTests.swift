import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryUI

@Suite("Tree of keys")
struct KeySpaceIndexTests {
    private func makeIndex(_ keys: [KeyValueBytes], separator: KeyValueBytes? = ":", open: [KeyValueBytes] = []) async -> KeySpaceIndex {
        let index = KeySpaceIndex()
        await index.split(by: separator)
        await index.add(keys.map { KeyValueEntry(key: $0, type: .string) })
        for folder in open { await index.setOpen(folder, true) }
        return index
    }

    /// Each row as its indentation, its name and its count.
    private func outline(_ index: KeySpaceIndex, keeping kept: KeyValueBytes? = nil) async -> [String] {
        await index.rows(keeping: kept).map { row in
            let start = String(repeating: "  ", count: row.level) + row.name.display
            return switch row.content {
            case .folder(let count, let isComplete, _): "\(start) (\(count)\(isComplete ? "" : "+"))"
            case .key: start
            case .more(let hidden): "\(start) … \(hidden)"
            }
        }
    }

    @Test func keysOfOnePrefixAreInOneFolder() async {
        let index = await makeIndex(["user:2", "plain", "user:1:cart", "user:1", "user:1:name", "a:b"], open: ["user:", "user:1:"])
        #expect(await outline(index) == [
            "a: (1+)",
            "user: (4+)",
            "  1: (2+)",
            "    cart",
            "    name",
            "  1",
            "  2",
            "plain",
        ])
    }

    @Test func separatorsInOddPlaces() async {
        let index = await makeIndex([":", "::x", "a:", "a::b"], open: [":", "::", "a:", "a::"])
        #expect(await outline(index) == [
            ": (2+)",
            "  : (1+)",
            "    x",
            "  ",
            "a: (2+)",
            "  : (1+)",
            "    b",
            "  ",
        ])
    }

    @Test func aSeparatorOfTwoCharactersAndNamesThatAreNoText() async {
        let bytes = KeyValueBytes(Data([0xFF]) + Data("::".utf8) + Data([0xFE]))
        let index = await makeIndex(["a::b", "a:b", bytes], separator: "::", open: ["a::", KeyValueBytes(Data([0xFF, 0x3A, 0x3A]))])
        #expect(await outline(index) == ["a:: (1+)", "  b", #"\xff:: (1+)"#, #"  \xfe"#, "a:b"])
        #expect(await index.rows(keeping: nil)[3].id == .key(bytes))
    }

    /// The separator changes the view of the keys, not the keys.
    @Test func theListHasTheSameKeys() async {
        let index = await makeIndex(["b", "a:1", "a:0"])
        await index.split(by: nil)
        #expect(await outline(index) == ["a:0", "a:1", "b"])
        await index.split(by: ":")
        #expect(await outline(index) == ["a: (2+)", "b"])
        #expect(await index.count == 3)
    }

    @Test func keysThatComeLaterAreSortedIn() async {
        let index = await makeIndex(["k:5", "k:1", "k:9"], open: ["k:"])
        _ = await index.rows(keeping: nil)
        await index.add(["k:7", "k:0", "k:5", "k:95", "b"].map { KeyValueEntry(key: $0, type: .hash) })
        #expect(await outline(index) == ["k: (6+)", "  0", "  1", "  5", "  7", "  9", "  95", "b"])
        #expect(await index.rows(keeping: nil)[3].content == .key(.hash), "a key that comes again has the type it has now")
    }

    @Test func aDeletedKeyLeavesWithItsEmptyFolder() async {
        let index = await makeIndex(["a:1", "b:1", "b:2"], open: ["b:"])
        await index.remove("a:1")
        await index.remove("b:2")
        #expect(await outline(index) == ["b: (1+)", "  1"])
        #expect(await index.keys(below: "b:") == ["b:1"])
    }

    @Test func aFolderIsCompleteWithTheOneItIsIn() async {
        let index = await makeIndex(["a:b:1", "c:1"], open: ["a:"])
        await index.markComplete("a:")
        #expect(await outline(index) == ["a: (1)", "  b: (1)", "c: (1+)"])
        await index.markComplete("")
        #expect(await outline(index) == ["a: (1)", "  b: (1)", "c: (1)"])
        await index.removeAll()
        await index.add([KeyValueEntry(key: "a:b:1", type: .string)])
        #expect(await outline(index) == ["a: (1+)", "  b: (1+)"], "the folder stays open")
    }

    @Test func aLargeLevelShowsItsStartAndTheSelection() async {
        let keys = (0..<3000).map { KeyValueBytes("k:\(1000 + $0)") }
        let index = await makeIndex(keys, open: ["k:"])
        #expect(await outline(index).count == 1 + 500 + 1)
        #expect(await outline(index).last == "  k: … 2500")
        let kept = await outline(index, keeping: "k:3999")
        #expect(kept.suffix(2) == ["  3999", "  k: … 2499"])
        await index.showMore(of: "k:")
        #expect(await outline(index).count == 1 + 2000 + 1)
        await index.showMore(of: "k:")
        #expect(await outline(index).count == 1 + 3000)
    }

    @Test func theWayToTheSelectionIsShown() async {
        let keys = (0..<900).map { KeyValueBytes("\(1000 + $0):x") } + ["zz:y:1"]
        let index = await makeIndex(keys)
        await index.reveal("zz:y:1")
        #expect(await outline(index, keeping: "zz:y:1").suffix(4) == ["zz: (1+)", "  y: (1+)", "    1", " … 400"])
    }
}

@MainActor
@Suite("Browsing keys")
struct KeyBrowserModelTests {
    private let store = FakeKeyValueStore()
    private let defaults = UserDefaults(suiteName: "key-browser-tests-\(UUID().uuidString)")!
    private let profileID = UUID()

    private func browser() -> KeyBrowserModel {
        KeyBrowserModel(
            capabilities: .init(write: true), database: 0,
            settings: KeyBrowserSettings(profileID: profileID, defaults: defaults), access: store.access
        )
    }

    private func pages(_ keys: [KeyValueBytes]...) -> [KeyValueScanPage] {
        keys.enumerated().map { index, part in
            let next = index + 1 < keys.count ? String(index + 1) : nil
            return KeyValueScanPage(entries: part.map { KeyValueEntry(key: $0, type: .string) }, nextCursor: next)
        }
    }

    private func names(_ model: KeyBrowserModel) -> [String] { model.rows.map(\.name.display) }

    @Test func theFirstKeysChooseBetweenTreeAndList() async {
        store.scans = pages(["user:1", "b"])
        let tree = browser()
        await tree.startScan()
        #expect(tree.isTree)
        #expect(names(tree) == ["user:", "b"])
        #expect(!tree.hasMore)
        #expect(!tree.isFiltered)
        #expect(tree.count == 2)

        store.scans = pages(["user", "b"])
        let list = browser()
        await list.startScan()
        #expect(!list.isTree)
    }

    @Test func theLastChoiceWins() async {
        store.scans = pages(["user:1", "a/b"])
        let first = browser()
        await first.startScan()
        await first.setTree(false)
        let second = browser()
        await second.startScan()
        #expect(!second.isTree)
        await second.setTree(true)
        await second.setSeparator("/")
        #expect(names(second) == ["a/", "user:1"])
        await second.setSeparator("")
        #expect(second.separator == "/")
        let third = browser()
        await third.startScan()
        #expect(names(third) == ["a/", "user:1"])
    }

    @Test func switchingTheViewKeepsWhatIsThere() async {
        store.scans = pages(["user:1:cart", "user:2"], ["x"])
        let model = browser()
        model.pattern = "u*"
        await model.startScan()
        await model.setTree(false)
        model.select(.key("user:1:cart"))
        let detail = model.selected
        await model.setTree(true)
        #expect(model.selection == .key("user:1:cart"))
        #expect(model.selected === detail)
        #expect(names(model) == ["user:", "1:", "cart", "2", "x"])
        #expect(model.pattern == "u*")
        #expect(model.isFiltered)
        #expect(model.count == 3)
        #expect(store.scanned.count == 2, "nothing is read again")
    }

    /// A page of a narrow pattern can be empty with more to come.
    @Test func aScanGoesOnUntilItHasSomethingToShow() async {
        store.scans = pages([], [], ["a:1"], Array(repeating: "a:1", count: 1) + (0..<600).map { KeyValueBytes("b:\($0)") }, ["c"])
        let model = browser()
        await model.startScan()
        #expect(model.count == 601)
        #expect(model.isTree)
        #expect(model.hasMore)
        await model.loadMore()
        #expect(model.count == 602)
        #expect(!model.hasMore)
        #expect(!model.isScanning)
    }

    @Test func stopEndsTheScanOfAllKeys() async {
        let model = browser()
        store.scans = (0..<100).map { page in
            KeyValueScanPage(entries: (0..<500).map { KeyValueEntry(key: "\(page):\($0)", type: .string) }, nextCursor: String(page + 1))
        }
        var stopped: Task<Void, Never>?
        store.duringScan = { [store] in
            guard store.scanned.count == 10 else { return }
            stopped = model.stopScan()
        }
        await model.startScan()
        await model.scanAll()
        await stopped?.value
        #expect(model.count == 4500, "the keys of all pages before Stop are shown")
        #expect(store.scanned.count == 10)
        #expect(!model.isScanning)
        #expect(model.hasMore)
        store.duringScan = {}
        await model.loadMore()
        #expect(store.scanned.last?.cursor == "9", "it goes on where the last kept page ended")
    }

    @Test func aFolderIsScannedByItsPrefix() async {
        store.scans = pages(["user:1", "b:1"], ["c"])
        store.scans[0] = KeyValueScanPage(entries: store.scans[0].entries + (0..<500).map { KeyValueEntry(key: "z\($0)", type: .string) }, nextCursor: "1")
        let model = browser()
        await model.startScan()
        #expect(model.hasMore)
        store.scans = pages(["user:1", "user:2"], ["user:3", "userx"])
        await model.scanFolder("user:")
        #expect(store.scanned.last?.pattern == "user:*")
        #expect(model.rows.first { $0.name == "user:" }?.content == .folder(count: 3, isComplete: true, isOpen: false))
        #expect(model.rows.first { $0.name == "b:" }?.content == .folder(count: 1, isComplete: false, isOpen: false))
        #expect(model.hasMore, "the scan of all keys has not moved")
    }

    @Test func thePatternOfAFolder() async {
        let model = browser()
        for (pattern, folder, expected) in [
            ("", "a*b?[c]\\:", #"a\*b\?\[c\]\\:*"#),
            ("*", "user:", "user:*"),
            ("user:*", "user:1:", "user:1:*"),
            ("user:1*", "user:", "user:1*"),
            ("*:cart", "user:", nil),
            ("order:*", "user:", nil),
        ] as [(String, KeyValueBytes, String?)] {
            model.pattern = pattern
            await model.startScan()
            #expect(model.pattern(for: folder) == expected, "\(pattern)")
        }
        model.pattern = ""
        await model.startScan()
        #expect(model.pattern(for: KeyValueBytes(Data([0x61, 0xFF, 0x3A]))) == "a?:*")
    }

    // MARK: Memory

    @Test func aFolderIsMeasuredInParts() async {
        store.scans = pages((0..<250).map { KeyValueBytes("a:\($0)") } + ["b"])
        let model = browser()
        await model.startScan()
        await model.measure(.folder("a:"))
        #expect(store.measured == [100, 100, 50])
        #expect(model.memory[.folder("a:")] == .init(bytes: 2500, measured: 250, keys: 250))
        #expect(model.measuring == nil)

        store.duringMemory = { model.cancelMeasuring() }
        await model.measure(.folder("a:"))
        #expect(store.measured.count == 4)
        #expect(model.measuring == nil)
    }

    @Test func aSumOutOfRangeIsTheLargestNumber() async {
        store.scans = pages(["a:1", "a:2"])
        store.bytesOfAKey = .max
        let model = browser()
        await model.startScan()
        await model.measure(.folder("a:"))
        #expect(model.memory[.folder("a:")] == .init(bytes: .max, measured: 2, keys: 2))
    }

    @Test func aRefusedMeasurementNamesTheCommand() async throws {
        store.scans = pages(["a:1"])
        let model = browser()
        await model.startScan()
        store.refusal = KeyValueServerError(message: "ERR unknown command")
        await model.measure(.key("a:1"))
        #expect(try #require(model.message).contains("MEMORY USAGE"))
        #expect(model.memory.isEmpty)
        store.refusal = nil
        await model.setOpen("a:", true)
        #expect(names(model) == ["a:", "1"])
    }

    // MARK: Keyboard and writes

    @Test func theArrowsWalkTheTree() async {
        store.scans = pages(["a:b:1", "c"])
        let model = browser()
        await model.startScan()
        model.select(.folder("a:"))
        await model.stepIn()
        #expect(names(model) == ["a:", "b:", "c"])
        await model.stepIn()
        #expect(model.selection == .folder("a:b:"))
        await model.stepIn()
        await model.stepIn()
        #expect(model.selection == .key("a:b:1"))
        await model.stepIn()
        #expect(model.selection == .key("a:b:1"))
        await model.stepOut()
        #expect(model.selection == .folder("a:b:"))
        await model.stepOut()
        #expect(names(model) == ["a:", "b:", "c"])
        await model.stepOut()
        #expect(model.selection == .folder("a:"))
        await model.stepOut()
        #expect(names(model) == ["a:", "c"])
    }

    @Test func aNewKeyIsShownWithoutAnotherScan() async {
        store.scans = pages(["a:1"])
        let model = browser()
        await model.startScan()
        #expect(await model.create(.create(key: "b:c:1", value: "v", ttl: nil)) == nil)
        #expect(model.selection == .key("b:c:1"))
        #expect(names(model) == ["a:", "b:", "c:", "1"])
        await model.delete("b:c:1")
        #expect(model.selection == nil)
        #expect(names(model) == ["a:"])
        #expect(store.scanned.count == 1)
    }

    /// The page that was on its way belongs to the scan before, and the keys
    /// of that one say nothing about how the new one is shown.
    @Test func aNewScanTakesNothingFromTheOneItEnds() async {
        let model = browser()
        store.scans = pages(["old:1", "old:2"])
        var next: Task<Void, Never>?
        store.duringScan = { [store] in
            guard store.scanned.count == 1 else { return }
            store.scans = [KeyValueScanPage(entries: [KeyValueEntry(key: "new", type: .string)], nextCursor: nil)]
            next = Task { await model.startScan() }
            await next?.value
        }
        await model.startScan()
        #expect(store.scanned.count == 2)
        #expect(names(model) == ["new"])
        #expect(model.count == 1)
        #expect(!model.isTree)
        #expect(!model.isScanning)
        #expect(!model.hasMore)
    }

    /// The keys that were on their way belong to the database that was left.
    @Test func aSwitchEndsTheScan() async {
        let model = browser()
        store.scans = pages(["old:1"], ["old:2"])
        var switching: Task<Void, Never>?
        store.duringScan = { [store] in
            guard store.scanned.count == 2 else { return }
            store.scans = [KeyValueScanPage(entries: [KeyValueEntry(key: "new", type: .string)], nextCursor: nil)]
            switching = Task { await model.switchDatabase(to: 1) }
            await switching?.value
        }
        await model.startScan()
        #expect(model.database == 1)
        #expect(names(model) == ["new"])
        #expect(!model.isScanning)
        #expect(!model.hasMore)
    }
}
