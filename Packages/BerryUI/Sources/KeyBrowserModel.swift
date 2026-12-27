import BerryDriverKit
import BerryKeyValueKit
import Foundation
import Observation

/// How the keys of a connection are shown. Kept for each profile, in user
/// defaults, so that the store needs no migration.
struct KeyBrowserSettings {
    static let defaultSeparator = ":"

    let profileID: UUID?
    let defaults: UserDefaults

    private func defaultsKey(of setting: String) -> String? {
        profileID.map { "berry.keyBrowser.\(setting).\($0.uuidString)" }
    }

    /// Nil while nobody has chosen.
    var showsTree: Bool? {
        get { defaultsKey(of: "tree").flatMap { defaults.object(forKey: $0) as? Bool } }
        nonmutating set { if let key = defaultsKey(of: "tree") { defaults.set(newValue, forKey: key) } }
    }

    var separator: String {
        get { defaultsKey(of: "separator").flatMap { defaults.string(forKey: $0) } ?? Self.defaultSeparator }
        nonmutating set { if let key = defaultsKey(of: "separator") { defaults.set(newValue, forKey: key) } }
    }
}

/// The keys of one key-value connection, and what is open of them. The
/// workspace holds it, so that it outlives the views.
@MainActor
@Observable
final class KeyBrowserModel {
    typealias Row = KeySpaceIndex.Row

    private struct Place: Hashable {
        let database: Int
        let key: KeyValueBytes
    }

    /// The memory of a key, or of the keys found below a folder.
    struct Memory: Equatable {
        var bytes = 0
        var measured = 0
        let keys: Int
    }

    /// One press of Load More finds about this many keys. Few keys match a
    /// narrow pattern, and then it gives up after `maxCalls`.
    static let keysPerStep = 500
    static let maxCalls = 50
    static let keysPerMeasurement = 100

    let capabilities: KeyValueCapabilities
    var pattern = ""
    private(set) var rows: [Row] = []
    private(set) var count = 0
    /// Whether a scan of all keys has not come to its end.
    private(set) var hasMore = false
    /// Whether the keys were scanned with a pattern that not every key has.
    private(set) var isFiltered = false
    private(set) var isScanning = false
    private(set) var message: String?
    private(set) var database: Int
    /// The list still shows the keys of the database that is being left.
    private(set) var isSwitchingDatabase = false
    private(set) var isDeleting = false
    private(set) var isTree: Bool
    private(set) var separator: String
    private(set) var selection: Row.ID?
    private(set) var selected: KeyValueDetailModel?
    private(set) var memory: [Row.ID: Memory] = [:]
    private(set) var measuring: Row.ID?
    /// Changes when the list should bring the selection into view.
    private(set) var reveals = 0

    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var scannedPattern = ""
    /// The scan under way. An older one stops after its current call.
    @ObservationIgnored private var scan = 0
    /// How often the keys were read from the start.
    @ObservationIgnored private var starts = 0
    @ObservationIgnored private var measurement = 0
    @ObservationIgnored private var refreshes = 0
    @ObservationIgnored private var hasScanned = false
    @ObservationIgnored private let index = KeySpaceIndex()
    @ObservationIgnored private let access: KeyValueAccess
    @ObservationIgnored private let settings: KeyBrowserSettings
    /// The open keys with something typed that is not saved. The same key can
    /// be in more than one database.
    @ObservationIgnored private var drafts: [Place: KeyValueDetailModel] = [:]

    init(capabilities: KeyValueCapabilities, database: Int, settings: KeyBrowserSettings, access: KeyValueAccess) {
        self.capabilities = capabilities
        self.database = database
        self.access = access
        self.settings = settings
        isTree = settings.showsTree ?? false
        separator = settings.separator
    }

    // MARK: Scanning

    func scanIfNew() async {
        if !hasScanned { await startScan() }
    }

    /// Reads the keys from the start.
    func startScan() async {
        hasScanned = true
        // A page of the older scan must not come in behind `removeAll`.
        scan += 1
        starts += 1
        (cursor, scannedPattern) = (nil, pattern)
        isFiltered = !["", "*"].contains(pattern)
        cancelMeasuring()
        memory = [:]
        // Folders that are new to it are not split before the first page
        // has said whether there are any.
        await index.removeAll()
        await index.split(by: isTree ? KeyValueBytes(separator) : nil)
        await run(pattern: pattern, isWhole: true, isFirst: true) { found, calls in
            found >= Self.keysPerStep || calls >= Self.maxCalls
        }
    }

    func loadMore() async {
        await run(pattern: scannedPattern, isWhole: true) { found, calls in found >= Self.keysPerStep || calls >= Self.maxCalls }
    }

    func scanAll() async {
        await run(pattern: scannedPattern, isWhole: true) { _, _ in false }
    }

    /// What was found since the list was drawn last is shown.
    @discardableResult
    func stopScan() -> Task<Void, Never> {
        scan += 1
        isScanning = false
        return Task { await refresh() }
    }

