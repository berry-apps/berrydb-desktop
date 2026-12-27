import BerryDriverKit
import BerryKeyValueKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// A key-value server of one database, in memory: it holds the pages it was
/// given and refuses the writes it is told to.
@MainActor
final class FakeKeyValueStore {
    var pages: [KeyValueBytes: [KeyValuePage]] = [:]
    var scans: [KeyValueScanPage] = []
    var timeLeft: TimeInterval?
    /// Why the server does not tell the time left.
    var silence: (any Error)?
    var refusal: (any Error)?
    /// Runs while the server works on a write.
    var duringWrite: @MainActor () async -> Void = {}
    private(set) var writes: [KeyValueChangeSet] = []
    private(set) var reads = 0
    /// Runs before a scan answers, and before a measurement does.
    var duringScan: @MainActor () async -> Void = {}
    var duringMemory: @MainActor () -> Void = {}
    private(set) var scanned: [(pattern: String, cursor: String?)] = []
    private(set) var measured: [Int] = []
    /// The memory the server names for each key.
    var bytesOfAKey = 10

    var access: KeyValueAccess {
        KeyValueAccess(
            scan: { [self] pattern, cursor in
                scanned.append((pattern, cursor))
                let pages = scans
                await duringScan()
                let index = cursor.flatMap(Int.init) ?? 0
                return pages.indices.contains(index) ? pages[index] : KeyValueScanPage(entries: [], nextCursor: nil)
            },
            page: { [self] key, next in
                reads += 1
                let parts = pages[key] ?? []
                let index = next.flatMap(Int.init) ?? 0
                return parts.indices.contains(index) ? parts[index] : KeyValuePage(value: .none)
            },
            ttl: { [self] _ in
                if let silence { throw silence }
                return timeLeft
            },
            memory: { [self] keys in
                duringMemory()
                if let refusal { throw refusal }
                measured.append(keys.count)
                return keys.map { _ in bytesOfAKey }
            },
            write: { [self] change in
                await duringWrite()
                if let refusal { throw refusal }
                writes.append(change)
            },
            selectDatabase: { _ in nil }
        )
    }

    func open(_ key: KeyValueBytes, now: @escaping () -> Date = Date.init) async -> KeyValueDetailModel {
        let model = KeyValueDetailModel(key: key, access: access, now: now)
        await model.load()
        return model
    }
}

@MainActor
@Suite("Editing a key")
struct KeyValueDetailTests {
    private let store = FakeKeyValueStore()
    private let json = #"{"b":1.50,"a":[true]}"#

    private func string(_ text: String) -> KeyValuePage {
        KeyValuePage(value: .string(KeyValueBytes(text)), total: text.utf8.count)
    }

    @Test func lookingAtJSONChangesNothing() async {
        store.pages["k"] = [string(json)]
        let model = await store.open("k")
        #expect(model.isJSON)
        #expect(model.form == .json)
        #expect(model.json.text == "{\n  \"b\": 1.50,\n  \"a\": [\n    true\n  ]\n}")
        #expect(!model.isDirty)
        #expect(!model.canSave)
        await model.select(.text)
        #expect(model.text == json)
        await model.select(.json)
        #expect(!model.isDirty)
        await model.save()
        #expect(store.writes.isEmpty)
    }

    @Test func whatStandsInTheEditorIsSaved() async {
        store.pages["k"] = [string(json)]
        let model = await store.open("k")
        let typed = model.json.text.replacingOccurrences(of: "1.50", with: "2")
        model.json.text = typed
        #expect(model.canSave)
        await model.save()
        #expect(store.writes == [.stringReplace(key: "k", value: KeyValueBytes(typed), expected: KeyValueBytes(json))])
        #expect(!model.isDirty)
        #expect(model.json.text == typed)
        #expect(model.total == typed.utf8.count)

        // The next save expects what the last one wrote, and a text brought
        // back to an older state is saved as it reads.
        model.json.text = typed + "\n"
        await model.save()
        #expect(store.writes.last == .stringReplace(key: "k", value: KeyValueBytes(typed + "\n"), expected: KeyValueBytes(typed)))
    }

