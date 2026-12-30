import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Joins what the server says about the uses of a routine with what was found
/// in its text.
enum RoutineMerge {
    /// The server resolves names and the text shows what the server does not
    /// follow, so both stay. Of a table that both name, the rows of the server
    /// count. The text adds to them how the table is used, where the server
    /// says no more than that it is, and always a write that the server does
    /// not name: SQL Server sets no flag for TRUNCATE (seen on SQL Server 2022
    /// and 2025).
    ///
    /// - Parameters:
    ///   - server: nil when it was not asked or may not be.
    ///   - text: nil when no text was read.
    ///   - lacksDetails: the server can tell more about this routine, and was
    ///     not asked yet or did not answer in time.
    static func joined(server: RoutineUses?, text: RoutineUses?, lacksDetails: Bool) -> RoutineUses {
        var joined = RoutineUses(uses: server?.uses ?? [], gaps: [])
        if server?.gaps.contains(.locked) == true {
            // Behind a lock the server could not look every name up.
            joined.uses.removeAll { if case .notFound = $0.target { true } else { false } }
        }
        var told: [RoutineUse.Target: Set<RoutineUse.Action>] = [:]
        var synonyms: [String: (target: RoutineUse.Target, name: String)] = [:]
        for use in joined.uses {
            told[use.target, default: []].insert(use.action)
            for name in use.synonym.map(names) ?? [] { synonyms[name] = (use.target, use.synonym ?? name) }
        }
        var seen = Set(joined.uses)
        for use in text?.uses ?? [] {
            var target = use.target, synonym = use.synonym
            switch target {
            case .notFound(let name):
                if let known = synonyms[name.lowercased()] { (target, synonym) = (known.target, known.name) }
            case .oneOf(let tables):
                target = tables.map(RoutineUse.Target.object).first { told[$0] != nil } ?? target
            default: break
            }
            if let actions = told[target] {
                // `adding` passes rows of the server here too.
                let isUnnamedWrite = use.action == .writes && use.basis == .text && !actions.contains(.writes)
                let saysHow = actions.isSubset(of: [.uses]) && use.action != .uses && use.action != .named
                guard isUnnamedWrite || saysHow else { continue }
            }
            let added = RoutineUse(
                target: target, column: use.column, action: use.action, basis: use.basis, synonym: synonym, allColumns: use.allColumns
            )
            if seen.insert(added).inserted { joined.uses.append(added) }
        }

        // Until the text was read to its end, it can hold what the server
        // does not name.
        let isScanned = text.map { !$0.gaps.contains(.notGiven) } ?? false
        joined.gaps = union(
            (server?.gaps ?? []).filter { !isScanned || !ofAnUnreadText.contains($0) }, text?.gaps ?? [], lacksDetails ? [.notReadYet] : []
        )
        return joined
    }

    /// `known` is what `joined` made before the details were read. It takes
    /// the place of the text here, since it holds what the text added. What an
    /// earlier answer of the server lacked ends with this one.
    ///
    /// Behind a lock the details are a part of what the server can tell. They
    /// are kept, and asked for again like details that took too long.
    ///
    /// - Parameter isScanned: whether the text was read to its end.
    static func adding(details: RoutineUses, to known: RoutineUses, isScanned: Bool) -> RoutineUses {
        let isUnfinished = details.gaps.contains(.locked) || details.gaps.contains(.notReadYet)
        var details = details, known = known
        details.gaps.removeAll { isScanned && ofAnUnreadText.contains($0) }
        known.gaps.removeAll(where: isOfTheServer)
        return joined(server: details, text: known, lacksDetails: isUnfinished)
    }

    /// Whether only an answer of the server has this gap. The scan of a text
    /// has none of these.
    static func isOfTheServer(_ gap: RoutineGap) -> Bool {
        switch gap {
        case .locked, .notReadYet, .failed, .missingRight, .columnsNotResolved: true
        default: false
        }
    }

    /// Whether the server can give later what it did not give now, without a
    /// change of the routine: after an error, or with a right granted since.
    static func canPass(_ gap: RoutineGap) -> Bool {
        switch gap {
        case .failed, .missingRight: true
        default: false
        }
    }

    /// These end when the text was read.
    private static let ofAnUnreadText: Set<RoutineGap> = [.notReadYet, .notGiven]

    /// `dbo.s` and `s`, for a text that can have either.
    private static func names(of synonym: String) -> [String] {
        let name = synonym.lowercased()
        return [name, name.split(separator: ".").last.map(String.init) ?? name]
    }