    /// The pattern for the keys below `folder` that match what was scanned;
    /// nil when no single pattern says that.
    func pattern(for folder: KeyValueBytes) -> String? {
        let below = Self.escaped(folder)
        if ["", "*", below + "*"].contains(scannedPattern) { return below + "*" }
        guard scannedPattern.hasSuffix("*"), !scannedPattern.hasSuffix("\\*") else { return nil }
        let start = String(scannedPattern.dropLast())
        guard !start.contains(where: { "*?[\\".contains($0) }) else { return nil }
        if folder.data.starts(with: Data(start.utf8)) { return below + "*" }
        return Data(start.utf8).starts(with: folder.data) ? scannedPattern : nil
    }

    /// As a pattern that only the same bytes match. A byte that is no text
    /// becomes `?`, which stands for any one:
    /// https://redis.io/docs/latest/commands/keys/
    static func escaped(_ prefix: KeyValueBytes) -> String {
        guard let text = prefix.text else {
            return prefix.data.map { byte in
                byte < 0x80 ? escaped(KeyValueBytes(Data([byte]))) : "?"
            }.joined()
        }
        return text.reduce(into: "") { result, character in
            if "*?[]\\".contains(character) { result.append("\\") }
            result.append(character)
        }
    }

    /// Reads every key below a folder, without the rest of the database being
    /// shown.
    func scanFolder(_ folder: KeyValueBytes) async {
        guard let below = pattern(for: folder) else { return }
        await run(pattern: below, isWhole: false, folder: folder) { _, _ in false }
    }

    private func run(
        pattern: String, isWhole: Bool, folder: KeyValueBytes = "", isFirst: Bool = false,
        until isEnough: (_ found: Int, _ calls: Int) -> Bool
    ) async {
        scan += 1
        let run = scan, start = starts
        isScanning = true
        message = nil
        var cursor = isWhole ? self.cursor : nil
        var found = 0, calls = 0, isWaitingForKeys = isFirst
        var shown = ContinuousClock.now
        do {
            repeat {
                let page = try await access.scan(pattern, cursor)
                guard run == scan else { return }
                cursor = page.nextCursor
                if isWhole { (self.cursor, hasMore) = (cursor, cursor != nil) }
                // A `?` in the pattern of a folder can match other bytes.
                let entries = page.entries.filter { $0.key.data.starts(with: folder.data) }
                calls += 1
                found += entries.count
                await index.add(entries)
                if isWaitingForKeys, !entries.isEmpty {
                    isWaitingForKeys = false
                    await chooseView(for: entries)
                }
                // The keys of a scan that began meanwhile are not complete.
                if cursor == nil, start == starts { await index.markComplete(folder) }
                guard run == scan else {
                    // Stop keeps the page that was on its way into the list.
                    if start == starts { await refresh() }
                    return
                }
                // Four times a second, whatever the speed of the server.
                if shown.duration(to: .now) > .milliseconds(250) {
                    await refresh()
                    shown = .now
                }
            } while cursor != nil && run == scan && !isEnough(found, calls)
        } catch {
            guard run == scan else { return }
            message = KeyValueWriteGate.message(for: error)
        }
        await refresh()
        if run == scan { isScanning = false }
    }

    /// A tree when the first keys have the separator, unless somebody chose.
    private func chooseView(for entries: [KeyValueEntry]) async {
        guard settings.showsTree == nil, !separator.isEmpty else { return }
        let separator = Data(separator.utf8)
        isTree = entries.contains { $0.key.data.range(of: separator) != nil }
        await index.split(by: isTree ? KeyValueBytes(separator) : nil)
    }

    // MARK: Tree and list

    func setTree(_ isTree: Bool) async {
        settings.showsTree = isTree
        self.isTree = isTree
        await rearrange()
    }

    func setSeparator(_ separator: String) async {
        guard !separator.isEmpty, separator != self.separator else { return }
        settings.separator = separator
        self.separator = separator
        await rearrange()
    }

    private func rearrange() async {
        await index.split(by: isTree ? KeyValueBytes(separator) : nil)
        if isTree, case .key(let key) = selection { await index.reveal(key) }
        await refresh()
        reveals += 1
    }

    func setOpen(_ folder: KeyValueBytes, _ isOpen: Bool) async {
        await index.setOpen(folder, isOpen)
        await refresh()
    }

    func showMore(of folder: KeyValueBytes) async {
        await index.showMore(of: folder)
        await refresh()
    }

    private func refresh() async {
        refreshes += 1
        let started = refreshes
        let kept: KeyValueBytes? = switch selection {
        case .key(let key), .folder(let key): key
        case .more, nil: nil
        }
        let rows = await index.rows(keeping: kept)
        let count = await index.count
        // One that was asked for later knows more.
        guard started == refreshes else { return }
        if self.rows != rows { self.rows = rows }
        self.count = count
    }

