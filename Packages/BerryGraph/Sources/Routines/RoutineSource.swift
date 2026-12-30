import BerryCore
import BerryDriverKit
import Foundation
import Synchronization

/// Asks a server about its routines. A text leaves here masked, or not at all.
///
/// What can be refused is read in a scope of its own, since PostgreSQL takes
/// no other statement in the same transaction after a refusal.
struct RoutineSource {
    /// A longer text is not read.
    static let longestText = 1_048_576
    /// What a text counts for whose size the list does not tell. Most are
    /// shorter, and 500 of the longest that are read would be 500 MB.
    static let unknownSize = 20 * 1_024
    /// The most that one part of the texts holds, as far as the list tells
    /// their sizes. MySQL and MariaDB take a statement for each text, and the
    /// time is over only between two parts.
    static func mostInPart(_ driver: DriverID) -> (texts: Int, bytes: Int) { (driver == .mysql ? 50 : 500, 4 * 1_048_576) }

    /// How many texts a part has at most that is asked for again after the server
    /// was late. To find one slow text among them takes four more late answers.
    static let mostInLatePart = 16

    /// How long a whole reading may wait for answers that come late, for texts,
    /// names, views and details together. Then it asks no more. One that runs
    /// into `MetadataConnections.statementTimeout` takes 15 s, so this is time
    /// for 18 of them. A request to a libSQL server has 300 s, so one is enough
    /// there.
    ///
    /// What the server does answer comes on top. MySQL has no limit for a SHOW
    /// CREATE, so one that hangs ends only when a person stops the reading or
    /// when a pass gives it up. One that was answered late counts, unless it is
    /// the last of its part.
    static let longestWait: Duration = .seconds(270)

    /// Goes on evenly, also when the time of the Mac is set.
    static let systemUptime: @Sendable () -> Duration = {
        let start = ContinuousClock.now
        return { ContinuousClock.now - start }
    }()

    /// Adds up for one reading. A source is made for each.
    private final class LateAnswers: Sendable {
        private let time = Mutex(Duration.zero)

        var waited: Duration { time.withLock { $0 } }
        func add(_ duration: Duration) { time.withLock { $0 += duration } }
    }

    let reader: any RoutineReading
    let driver: DriverID
    /// Whether the person's own statements can run on the same connection. A
    /// cancel there can be theirs, and it then ends the reading.
    var isShared = false
    let uptime: @Sendable () -> Duration
    private let lateAnswers = LateAnswers()

    init(
        reader: any RoutineReading, driver: DriverID, isShared: Bool = false, uptime: @escaping @Sendable () -> Duration = Self.systemUptime
    ) {
        self.reader = reader
        self.driver = driver
        self.isShared = isShared
        self.uptime = uptime
    }

    /// Whether this reading has waited so long for late answers that it asks no
    /// more. What is left is then `notReadYet`, and the next reading asks for it.
    var isTooLate: Bool { lateAnswers.waited >= Self.longestWait }

    var hasDetails: Bool { reader is any RoutineDetailReading }
    /// Whether the server resolves names itself.
    var hasNames: Bool { reader is any RoutineReferenceReading }

    /// Each routine once. Two names that are equal as `String` can be two for
    /// the server; the second is left out, and the list says so.
    func list(in scope: SchemaScope) async throws -> RoutineListing {
        let reader = reader
        var listing = try await withCatalogReads(on: reader) { try await reader.routines(in: scope) }
        var seen = Set<RoutineID>()
        let entries = listing.entries.filter { seen.insert($0.id).inserted }
        if entries.count < listing.entries.count {
            listing.entries = entries
            listing.gaps = RoutineMerge.union(listing.gaps, [.notSupported])
        }
        return listing
    }

    /// `entries` in parts for `texts(of:in:isOver:)`.
    static func parts(of entries: [RoutineEntry], driver: DriverID) -> [[RoutineEntry]] {
        let most = mostInPart(driver)
        var parts: [[RoutineEntry]] = [], bytes = 0
        for entry in entries {
            // One that is too long is not read.
            let size = entry.textBytes.map { $0 > longestText ? 0 : $0 } ?? unknownSize
            if let count = parts.last?.count, count < most.texts, bytes + size <= most.bytes {
                parts[parts.count - 1].append(entry)
                bytes += size
            } else {
                parts.append([entry])
                bytes = size
            }
        }
        return parts
    }

