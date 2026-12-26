import Foundation

/// One field that differs between two versions of a document.
public struct DocumentChange: Equatable, Sendable {
    /// The names down to the field, where the item of a list is named by its
    /// position.
    public let path: [String]
    /// Nil for a field that was added.
    public let old: BerryDocument?
    /// Nil for a field that was removed.
    public let new: BerryDocument?

    public init(path: [String], old: BerryDocument?, new: BerryDocument?) {
        self.path = path
        self.old = old
        self.new = new
    }

    /// The path in one text. A name that holds a dot itself stands in quotes.
    public var name: String {
        let names = path.map { DocumentFilter.isPathName($0) ? $0 : "\"\($0)\"" }
        return names.joined(separator: ".")
    }
}

/// What turns one version of a document into another.
public struct DocumentDifference {
    /// In the order of the new version, and within each document the removed
    /// fields last. All changes in one field follow each other.
    public private(set) var changes: [DocumentChange] = []
    /// Whether fields stand in another order, or a name is there twice, which
    /// no path can say.
    public private(set) var isReordered = false
    /// The documents of the other stores are JSON: their fields have no order
    /// and `5` is the same number as `5.0`.
    private let isJSON: Bool

    public init(from old: BerryDocument, to new: BerryDocument, kind: DataSourceKind) {
        isJSON = kind != .document
        compare(old, new, at: [])
    }

    public var isEmpty: Bool { changes.isEmpty && !isReordered }

    private mutating func compare(_ old: BerryDocument, _ new: BerryDocument, at path: [String]) {
        if old.isStored(like: new) { return }
        switch (old, new) {
        case (.object(let before), .object(let after)):
            compareFields(before, after, at: path)
        case (.array(let before), .array(let after)) where before.count == after.count:
            for index in before.indices { compare(before[index], after[index], at: path + [String(index)]) }
        case (.int(let int), .double(let double)) where isJSON && Double(int) == double: break
        case (.double(let double), .int(let int)) where isJSON && Double(int) == double: break
        default:
            changes.append(DocumentChange(path: path, old: old, new: new))
        }
    }

    private mutating func compareFields(
        _ before: [(String, BerryDocument)], _ after: [(String, BerryDocument)], at path: [String]
    ) {
        // Names by their bytes, as the server tells fields apart.
        let oldNames = before.map { Array($0.0.utf8) }
        let newNames = after.map { Array($0.0.utf8) }
        let old = Dictionary(zip(oldNames, before.map(\.1)), uniquingKeysWith: { first, _ in first })
        let new = Dictionary(zip(newNames, after.map(\.1)), uniquingKeysWith: { first, _ in first })
        guard old.count == before.count, new.count == after.count else {
            isReordered = true
            changes.append(DocumentChange(path: path, old: .object(before), new: .object(after)))
            return
        }
        if !isJSON {
            let kept = oldNames.filter { new[$0] != nil }
            if kept != newNames.filter({ old[$0] != nil }) { isReordered = true }
        }
        for (key, (name, value)) in zip(newNames, after) {
            if let opened = old[key] {
                compare(opened, value, at: path + [name])
            } else {
                changes.append(DocumentChange(path: path + [name], old: nil, new: value))
            }
        }
        for (key, (name, value)) in zip(oldNames, before) where new[key] == nil {
            changes.append(DocumentChange(path: path + [name], old: value, new: nil))
        }
    }
}

// MARK: - Values inside of a document

extension BerryDocument {
    /// Whether the server stores the same for both. `==` says so of more:
    /// it compares strings by Unicode equivalence, so that an accent typed
    /// as its own character changes nothing, and `-0.0` with `0.0` by value.
    public func isStored(like other: BerryDocument) -> Bool {
        switch (self, other) {
        case let (.string(a), .string(b)):
            return a.utf8.elementsEqual(b.utf8)
        case let (.double(a), .double(b)):
            return a.bitPattern == b.bitPattern || (a.isNaN && b.isNaN)
        case let (.vector(a), .vector(b)):
            return a.map(\.bitPattern) == b.map(\.bitPattern)
        case let (.array(a), .array(b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.isStored(like: $1) }
        case let (.object(a), .object(b)):
            return a.count == b.count && zip(a, b).allSatisfy { old, new in
                old.0.utf8.elementsEqual(new.0.utf8) && old.1.isStored(like: new.1)
            }
        // A file can hold megabytes, and its text says no more than its bytes.
        case (.bson(.binary), .bson(.binary)):
            return self == other
        case (.bson, .bson):
            return self == other && ExtendedJSON.text(self).utf8.elementsEqual(ExtendedJSON.text(other).utf8)
        default:
            return self == other
        }
    }

    /// The field whose name has the same bytes, which `[name]` does not ask
    /// for.
    func field(named name: String) -> BerryDocument? {
        guard case .object(let fields) = self else { return nil }
        return fields.first { $0.0.utf8.elementsEqual(name.utf8) }?.1
    }

    /// The value at a path as `DocumentChange` has it.
    public func value(at path: [String]) -> BerryDocument? {
        var value = self
        for name in path {
            let inner: BerryDocument?
            if case .array(let items) = value {
                inner = Int(name).flatMap { items.indices.contains($0) ? items[$0] : nil }
            } else {
                inner = value.field(named: name)
            }
            guard let inner else { return nil }
            value = inner
        }
        return value
    }

    /// Where a path as `DocumentChange` has it leads: the positions down to
    /// the field, which `changing` takes.
    func position(of path: [String]) -> [Int]? {
        var value = self
        var position: [Int] = []
        for name in path {
            switch value {
            case .array(let items):
                guard let index = Int(name), items.indices.contains(index) else { return nil }
                position.append(index)
                value = items[index]
            case .object(let fields):
                guard let index = fields.firstIndex(where: { $0.0.utf8.elementsEqual(name.utf8) }) else { return nil }
                position.append(index)
                value = fields[index].1
            default: return nil
            }
        }
        return position
    }

    /// The field or the item at each position of `path`, one in the other.
    public func value(at path: [Int]) -> BerryDocument? {
        var value = self
        for index in path {
            switch value {
            case .array(let items) where items.indices.contains(index): value = items[index]
            case .object(let fields) where fields.indices.contains(index): value = fields[index].1
            default: return nil
            }
        }
        return value
    }

    /// A copy with another value at `path`; for nil the field or the item
    /// goes.
    public func changing(at path: [Int], _ change: (BerryDocument) -> BerryDocument?) -> BerryDocument {
        guard let index = path.first else { return change(self) ?? self }
        let rest = Array(path.dropFirst())
        switch self {
        case .array(var items) where items.indices.contains(index):
            if !rest.isEmpty {
                items[index] = items[index].changing(at: rest, change)
            } else if let new = change(items[index]) {
                items[index] = new
            } else {
                items.remove(at: index)
            }
            return .array(items)
        case .object(var fields) where fields.indices.contains(index):
            if !rest.isEmpty {
                fields[index].1 = fields[index].1.changing(at: rest, change)
            } else if let new = change(fields[index].1) {
                fields[index].1 = new
            } else {
                fields.remove(at: index)
            }
            return .object(fields)
        default:
            return self
        }
    }
}