    /// What the arrow to the right does: opens a folder, and in an open one
    /// goes to its first row.
    func stepIn() async {
        guard let place = rows.firstIndex(where: { $0.id == selection }), case .folder(let folder) = rows[place].id else { return }
        if case .folder(_, _, isOpen: true) = rows[place].content {
            if rows.indices.contains(place + 1) { select(rows[place + 1].id) }
        } else {
            await setOpen(folder, true)
        }
    }

    /// Closes a folder, and from anything else goes to the folder it is in.
    func stepOut() async {
        guard let place = rows.firstIndex(where: { $0.id == selection }) else { return }
        if case .folder(let folder) = rows[place].id, case .folder(_, _, isOpen: true) = rows[place].content {
            return await setOpen(folder, false)
        }
        if let parent = rows[..<place].last(where: { $0.level < rows[place].level }) { select(parent.id) }
    }

    // MARK: Selection

    func select(_ id: Row.ID?) {
        guard id != selection else { return }
        if case .more = id { return }
        keepDraft()
        selection = id
        selected = nil
        if case .key(let key) = id {
            selected = drafts.removeValue(forKey: Place(database: database, key: key)) ?? KeyValueDetailModel(key: key, access: access)
        }
    }

    private func keepDraft() {
        if let selected, selected.isDirty { drafts[Place(database: database, key: selected.key)] = selected }
    }

    /// Shows a key that is known from elsewhere, whether it was scanned or
    /// not.
    func open(_ key: KeyValueBytes) async {
        select(.key(key))
        if isTree { await index.reveal(key) }
        await refresh()
        reveals += 1
    }

    /// The keys with something typed that would be lost with the connection.
    var unsavedKeys: [String] {
        let open = selected.map { $0.isDirty ? [$0.key] : [] } ?? []
        return (open + drafts.keys.map(\.key)).sorted().map(\.display)
    }

    // MARK: Memory

    /// Asks for the keys found so far below a folder, a part at a time.
    func measure(_ id: Row.ID) async {
        cancelMeasuring()
        let run = measurement
        let keys: [KeyValueBytes]
        switch id {
        case .key(let key): keys = [key]
        case .folder(let folder): keys = await index.keys(below: folder)
        case .more: return
        }
        guard run == measurement else { return }
        measuring = id
        message = nil
        var sum = Memory(keys: keys.count)
        memory[id] = sum
        for start in stride(from: 0, to: keys.count, by: Self.keysPerMeasurement) {
            do {
                let part = Array(keys[start..<min(start + Self.keysPerMeasurement, keys.count)])
                let sizes = try await access.memory(part)
                guard run == measurement else { return }
                sum.bytes = sizes.compactMap { $0 }.reduce(sum.bytes) { $0.addingWithinRange($1) }
                sum.measured += part.count
                memory[id] = sum
            } catch {
                guard run == measurement else { return }
                message = L("MEMORY USAGE did not work: \(KeyValueWriteGate.message(for: error))")
                if sum.measured == 0 { memory[id] = nil }
                break
            }
        }
        measuring = nil
    }

    /// What was measured until then stays, with the number of its keys.
    func cancelMeasuring() {
        measurement += 1
        measuring = nil
    }

    // MARK: Writing

    func create(_ change: KeyValueChangeSet) async -> String? {
        do {
            try await access.write(change)
        } catch {
            return KeyValueWriteGate.message(for: error)
        }
        if case .create(let key, _, _) = change {
            await index.add([KeyValueEntry(key: key, type: .string)])
            await open(key)
        }
        return nil
    }

    /// The write asks before it where the protection policy says so; the view
    /// shows no confirmation of its own, so every write to the store is
    /// confirmed in one place. A declined one comes back as an error and
    /// leaves the list as it is.
    func delete(_ key: KeyValueBytes) async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        let place = Place(database: database, key: key)
        do {
            message = nil
            try await access.write(.delete(key: key))
        } catch {
            return message = KeyValueWriteGate.message(for: error)
        }
        drafts[place] = nil
        // Another database can have been chosen since.
        guard place.database == database else { return }
        if selection == .key(key) { (selection, selected) = (nil, nil) }
        await index.remove(key)
        await refresh()
    }

    /// A failed switch leaves the database, and so the picker, as it was.
    func switchDatabase(to next: Int) async {
        guard next != database, !isSwitchingDatabase else { return }
        stopScan()
        cancelMeasuring()
        isSwitchingDatabase = true
        if let problem = await access.selectDatabase(next) {
            message = problem
            isSwitchingDatabase = false
            return
        }
        // A different database is an entirely different key space. A refresh
        // under way still brings the keys of the one that was left.
        refreshes += 1
        keepDraft()
        (selection, selected, rows, count, hasMore) = (nil, nil, [], 0, false)
        database = next
        isSwitchingDatabase = false
        await startScan()
    }
}
