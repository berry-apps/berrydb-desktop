import BerryKeyValueKit
import Foundation

/// The keys scanned so far, as folders of the prefixes they share. It works
/// off the main thread and splits only the folders that are open, so that a
/// million keys can come in while the list is in use.
actor KeySpaceIndex {
    struct Row: Identifiable, Equatable, Sendable {
        enum ID: Hashable, Sendable {
            /// The shared start of the names, with the separator at its end.
            case folder(KeyValueBytes)
            case key(KeyValueBytes)
            case more(KeyValueBytes)
        }

        enum Content: Equatable, Sendable {
            /// How many keys were found below it, and whether these are all.
            case folder(count: Int, isComplete: Bool, isOpen: Bool)
            case key(KeyValueType)
            /// Stands for the rows of a level that are not shown.
            case more(hidden: Int)
        }

        let id: ID
        let content: Content
        /// 0 at the top.
        let level: Int
        /// What tells it from the others of its level.
        let name: KeyValueBytes
    }

    private final class Folder {
        /// Where the names of its content begin in a key.
        let start: Int
        var count = 0
        /// Its keys while nobody has looked into it.
        var unsorted: [Int32] = []
        var isSplit = false
        var folders: [Data: Folder] = [:]
        var names = SortedList<KeyValueBytes>()
        var keys = SortedList<Int32>()

        init(start: Int) { self.start = start }
    }

    /// Sorts what is new and merges it in, so that a page of keys does not
    /// sort a million again.
    private struct SortedList<Element> {
        private(set) var sorted: [Element] = []
        private var new: [Element] = []

        mutating func append(_ element: Element) { new.append(element) }

        mutating func merge(by isLess: (Element, Element) -> Bool) {
            guard !new.isEmpty else { return }
            new.sort(by: isLess)
            var merged: [Element] = []
            merged.reserveCapacity(sorted.count + new.count)
            var done = 0
            for element in new {
                var low = done, high = sorted.count
                while low < high {
                    let middle = (low + high) / 2
                    if isLess(sorted[middle], element) { low = middle + 1 } else { high = middle }
                }
                merged += sorted[done..<low]
                merged.append(element)
                done = low
            }
            merged += sorted[done...]
            (sorted, new) = (merged, [])
        }
    }

    /// A list view with a row for each key of a large level takes seconds to
    /// lay out, so each level shows this many at first.
    static let firstRows = 500

    /// Nil where a key was deleted.
    private var entries: [KeyValueEntry?] = []
    private var indices: [KeyValueBytes: Int32] = [:]
    private var separator: Data?
    private var root = Folder(start: 0)
    private var open: Set<KeyValueBytes> = []
    private var limits: [KeyValueBytes: Int] = [:]
    /// The prefixes whose keys are all here.
    private var complete: Set<KeyValueBytes> = []

    var count: Int { indices.count }

    /// Which folders are open stays, for the same keys come again.
    func removeAll() {
        (entries, indices, limits, complete) = ([], [:], [:], [])
        root = Folder(start: 0)
    }

    func add(_ new: [KeyValueEntry]) {
        for entry in new {
            if let index = indices[entry.key] {
                entries[Int(index)] = entry
            } else {
                let index = Int32(entries.count)
                indices[entry.key] = index
                entries.append(entry)
                insert(index, entry.key)
            }
        }
    }

    func remove(_ key: KeyValueBytes) {
        guard let index = indices.removeValue(forKey: key) else { return }
        entries[Int(index)] = nil
        rebuild()
    }

    /// Nil for one level with all the keys.
    func split(by separator: KeyValueBytes?) {
        let separator = separator.flatMap { $0.data.isEmpty ? nil : $0.data }
        guard separator != self.separator else { return }
        self.separator = separator
        limits = [:]
        rebuild()
    }

    /// The empty prefix stands for all keys.
    func markComplete(_ prefix: KeyValueBytes) { complete.insert(prefix) }

    func setOpen(_ folder: KeyValueBytes, _ isOpen: Bool) {
        if isOpen { open.insert(folder) } else { open.remove(folder) }
    }

    /// Opens the folders on the way to `key`.
    func reveal(_ key: KeyValueBytes) {
        for end in folderEnds(of: key.data) { open.insert(KeyValueBytes(Data(key.data.prefix(end)))) }
    }

    func showMore(of folder: KeyValueBytes) {
        limits[folder] = (limits[folder] ?? Self.firstRows) * 4
    }

    func keys(below prefix: KeyValueBytes) -> [KeyValueBytes] {
        entries.compactMap { entry in
            guard let key = entry?.key, key.data.starts(with: prefix.data) else { return nil }
            return key
        }
    }

    /// The rows of the open folders, top to bottom.
    ///
    /// - Parameter kept: is shown with the folders it is in, however many
    ///   rows are before it.
    func rows(keeping kept: KeyValueBytes?) -> [Row] {
        var rows: [Row] = []
        addRows(of: root, prefix: Data(), level: 0, isComplete: complete.contains(KeyValueBytes(Data())), kept: kept?.data, to: &rows)
        return rows
    }

    private func addRows(of folder: Folder, prefix: Data, level: Int, isComplete: Bool, kept: Data?, to rows: inout [Row]) {
        split(folder)
        folder.names.merge(by: <)
        folder.keys.merge { key($0) < key($1) }
        let limit = limits[KeyValueBytes(prefix)] ?? Self.firstRows
        let names = folder.names.sorted, keys = folder.keys.sorted

        func add(_ name: KeyValueBytes) {
            guard let child = folder.folders[name.data] else { return }
            let path = KeyValueBytes(prefix + name.data)
            let isComplete = isComplete || complete.contains(path), isOpen = open.contains(path)
            rows.append(Row(
                id: .folder(path), content: .folder(count: child.count, isComplete: isComplete, isOpen: isOpen), level: level, name: name
            ))
            if isOpen { addRows(of: child, prefix: path.data, level: level + 1, isComplete: isComplete, kept: kept, to: &rows) }
        }
        func add(_ index: Int32) {
            guard let entry = entries[Int(index)] else { return }
            let name = KeyValueBytes(Data(entry.key.data.dropFirst(folder.start)))
            rows.append(Row(id: .key(entry.key), content: .key(entry.type), level: level, name: name))
        }

        let shownNames = names.prefix(limit), shownKeys = keys.prefix(max(limit - names.count, 0))
        var hidden = names.count + keys.count - shownNames.count - shownKeys.count
        // What is kept comes after the shown ones of its kind.
        func keptOne<Item: Equatable>(_ item: Item?, notIn shown: ArraySlice<Item>) -> Item? {
            guard hidden > 0, let item, !shown.contains(item) else { return nil }
            hidden -= 1
            return item
        }
        var way: KeyValueBytes?, last: Int32?
        if let kept, kept.starts(with: prefix) {
            if let end = nextEnd(in: kept, from: folder.start) {
                let name = Data(kept[(kept.startIndex + folder.start)..<(kept.startIndex + end)])
                if folder.folders[name] != nil { way = KeyValueBytes(name) }
            } else {
                last = indices[KeyValueBytes(kept)]
            }
        }
        shownNames.forEach(add)
        if let name = keptOne(way, notIn: shownNames) { add(name) }
        shownKeys.forEach(add)
        if let index = keptOne(last, notIn: shownKeys) { add(index) }
        if hidden > 0 {
            let path = KeyValueBytes(prefix)
            rows.append(Row(id: .more(path), content: .more(hidden: hidden), level: level, name: path))
        }
    }

    // MARK: Folders

    private func key(_ index: Int32) -> KeyValueBytes { entries[Int(index)]?.key ?? KeyValueBytes(Data()) }

    private func rebuild() {
        root = Folder(start: 0)
        for (index, entry) in entries.enumerated() {
            if let entry { insert(Int32(index), entry.key) }
        }
    }

    private func insert(_ index: Int32, _ key: KeyValueBytes) {
        var folder = root
        while true {
            folder.count += 1
            guard folder.isSplit else { return folder.unsorted.append(index) }
            guard let next = subfolder(for: key.data, in: folder) else { return folder.keys.append(index) }
            folder = next
        }
    }

    private func split(_ folder: Folder) {
        guard !folder.isSplit else { return }
        folder.isSplit = true
        for index in folder.unsorted {
            if let next = subfolder(for: key(index).data, in: folder) {
                next.count += 1
                next.unsorted.append(index)
            } else {
                folder.keys.append(index)
            }
        }
        folder.unsorted = []
    }

    /// Nil when no separator follows in the key, which is then a key of
    /// `folder` itself.
    private func subfolder(for key: Data, in folder: Folder) -> Folder? {
        guard let end = nextEnd(in: key, from: folder.start) else { return nil }
        let name = Data(key[(key.startIndex + folder.start)..<(key.startIndex + end)])
        if let known = folder.folders[name] { return known }
        let new = Folder(start: end)
        folder.folders[name] = new
        folder.names.append(KeyValueBytes(name))
        return new
    }

    private func nextEnd(in key: Data, from start: Int) -> Int? {
        guard let separator else { return nil }
        let from = key.startIndex + start
        return key.range(of: separator, in: from..<key.endIndex).map { $0.upperBound - key.startIndex }
    }

    private func folderEnds(of key: Data) -> [Int] {
        var ends: [Int] = []
        while let end = nextEnd(in: key, from: ends.last ?? 0) { ends.append(end) }
        return ends
    }
}