    @Test func oneLineIsSavedAsOneLine() async {
        store.pages["k"] = [string(json)]
        let model = await store.open("k")
        model.json.text = model.json.text.replacingOccurrences(of: "true", with: "false")
        await model.makeOneLine()
        #expect(model.form == .text)
        await model.save()
        #expect(store.writes == [
            .stringReplace(key: "k", value: #"{"b":1.50,"a":[false]}"#, expected: KeyValueBytes(json)),
        ])
        #expect(model.form == .text)
    }

    /// The text form takes any text, the JSON form only a document.
    @Test func brokenJSONIsSavedOnlyAsText() async {
        store.pages["k"] = [string(json)]
        let model = await store.open("k")
        model.json.text = "{"
        #expect(!model.canSave)
        await model.select(.text)
        #expect(model.text == "{")
        #expect(model.canSave)
    }

    @Test func plainTextIsNoJSON() async {
        store.pages = ["a": [string("12")], "b": [string("{ no")], "c": [string(" [1]\n")]]
        #expect(await !store.open("a").isJSON)
        #expect(await !store.open("b").isJSON)
        #expect(await store.open("c").isJSON)
    }

    @Test func aChangeByAnotherStopsTheSave() async {
        store.pages["k"] = [string("old")]
        let model = await store.open("k")
        model.text = "mine"
        store.refusal = KeyValueWriteError.valueChanged(now: "theirs")
        await model.save()
        #expect(model.conflict == "theirs")
        #expect(model.text == "mine")
        #expect(model.message != nil)
        #expect(!model.canSave)

        store.refusal = nil
        await model.resolveConflict(keepingTyped: true)
        #expect(model.conflict == nil)
        #expect(model.text == "mine")
        await model.save()
        #expect(store.writes == [.stringReplace(key: "k", value: "mine", expected: "theirs")])
    }

    @Test func theServersValueCanTakeThePlaceOfTheTyped() async {
        store.pages["k"] = [string("old")]
        let model = await store.open("k")
        model.text = "mine"
        store.refusal = KeyValueWriteError.valueChanged(now: "theirs")
        await model.save()
        await model.resolveConflict(keepingTyped: false)
        #expect(model.text == "theirs")
        #expect(!model.isDirty)
    }

    /// Deleted, or a key of another type by now: there is nothing to save to,
    /// and the text can still be copied.
    @Test(arguments: [
        KeyValuePage(value: .none),
        KeyValuePage(value: .list(["a"]), total: 1),
        KeyValuePage(value: .string("start"), total: 5_000_000, next: "1"),
    ])
    func aReplacedKeyKeepsTheTypedText(_ page: KeyValuePage) async {
        store.pages["k"] = [string("old")]
        let model = await store.open("k")
        model.text = "mine"
        store.refusal = KeyValueWriteError.valueChanged(now: nil)
        store.pages["k"] = [page]
        await model.save()
        #expect(model.orphanedText == "mine")
        #expect(!model.isEditable)
        #expect(model.state == (page.value == .none ? .missing : .shown))
        await model.discardTyped()
        #expect(model.orphanedText == nil)
        #expect(!model.isDirty)
    }

    @Test func aRefusedSaveKeepsTheText() async {
        store.pages["k"] = [string("old")]
        let model = await store.open("k")
        model.text = "mine"
        store.refusal = KeyValueServerError(message: "NOPERM no permission")
        await model.save()
        #expect(model.message == "NOPERM no permission")
        #expect(model.text == "mine")
        #expect(model.canSave)
    }

    @Test func typingDuringASaveIsKept() async {
        store.pages["k"] = [string("old")]
        let model = await store.open("k")
        model.text = "one"
        store.duringWrite = { model.text = "one two" }
        await model.save()
        #expect(model.text == "one two")
        #expect(model.isDirty)
        #expect(model.savingChange == .stringReplace(key: "k", value: "one two", expected: "one"))
    }

    @Test func bytesThatAreNoTextCannotBeEdited() async {
        store.pages["k"] = [KeyValuePage(value: .string(KeyValueBytes(Data([0xFF, 0x7B]))), total: 2)]
        let model = await store.open("k")
        #expect(!model.isEditable)
        #expect(!model.isDirty)
        #expect(model.savingChange == nil)
    }

    @Test func aLongStringIsEditableOnceItIsWhole() async {
        store.pages["k"] = [
            KeyValuePage(value: .string("[1"), total: 2_000_000, next: "1"),
            KeyValuePage(value: .string("[1, 2]"), total: 6),
        ]
        let model = await store.open("k")
        #expect(!model.isEditable)
        #expect(!model.isJSON)
        await model.loadMore()
        #expect(model.isEditable)
        #expect(model.isJSON)
    }

    // MARK: Members

    private func field(_ name: KeyValueBytes, _ value: KeyValueBytes) -> KeyValueField { KeyValueField(name: name, value: value) }

    /// A field the server names twice is shown once.
    @Test func aHashComesInParts() async {
        store.pages["h"] = [
            KeyValuePage(value: .hash([field("b", "2"), field("a", "1")]), total: 3, next: "1"),
            KeyValuePage(value: .hash([field("a", "1"), field("c", "3")]), total: 3),
        ]
        let model = await store.open("h")
        #expect(model.rows.map(\.name) == ["a", "b"])
        #expect(model.total == 3)
        #expect(model.hasMore)
        await model.loadMore()
        #expect(model.rows.map(\.name) == ["a", "b", "c"])
        #expect(Set(model.rows.map(\.id)).count == 3)
        #expect(!model.hasMore)
    }

    /// A row shows the start of a long value, and copies and opens all of it.
    @Test func aLongItemIsCopiedAndShownWhole() async throws {
        let job = #"{"job":"\#(String(repeating: "ab ", count: 1700))"}"#
        let noText: [UInt8] = [0xFF] + Array(repeating: 0x61, count: 5000)
        let raw = KeyValueBytes(Data(noText))
        store.pages["l"] = [KeyValuePage(value: .list([KeyValueBytes(job), raw, "short", "two\nlines"]), total: 4)]
        let values = await store.open("l").rows.compactMap(\.value)
        try #require(values.count == 4)
        #expect(values[0].rowText.count < 500)
        #expect(values[0].copied == job)
        #expect(values[0].viewed == .text(job))
        #expect(try KeyValueCommandLine.arguments(of: values[1].copied) == [raw])
        #expect(values[1].viewed == .bytes(raw.data))
        #expect(values.map(\.isLongForRow) == [true, true, false, true])
    }

    @Test func aFieldIsEditedInItsRow() async throws {
        store.pages["h"] = [KeyValuePage(value: .hash([field("a", "1"), field("b", "2")]), total: 2)]
        let model = await store.open("h")
        model.beginEditing(try #require(model.rows.first))
        #expect(model.memberChange == nil)
        model.edit?.text = "one"
        #expect(model.isDirty)
        store.refusal = KeyValueWriteError.valueChanged(now: "theirs")
        await model.saveMember()
        #expect(model.edit?.text == "one")
        #expect(model.rows.first?.value == "theirs")
        store.refusal = nil
        await model.saveMember()
        #expect(store.writes == [.hashFieldReplace(key: "h", field: "a", value: "one", expected: "theirs")])
        #expect(model.edit == nil)
        #expect(model.rows.map(\.value) == ["one", "2"])
        #expect(store.reads == 1)
    }

    @Test func aFieldThatIsGoneKeepsTheTypedText() async throws {
        store.pages["h"] = [KeyValuePage(value: .hash([field("a", "1"), field("b", "2")]), total: 2)]
        let model = await store.open("h")
        model.beginEditing(try #require(model.rows.first))
        model.edit?.text = "one"
        store.refusal = KeyValueWriteError.valueChanged(now: nil)
        await model.saveMember()
        #expect(model.rows.map(\.name) == ["b"])
        #expect(model.edit?.text == "one")
        #expect(model.memberChange == nil)
    }

    /// The key goes with its last member, and the editor with the key.
    @Test func theLastMemberThatIsGoneKeepsTheTypedText() async throws {
        store.pages["h"] = [KeyValuePage(value: .hash([field("a", "1")]), total: 1)]
        let model = await store.open("h")
        model.beginEditing(try #require(model.rows.first))
        model.edit?.text = "one"
        #expect(model.orphanedText == nil)
        store.refusal = KeyValueWriteError.valueChanged(now: nil)
        await model.saveMember()
        #expect(model.state == .missing)
        #expect(model.orphanedText == "one")
        await model.discardTyped()
        #expect(model.orphanedText == nil)
        #expect(!model.isDirty)
    }

    @Test func aMemberTypedWhileTheKeyExpiresKeepsItsText() async throws {
        var now = Date(timeIntervalSince1970: 1000)
        store.pages["z"] = [KeyValuePage(value: .sortedSet([SortedSetMember(member: "m", score: 2)]), total: 1, timeLeft: 5)]
        let model = await store.open("z", now: { now })
        model.beginEditing(try #require(model.rows.first))
        model.edit?.text = "3"
        now = Date(timeIntervalSince1970: 1006)
        store.pages["z"] = nil
        await model.timeIsUp()
        #expect(model.state == .expired)
        #expect(model.orphanedText == "3")
    }

    /// Load More can find a key of another type under the name.
    @Test(arguments: [KeyValuePage(value: .none), KeyValuePage(value: .string("s"), total: 1), KeyValuePage(value: .list(["a"]), total: 1)])
    func aMemberOfAReplacedKeyKeepsItsText(_ page: KeyValuePage) async throws {
        store.pages["h"] = [KeyValuePage(value: .hash([field("a", "1")]), total: 2, next: "1"), page]
        let model = await store.open("h")
        model.beginEditing(try #require(model.rows.first))
        model.edit?.text = "one"
        await model.loadMore()
        #expect(model.edit?.text == "one")
        #expect(model.isDirty)
        // Beside the members of a list its editor is still there.
        #expect(model.orphanedText == (page.value.type == .list ? nil : "one"))
        #expect(model.memberChange == nil)
    }

    @Test func typingDuringTheSaveOfAMemberIsKept() async throws {
        store.pages["h"] = [KeyValuePage(value: .hash([field("a", "1")]), total: 1)]
        let model = await store.open("h")
        model.beginEditing(try #require(model.rows.first))
        model.edit?.text = "one"
        store.duringWrite = { model.edit?.text = "one more" }
        await model.saveMember()
        #expect(model.rows.first?.value == "one")
        #expect(model.edit?.text == "one more")
        store.duringWrite = {}
        await model.saveMember()
        #expect(model.edit == nil)
        #expect(store.writes.last == .hashFieldReplace(key: "h", field: "a", value: "one more", expected: "one"))
    }

    @Test func whatWasTypedToBeAddedCanBeCopiedWhenTheKeyIsGone() async {
        store.pages["h"] = [KeyValuePage(value: .hash([field("a", "1")]), total: 1)]
        let model = await store.open("h")
        model.addition = .init(name: "b", value: "2")
        #expect(model.orphanedText == nil)
        store.refusal = KeyValueWriteError.keyMissing
        let isAdded = await model.add(.hashFieldSet(key: "h", field: "b", value: "2"))
        #expect(!isAdded)
        #expect(model.state == .missing)
        #expect(model.orphanedText == "b\n2")
        await model.discardTyped()
        #expect(model.orphanedText == nil)
    }

    /// It has an expiry and can be deleted, only its value is not read.
    @Test func aValueOfAModuleIsNotSaidToBeMissing() async {
        store.pages["j"] = [KeyValuePage(value: .other(type: "ReJSON-RL"), timeLeft: 60)]
        let model = await store.open("j")
        #expect(model.state == .shown)
        #expect(model.type == .other("ReJSON-RL"))
        #expect(model.expiresAt != nil)
        #expect(model.rows.isEmpty)
    }

    @Test func aScoreIsANumber() async throws {
        store.pages["z"] = [KeyValuePage(value: .sortedSet([SortedSetMember(member: "m", score: 2)]), total: 1)]
        let model = await store.open("z")
        model.beginEditing(try #require(model.rows.first))
        #expect(model.edit?.text == "2")
        for text in ["", "two", "nan"] {
            model.edit?.text = text
            #expect(model.memberChange == nil)
        }
        model.edit?.text = "-1.5"
        await model.saveMember()
        #expect(store.writes == [.sortedSetScore(key: "z", member: "m", score: -1.5, expected: 2)])
        #expect(model.rows.first?.score == -1.5)
    }

    @Test func removingTheLastMemberRemovesTheKey() async throws {
        store.pages["s"] = [KeyValuePage(value: .set(["m"]), total: 1)]
        let model = await store.open("s")
        await model.remove(try #require(model.rows.first))
        #expect(store.writes == [.setRemove(key: "s", member: "m")])
        #expect(model.state == .missing)
    }

    @Test func aRefusedListItemShowsTheListAsItIs() async throws {
        store.pages["l"] = [KeyValuePage(value: .list(["a", "b"]), total: 2)]
        let model = await store.open("l")
        store.pages["l"] = [KeyValuePage(value: .list(["new", "a", "b"]), total: 3)]
        store.refusal = KeyValueWriteError.listChanged
        await model.remove(try #require(model.rows.first))
        #expect(model.rows.map(\.value) == ["new", "a", "b"])
        #expect(model.message == KeyValueWriteGate.message(for: KeyValueWriteError.listChanged))
    }

    // MARK: Time left

    @Test func aKeyWhoseTimeIsUpOffersNoEdit() async {
        var now = Date(timeIntervalSince1970: 1000)
        store.pages["k"] = [KeyValuePage(value: .string("v"), total: 1, timeLeft: 5)]
        let model = await store.open("k", now: { now })
        #expect(model.expiresAt == Date(timeIntervalSince1970: 1005))
        model.text = "typed"
        await model.timeIsUp()
        #expect(model.state == .shown)

        now = Date(timeIntervalSince1970: 1006)
        store.pages["k"] = nil
        await model.timeIsUp()
        #expect(model.state == .expired)
        #expect(!model.isEditable)
        #expect(model.savingChange == nil)
        #expect(await !model.changeExpiry(.persist(key: "k")))
        #expect(store.writes.isEmpty)
        #expect(model.orphanedText == "typed")
    }

    /// The server has not said that the key is gone.
    @Test func aKeyIsNotSaidToHaveExpiredWhileTheServerIsSilent() async {
        var now = Date(timeIntervalSince1970: 1000)
        store.pages["k"] = [KeyValuePage(value: .string("v"), total: 1, timeLeft: 5)]
        let model = await store.open("k", now: { now })
        model.text = "typed"
        now = Date(timeIntervalSince1970: 1006)
        store.silence = KeyValueConnectionError.lost
        await model.timeIsUp()
        #expect(model.state == .timeUp)
        #expect(model.message == L("Connection lost"))
        #expect(model.savingChange == nil)
        #expect(model.orphanedText == "typed")
        store.silence = nil
        store.timeLeft = 60
        await model.readTimeLeft()
        #expect(model.state == .shown)
        #expect(model.message == nil)
        #expect(model.text == "typed")
        now = Date(timeIntervalSince1970: 1067)
        (store.timeLeft, store.pages["k"]) = (nil, nil)
        await model.timeIsUp()
        #expect(model.state == .expired)
    }

    @Test func aKeyThatWasGivenMoreTimeGoesOn() async {
        var now = Date(timeIntervalSince1970: 1000)
        store.pages["k"] = [KeyValuePage(value: .string("v"), total: 1, timeLeft: 5)]
        let model = await store.open("k", now: { now })
        now = Date(timeIntervalSince1970: 1006)
        store.timeLeft = 60
        await model.timeIsUp()
        #expect(model.state == .shown)
        #expect(model.expiresAt == Date(timeIntervalSince1970: 1066))
    }

    @Test func anExpiryOfNowOrBeforeIsNotOffered() {
        let now = Date(timeIntervalSince1970: 1000)
        func change(
            _ choice: KeyValueExpiryEditor.Choice, _ amount: String = "", _ unit: KeyValueExpiryEditor.TimeUnit = .seconds, at moment: Double = 0
        ) -> KeyValueChangeSet? {
            KeyValueExpiryEditor.change(choice, key: "k", amount: amount, unit: unit, moment: Date(timeIntervalSince1970: moment), now: now)
        }
        for text in ["0", "-5", "0.5", "", "soon"] { #expect(change(.after, text) == nil) }
        #expect(change(.after, "90") == .expire(key: "k", ttl: 90))
        #expect(change(.after, "1.5", .hours) == .expire(key: "k", ttl: 5400))
        #expect(change(.after, "7", .days) == .expire(key: "k", ttl: 604_800))
        #expect(change(.after, "9000000000000000000", .days) == nil, "more than the command can say")
        #expect(change(.at, at: 1000) == nil)
        #expect(change(.at, at: 2000) == .expireAt(key: "k", date: Date(timeIntervalSince1970: 2000)))
        #expect(change(.never) == .persist(key: "k"))
    }

    // MARK: The browser

    @Test func anUnsavedTextOutlivesTheSelectionAndTheDatabase() async {
        store.pages = ["a": [string("1")], "b": [string("2")]]
        let browser = KeyBrowserModel(capabilities: .init(write: true), database: 0, settings: .init(profileID: nil, defaults: .standard), access: store.access)
        browser.select(.key("a"))
        await browser.selected?.load()
        browser.selected?.text = "typed"
        browser.select(.key("b"))
        #expect(browser.unsavedKeys == ["a"])
        await browser.switchDatabase(to: 1)
        #expect(browser.selected == nil)
        browser.select(.key("a"))
        await browser.selected?.load()
        #expect(browser.selected?.text == "1", "a key of another database")
        await browser.switchDatabase(to: 0)
        browser.select(.key("a"))
        #expect(browser.selected?.text == "typed")
        await browser.delete("a")
        #expect(browser.unsavedKeys.isEmpty)
    }

    @Test func disconnectingNamesTheUnsavedKey() async throws {
        KeyValueRegistry.register(StubKeys.self)
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.connectKeyValue(profile: ConnectionProfile(driverID: StubKeys.id.rawValue, name: "cache"))
        defer { vm.disconnect() }
        let browser = try #require(vm.keyWorkspace?.browser)
        browser.select(.key("session:1"))
        await browser.selected?.load()
        #expect(vm.unsavedWork(before: .disconnecting).items.isEmpty)
        browser.selected?.text = "typed"
        #expect(vm.unsavedWork(before: .disconnecting).items == [.text(of: "session:1")])
        #expect(vm.unsavedWork(in: [], before: .closingTabs).items.isEmpty)
    }
}