    /// What the server answers to a question for texts.
    struct Texts {
        /// Masked. One that the server does not find any more is left out, and one
        /// that did not come is `notReadYet`.
        var found: [RoutineID: RoutineText] = [:]
        /// Of those that did not come the ones to ask for again, in smaller parts.
        /// The server was late for them, so all others go first.
        var again: [[RoutineEntry]] = []
        /// The server was late for these, and each was asked for by itself.
        var slow: [RoutineEntry] = []

        var waiting: Int { again.reduce(0) { $0 + $1.count } }
    }

    /// Asks for the texts of one part.
    ///
    /// A driver can read a part of what it is asked for and call the rest
    /// `notReadYet`. That rest alone is asked for again, as long as it gets
    /// smaller. When an error ends the question, it is asked again in halves,
    /// so that one text the server cannot give costs no other one. Where the
    /// server was late, that is up to the caller. The scopes are those of the
    /// driver: PostgreSQL keeps the lock that a text needs until the outermost
    /// one ends.
    func texts(of entries: [RoutineEntry], in listing: RoutineListing, isOver: @Sendable () -> Bool) async throws -> Texts {
        var read = Texts(), rest: [RoutineID] = []
        for entry in entries {
            if let gap = entry.gap {
                // The list tells already that there is none.
                read.found[entry.id] = RoutineText(form: .statement, gap: gap)
            } else if let bytes = entry.textBytes, bytes > Self.longestText {
                read.found[entry.id] = RoutineText(form: .statement, gap: .tooLong(bytes: bytes))
            } else {
                rest.append(entry.id)
            }
        }
        guard !rest.isEmpty else { return read }
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let left = try await readInHalves([rest], refusal: { gap(for: $0) }, isOver: { isOver() || isTooLate }) { part in
            // Some of a part can have come before its error.
            var rest = part.filter { read.found[$0].map { $0.gap == .notReadYet } ?? true }
            while !rest.isEmpty {
                try Task.checkCancellation()
                let begun = uptime(), answer: [RoutineID: RoutineText]
                do {
                    answer = try await reader.routineTexts(of: rest, in: listing).mapValues(masked)
                } catch {
                    let known: RoutineGap
                    switch noted(error, since: begun) {
                    case .notReadYet?:
                        let entries = rest.compactMap { byID[$0] }
                        if entries.count == 1 { read.slow += entries } else { read.again += Self.smallerParts(of: entries) }
                        known = .notReadYet
                    // The drivers tell a right on a single routine themselves,
                    // so this one is about the whole catalog.
                    case .missingRight(let right)?: known = .missingRight(right)
                    default: throw error
                    }
                    for id in rest { read.found[id] = RoutineText(form: .statement, gap: known) }
                    return
                }
                read.found.merge(answer) { _, new in new }
                let waiting = rest.filter { answer[$0]?.gap == .notReadYet }
                // A driver leaves a rest behind one that took too long.
                let time = uptime() - begun
                if !waiting.isEmpty, time >= MetadataConnections.statementTimeout { lateAnswers.add(time) }
                guard waiting.count < rest.count, !isOver(), !isTooLate else { return }
                rest = waiting
            }
        }
        for (items, gap) in left.refused {
            // Of several it is not known which one the error is about.
            for id in items { read.found[id] = RoutineText(form: .statement, gap: items.count == 1 ? gap : .notReadYet) }
        }
        for id in left.unread where read.found[id] == nil { read.found[id] = RoutineText(form: .statement, gap: .notReadYet) }
        return read
    }

    /// `entries`, for which the server was late, in parts to ask for again. Empty
    /// for a single one.
    static func smallerParts<Item>(of entries: [Item]) -> [[Item]] {
        guard entries.count > 1 else { return [] }
        let size = min(mostInLatePart, (entries.count + 1) / 2)
        return stride(from: 0, to: entries.count, by: size).map { Array(entries[$0..<min($0 + size, entries.count)]) }
    }

    private func masked(_ text: RoutineText) -> RoutineText {
        if let bytes = text.text?.utf8.count, bytes > Self.longestText {
            return RoutineText(form: text.form, gap: .tooLong(bytes: bytes))
        }
        return RoutineStorage.masked(text, driver: driver)
    }