    static func union(_ gaps: [RoutineGap]...) -> [RoutineGap] {
        var seen = Set<RoutineGap>()
        return gaps.flatMap { $0 }.filter { seen.insert($0).inserted }
    }

    // MARK: Calls

    /// The same, where a routine that calls one that was not read in full is
    /// not read in full either, over any number of calls. Only the routine
    /// that it calls itself is named.
    ///
    /// Of two entries with one id the first counts.
    static func spreading(_ routines: [(id: RoutineID, uses: RoutineUses)]) -> [RoutineID: RoutineUses] {
        var known = Dictionary(routines.map { ($0.id, $0.uses) }, uniquingKeysWith: { first, _ in first })
        var callers: [RoutineID: [RoutineID]] = [:]
        for (id, uses) in known {
            for called in called(by: uses) { callers[called, default: []].append(id) }
        }
        var unread = Set(known.filter { !$0.value.isReadInFull }.map(\.key))
        var waiting = Array(unread)
        while let id = waiting.popLast() {
            for caller in callers[id] ?? [] where unread.insert(caller).inserted { waiting.append(caller) }
        }
        for id in unread {
            guard let uses = known[id] else { continue }
            let named = called(by: uses).filter { $0 != id && unread.contains($0) }
            known[id]?.gaps = union(uses.gaps, named.map(RoutineGap.callsUnread))
        }
        return known
    }

    /// Those that it calls, or can call where several have the name.
    static func called(by uses: RoutineUses) -> [RoutineID] {
        var seen = Set<RoutineID>()
        return uses.uses.compactMap { use in
            guard case .routine(let id) = use.target, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    // MARK: The name in the text

    /// Whether the text begins with another name than the routine has.
    /// `sp_rename` of SQL Server leaves the text as it was
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
    /// The other engines write the present name.
    static func hasFormerName(_ text: String, of id: RoutineID, driver: DriverID) -> Bool {
        guard driver == .sqlserver, let created = CreatedObject(text, driver: driver)?.name else { return false }
        // Behind the kind and the last period, since a name without quotes can
        // have signs in it, such as `load#1`.
        let tokens = CatalogToken.all(in: created).dropFirst()
        let last = tokens[(tokens.lastIndex { $0.text == "." }.map { $0 + 1 } ?? tokens.startIndex)...]
        guard let first = last.first else { return false }
        let written = last.count == 1 ? first.name : last.map(\.text).joined()
        return written.lowercased() != id.name.lowercased()
    }
}

/// What `SchemaRoutineRecord.uses` holds: a `RoutineUses`, and beside its
/// fields what else only the text can tell.
struct StoredRoutineUses {
    let uses: RoutineUses
    let hasFormerName: Bool
    /// The names that the server resolves for all routines could not be read,
    /// so each pass asks for them until it has them. The gap alone does not
    /// tell: that of a single routine can be the same.
    let lacksNames: Bool

    init(_ uses: RoutineUses, hasFormerName: Bool, lacksNames: Bool = false) {
        self.uses = uses
        self.hasFormerName = hasFormerName
        self.lacksNames = lacksNames
    }

    /// What the text gave, for a routine whose text is not kept.
    var ofTheText: RoutineUses {
        RoutineUses(uses: uses.uses.filter { $0.basis == .text }, gaps: uses.gaps.filter { !RoutineMerge.isOfTheServer($0) })
    }

    /// Nil for a value that cannot be read, which counts as not known.
    init?(json: String?) {
        guard let json, let shape = try? JSONDecoder().decode(Shape.self, from: Data(json.utf8)) else { return nil }
        self.init(
            RoutineUses(uses: shape.uses, gaps: shape.gaps.map(\.gap)), hasFormerName: shape.formerName ?? false,
            lacksNames: shape.lacksNames ?? false
        )
    }

    func json() throws -> String {
        let shape = Written(uses: uses.uses, gaps: uses.gaps, formerName: hasFormerName ? true : nil, lacksNames: lacksNames ? true : nil)
        return try RoutineStorage.json(shape)
    }

    private struct Shape: Decodable {
        let uses: [RoutineUse]
        let gaps: [StoredRoutineGap]
        let formerName: Bool?
        let lacksNames: Bool?
    }

    private struct Written: Encodable {
        let uses: [RoutineUse]
        let gaps: [RoutineGap]
        let formerName: Bool?
        let lacksNames: Bool?
    }
}