    /// What the server resolves for all routines at once.
    enum Named {
        case uses([RoutineID: RoutineUses])
        /// The server has no such list, or the account may not see it.
        case unavailable
        /// It could not be read this time.
        case missing(RoutineGap)

        func answer(for id: RoutineID) -> RoutineUses? {
            switch self {
            case .uses(let found): found[id]
            case .unavailable: nil
            case .missing(let gap): RoutineUses(uses: [], gaps: [gap])
            }
        }

        var isMissing: Bool { if case .missing = self { true } else { false } }
        /// The gap of a text that was not read ends with its scan, and this one
        /// does not.
        var isLate: Bool { if case .missing(.notReadYet) = self { true } else { false } }
    }

    func named(in scope: SchemaScope) async throws -> Named {
        guard let reader = reader as? any RoutineReferenceReading else { return .unavailable }
        guard !isTooLate else { return .missing(.notReadYet) }
        let begun = uptime()
        do {
            let found = try await withCatalogReads(on: reader) { try await reader.namedReferences(in: scope) }
            return found.map { Named.uses($0) } ?? Named.unavailable
        } catch {
            guard let gap = noted(error, since: begun) else { throw error }
            if case .missingRight = gap { return .unavailable }
            return .missing(gap)
        }
    }

    /// Nil where the engine has no details.
    ///
    /// - Parameters:
    ///   - isScanned: whether the text was read to its end.
    ///   - gaps: those that are known of the text and of the uses.
    func details(of id: RoutineID, isScanned: Bool, gaps: [RoutineGap]) async throws -> RoutineUses? {
        guard let reader = reader as? any RoutineDetailReading else { return nil }
        guard !isTooLate else { return RoutineUses(uses: [], gaps: [.notReadYet]) }
        let begun = uptime()
        do {
            let knowsText = isScanned || gaps.contains(.notGiven)
            return try await withCatalogReads(on: reader) { try await reader.references(of: id, knowsText: knowsText) }
        } catch {
            guard let gap = noted(error, since: begun) else { throw error }
            return RoutineUses(uses: [], gaps: [gap])
        }
    }

    /// The reason for an error that ended a question which was asked at `begun`.
    /// When it is a limit in time, the wait counts for `isTooLate`. For each
    /// error once.
    func noted(_ error: any Error, since begun: Duration) -> RoutineGap? {
        let known = gap(for: error)
        if known == .notReadYet { lateAnswers.add(uptime() - begun) }
        return known
    }

    private func gap(for error: any Error) -> RoutineGap? {
        isShared ? RoutineGap.lastingReason(for: error, driver: driver) : RoutineGap.reason(for: error, driver: driver)
    }
}

// MARK: - Reading once

extension RoutineCatalog {
    /// Reads the server now and keeps nothing. For `SessionCatalog.reading`
    /// with `inOneScope: false`: each question here has a scope of its own.
    ///
    /// - Parameter details: also sends one statement for each routine, where
    ///   the engine tells more that way.
    public static func read(
        on catalog: SessionCatalog, scope: SchemaScope, details: Bool, progress: @Sendable (Step) async -> Void
    ) async throws -> RoutineCatalog {
        try await read(on: catalog, scope: scope, details: details, uptime: RoutineSource.systemUptime, progress: progress)
    }

    /// Each part of the texts is asked for once, then the names and the views,
    /// and only then again what the server was late for.
    static func read(
        on catalog: SessionCatalog, scope: SchemaScope, details: Bool, uptime: @escaping @Sendable () -> Duration,
        progress: @Sendable (Step) async -> Void
    ) async throws -> RoutineCatalog {
        guard let reader = catalog.introspector as? any RoutineReading else {
            throw DriverError.unsupported("The routines of this kind of database cannot be read.")
        }
        let source = RoutineSource(reader: reader, driver: catalog.engine.driver, uptime: uptime)
        let readAt = Date()
        await progress(.listing)
        let introspector = catalog.introspector
        let objects = try await withCatalogReads(on: introspector) { try await introspector.objectSummaries(scope: scope) }
        let listing = try await source.list(in: scope)
        let scan = RoutineScan(
            driver: source.driver, objects: objects.map { SchemaObject(kind: $0.kind, name: $0.ref.name, database: $0.ref.database) },
            routines: listing.entries.map(\.id), database: (catalog.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase
        )

        var texts: [RoutineID: RoutineText] = [:], done = 0, late: [[RoutineEntry]] = []
        let total = listing.entries.count
        func ask(_ part: [RoutineEntry]) async throws {
            await progress(.texts(done: done, total: total))
            let read = try await source.texts(of: part, in: listing) { false }
            texts.merge(read.found) { _, new in new }
            late += read.again
            done += part.count - read.waiting
        }
        for part in RoutineSource.parts(of: listing.entries, driver: source.driver) { try await ask(part) }
        await progress(.texts(done: done, total: total))

        let named = try await source.named(in: scope)
        let views = try await RoutineViews.reading(introspector, of: objects, scope: scope, scan: scan, source: source)
        if !late.isEmpty {
            while !late.isEmpty { try await ask(late.removeFirst()) }
            await progress(.texts(done: done, total: total))
        }
        var parts: [Part] = []
        for entry in listing.entries {
            // A routine that is gone since the list was read.
            guard let text = texts[entry.id] else { continue }
            parts.append(Part(entry, text: text, named: named, scan: scan, source: source))
        }
        if details, source.hasDetails {
            try await readDetails(at: Array(parts.indices), of: &parts, from: source, progress: progress)
        }
        return RoutineCatalog(parts: parts, views: views, listGaps: listing.gaps, readAt: readAt)
    }
}

extension RoutineCatalog.Part {
    /// What the list, the text and the names that the server resolves tell
    /// about one routine. For a person who may read it, so it keeps the account
    /// that the routine runs as, which no store gets.
    init(_ entry: RoutineEntry, text: RoutineText, named: RoutineSource.Named, scan: RoutineScan, source: RoutineSource) {
        var entry = entry
        entry.gap = text.gap
        entry.facts = RoutineStorage.withoutSecrets(entry.facts, driver: source.driver)
        let scanned = scan.uses(of: entry.id, facts: entry.facts, text: text)
        let uses = RoutineMerge.joined(server: named.answer(for: entry.id), text: scanned?.uses, lacksDetails: source.hasDetails || named.isLate)
        self.init(entry: entry, text: text, uses: uses, hasFormerName: scanned?.hasFormerName ?? false)
    }

    /// Asks the server for more, where it has a statement for that.
    mutating func readDetails(from source: RoutineSource) async throws {
        guard let known = uses else { return }
        let gaps = known.gaps + [entry.gap].compactMap { $0 }
        guard let read = try await source.details(of: entry.id, isScanned: isScanned, gaps: gaps) else { return }
        uses = RoutineMerge.adding(details: read, to: known, isScanned: isScanned)
    }

    /// Whether the text was read to its end.
    var isScanned: Bool { text?.text != nil && uses?.gaps.contains(.notGiven) == false }
}

extension RoutineViews {
    /// What cannot be read of the views is not known afterwards, and no reason
    /// to give the routines up.
    fileprivate static func reading(
        _ introspector: any TableRulesReading, of objects: [SchemaObjectSummary], scope: SchemaScope, scan: RoutineScan, source: RoutineSource
    ) async throws -> RoutineViews {
        func orNil<Value: Sendable>(_ read: () async throws -> Value) async throws -> Value? {
            guard !source.isTooLate else { return nil }
            let begun = source.uptime()
            do {
                return try await withCatalogReads(on: introspector, read)
            } catch {
                guard source.noted(error, since: begun) != nil else { throw error }
                return nil
            }
        }
        let known = try await orNil { try await introspector.viewSources(scope: scope) }
        let views = objects.filter { $0.kind == .view }.map(\.ref)
        var texts: [(view: TableRef, text: String)] = []
        for start in stride(from: 0, to: views.count, by: 500) {
            try Task.checkCancellation()
            let part = Array(views[start..<min(start + 500, views.count)])
            let rules = try await orNil { try await introspector.rulesWithoutKeys(of: part) } ?? [:]
            for view in part {
                if let text = rules[view]?.withoutPasswords().viewText { texts.append((TableRef(database: view.database, name: view.name), text)) }
            }
        }
        return RoutineViews(known: known ?? [], texts: texts, scan: scan)
    }
}
