import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// One reading of the routines of a connection into the store: the list, the
/// texts that can have changed, what the server resolves, and then the details
/// of a few.
///
/// Each part has a transaction of its own, so a pass that ends early keeps
/// what it read. What it did not get to is no failure: the store knows it as
/// not read, and the next pass asks for it first.
struct RoutinePass: Sendable {
    /// How long a pass may take, and how much of the details it reads.
    struct Limits: Sendable {
        /// For all questions together. A server with thousands of slow texts
        /// would else keep a connection for hours.
        var background: Duration = .seconds(60)
        /// The same when a person asked and waits for it.
        var asked: Duration = .seconds(300)
        var details = 200
        var detailTime: Duration = .seconds(20)
        /// For one question, which can be many statements.
        var answer: Duration = .seconds(60)
        /// How much later than its limit an answer may come. More than one
        /// statement may take (`MetadataConnections.statementTimeout`), so that
        /// the server ends a slow one first. SQL Server has no such limit.
        var grace: Duration = .seconds(20)
        /// How long the end of a reading is waited for: until one that was
        /// stopped stores nothing any more, or the connection is closed.
        var ending: Duration = .seconds(5)
        /// Few, since a pass over the tables goes first.
        var detailsInPart = 20
        /// How long an opened connection counts as read.
        var fresh: TimeInterval = 3_600
        /// After this a text is read again whatever its mark says.
        var stale: TimeInterval = 7 * 86_400
    }

    /// A test moves both by hand.
    struct Clock: Sendable {
        var now: @Sendable () -> Date
        /// Goes on evenly, also when the time of the Mac is set.
        var uptime: @Sendable () -> Duration
        /// Until an answer is given up.
        var wait: @Sendable (Duration) async throws -> Void = { try await sleep(for: $0) }

        static let system = Clock(now: { Date() }, uptime: RoutineSource.systemUptime)
    }

    /// A failure of the store, by where it was thrown.
    struct StoreFailure: Error {}

    /// The server gave no answer in time. Its connection can no longer be used.
    struct NoAnswer: Error, Equatable {
        /// Whether the list was read, so that a part of the reading is stored.
        var isListed = true
    }

    let store: BerryStore
    /// As it was opened, with a seal that was checked.
    let profile: ConnectionProfile
    /// The database that the connection starts in.
    let database: String?
    let source: RoutineSource
    let limits: Limits
    let clock: Clock
    /// Shared by all passes.
    var late = LateRoutines()
    /// Whether no pass over the tables runs, at the latest after this time.
    let areTablesRead: @Sendable (Duration) async throws -> Bool
    let progress: @Sendable (RoutineCatalog.Step) async -> Void

    private var profileID: UUID { profile.id }

    // MARK: Whether to read

    /// Another window can have read them since `requestedAt`. Schemas that are
    /// chosen anew were in no list yet, however late the last one was.
    static func isDue(
        _ reason: RoutineReadingReason, state: SchemaGraphStateRecord, place: String, requestedAt: Date, now: Date, limits: Limits = Limits()
    ) -> Bool {
        guard state.routinesPlace == place, state.hasListedRoutinesOfScope else { return true }
        switch reason {
        case .opened:
            // Texts are still missing.
            guard let checked = state.routinesCheckedAt, state.routinesReadInFullAt != nil else { return true }
            // A time ahead of now was written while the clock was wrong.
            return checked > now || now.timeIntervalSince(checked) >= limits.fresh
        case .changed: return state.routinesCheckedAt.map { $0 < requestedAt || $0 > now } ?? true
        case .asked: return state.routinesReadInFullAt.map { $0 < requestedAt || $0 > now } ?? true
        }
    }

    // MARK: Reading

    /// Whether every text that was to be read was read.
    func read(_ reason: RoutineReadingReason, state: SchemaGraphStateRecord) async throws -> Bool {
        let deadline = clock.uptime() + (reason == .asked ? limits.asked : limits.background)
        let scope = try scope(of: state)
        try maskAgain()

        await progress(.listing)
        let startedAt = clock.now()
        let listing: RoutineListing
        do {
            listing = try await answer(until: deadline) { _ in try await source.list(in: scope.read) }
        } catch is NoAnswer {
            throw NoAnswer(isListed: false)
        }
        let list = List(listing, driver: source.driver)
        let asked = try stored {
            try store.applyRoutineListing(
                profileID: profileID, entries: list.entries.map {
                    (key: $0.key, mark: $0.entry.mark, maskedFacts: $0.facts, isRebuilt: $0.entry.isRebuilt)
                },
                isWhole: list.isWhole, listGaps: list.gaps.isEmpty ? nil : try RoutineStorage.json(list.gaps),
                leftOut: list.leftOut, place: profile.placeFingerprint(database: database), scope: scope.written, now: startedAt
            )
        }

        let names = try names()
        // A text that fails each time must not keep the others from being read
        // again.
        let isWeekOver = (state.routinesReadInFullAt ?? state.routinesFrom).map { startedAt.timeIntervalSince($0) >= limits.stale || $0 > startedAt } ?? false
        let wanted = list.wanted(
            asked: Set(asked), known: try stored { try store.currentRoutines(profileID: profileID) }, version: names.version,
            readBefore: reason == .asked ? startedAt : isWeekOver ? startedAt - limits.stale : nil
        )
        var namesBefore: (named: RoutineSource.Named, isAnswered: Bool)?
        let (isEveryTextRead, dropped, hasTexts) = try await readTexts(
            of: wanted, in: listing, names: names, scope: scope.written, startedAt: startedAt, until: deadline
        ) {
            let answer = try await askForNames(in: scope.read, until: deadline)
            namesBefore = answer
            return answer.isAnswered
        }
        // The texts that came are scanned also when the server is silent now.
        let (isEveryNameRead, hasNames) = try await readUses(
            names: names, dropped: dropped, in: scope.read, until: deadline, mayAsk: hasTexts && clock.uptime() < deadline, before: namesBefore
        )
        guard hasTexts, hasNames else { throw NoAnswer() }
        if list.isWhole, isEveryTextRead, reason == .asked || isWeekOver || state.routinesReadInFullAt == nil {
            try stored { try store.recordFullRoutineReading(profileID: profileID, startedAt: startedAt) }
        }

        let end = min(deadline, clock.uptime() + limits.detailTime)
        _ = try await readDetails(of: nil, isAsked: reason == .asked, most: limits.details, until: end, scope: scope)
        return list.isWhole && isEveryTextRead && isEveryNameRead
    }

    /// Asks the server, and gives up some time after the question should have
    /// ended: no driver but that of PostgreSQL bounds every statement, and a
    /// server that is silent would keep all other connections from being read.
    ///
    /// - Parameter ask: gets what tells it that its time is over, for a
    ///   question of several statements.
    private func answer<Value: Sendable>(
        until deadline: Duration?, _ ask: @escaping @Sendable (_ isOver: @escaping @Sendable () -> Bool) async throws -> Value
    ) async throws -> Value {
        let now = clock.uptime(), last = now + limits.answer
        let end = min(deadline ?? last, last)
        let bound = max(end - now, .zero) + limits.grace
        return try await promptAnswer(unless: {
            try await clock.wait(bound)
            throw NoAnswer()
        }, of: {
            try await ask { clock.uptime() >= end }
        })
    }

    private struct Scope {
        let read: SchemaScope
        let written: PassScope
    }

    /// The text of the state is the one that the store compares. It is read
    /// before the names in it, so a change in between is refused later.
    private func scope(of state: SchemaGraphStateRecord) throws -> Scope {
        let names = try stored { try GraphReader(store: store).state(profileID: profileID).selectedSchemas }
        return Scope(read: names.map(SchemaScope.schemas) ?? .allUserSchemas, written: PassScope(selectedSchemas: state.selectedSchemas))
    }

    private func maskAgain() throws {
        try stored {
            var count = 0
            repeat {
                try Task.checkCancellation()
                count = try store.maskRoutinesAgain(profileID: profileID, version: RoutineStorage.maskVersion) {
                    try RoutineStorage.maskedAgain($0, driver: source.driver)
                }
            } while count > 0
        }
    }

    /// - Parameter isLast: also runs when the reading was stopped, to keep what
    ///   it has.
    private func stored<Value>(isLast: Bool = false, _ work: () throws -> Value) throws -> Value {
        if !isLast { try Task.checkCancellation() }
        do {
            return try work()
        } catch is ScopeChanged {
            // Another pass reads by the new scope.
            throw CancellationError()
        } catch let error as CancellationError {
            throw error
        } catch {
            throw StoreFailure()
        }
    }

    // MARK: The list

    /// What of a list is stored.
    private struct List {
        struct Entry {
            let entry: RoutineEntry
            let key: SchemaRoutineKey
            /// Masked.
            let facts: String
        }

        let entries: [Entry]
        /// Whether a routine that is not in it is gone.
        let isWhole: Bool
        let gaps: [RoutineGap]
        /// The schemas that were not looked at. They are no gap: one makes it
        /// unknown whether a routine was added or removed, and in these
        /// nothing is stored.
        let leftOut: [String]

        /// An entry that another session's lock left without its facts changes
        /// nothing that is stored, and a new one waits for the next pass.
        init(_ listing: RoutineListing, driver: DriverID) {
            var entries: [Entry] = [], isWhole = true, gaps: [RoutineGap] = [], leftOut: [String] = []
            for entry in listing.entries {
                guard entry.gap != .locked, entry.gap != .notReadYet,
                      let facts = try? RoutineStorage.json(RoutineStorage.masked(entry.facts, driver: driver)) else {
                    isWhole = false
                    continue
                }
                entries.append(Entry(entry: entry, key: RoutineStorage.key(entry.id), facts: facts))
            }
            for gap in listing.gaps {
                switch gap {
                case .locked, .notReadYet, .failed, .tooLong: isWhole = false
                case .outsideScope(let schemas): leftOut += schemas
                default: gaps.append(gap)
                }
            }
            self.entries = entries
            self.isWhole = isWhole
            self.gaps = gaps
            self.leftOut = leftOut
        }

        /// The entries whose text is to be read: first those that can have
        /// changed, of these the ones that were never read, and then those
        /// that were read before `readBefore`, the oldest first.
        ///
        /// A text that is not kept is also read when the names have changed
        /// that it was scanned by.
        func wanted(asked: Set<SchemaRoutineKey>, known: [SchemaRoutineRecord], version: Int, readBefore: Date?) -> [Entry] {
            let known = Dictionary(known.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            var never: [Entry] = [], changed: [Entry] = [], old: [(entry: Entry, readAt: Date)] = []
            for entry in entries {
                // Without a row the pass was overtaken by a later one.
                guard let record = known[entry.key] else { continue }
                let isUnscanned = record.gap == BerryStore.textNotKept && record.usesVersion != version
                if asked.contains(entry.key) || isUnscanned {
                    if record.textReadAt == nil { never.append(entry) } else { changed.append(entry) }
                } else if let readAt = record.textReadAt, let readBefore, readAt < readBefore {
                    old.append((entry, readAt))
                }
            }
            old.sort { $0.readAt < $1.readAt }
            return never + changed + old.map(\.entry)
        }
    }

    // MARK: Texts

    /// What names in a text can mean, and the version of a scan by them.
    private struct Names {
        let scan: RoutineScan
        let version: Int
    }

    private func names() throws -> Names {
        let (objects, routines) = try stored {
            (
                try RoutineReader(store: store).objects(profileID: profileID),
                try store.currentRoutines(profileID: profileID).compactMap { RoutineStorage.id($0.key) }
            )
        }
        return Names(
            scan: RoutineScan(driver: source.driver, objects: objects, routines: routines, database: database),
            version: RoutineScan.version(objects: objects, routines: routines, database: database)
        )
    }

    private typealias Scanned = (uses: RoutineUses, hasFormerName: Bool)

    /// Asks for each part once, then `beforeLate`, and then again for what the
    /// server was late for, now or in the pass before this one. Each answer is
    /// stored at once.
    ///
    /// - Parameter beforeLate: false when the server gave no answer there.
    /// - Returns: what was found in the texts that are not kept, since nothing
    ///   can read these again, and whether the server still answers.
    private func readTexts(
        of wanted: [List.Entry], in listing: RoutineListing, names: Names, scope: PassScope, startedAt: Date, until deadline: Duration,
        beforeLate: () async throws -> Bool
    ) async throws -> (isComplete: Bool, dropped: [SchemaRoutineKey: Scanned], isAnswered: Bool) {
        let known = Dictionary(
            try stored { try store.currentRoutines(profileID: profileID) }.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first }
        )
        let byID = Dictionary(wanted.map { ($0.entry.id, $0) }, uniquingKeysWith: { first, _ in first })
        var dropped: [SchemaRoutineKey: Scanned] = [:], isComplete = true, done = 0, changeID: Int64?
        // The store asks its own row, which another program could have
        // changed. An empty text in place of the real one marks the routine as
        // read, and it is passed only when that row keeps none either.
        let rowKeepsTexts = try stored { try store.connectionProfile(id: profileID)?.keepsRoutineTexts ?? true }

        func keep(_ part: [RoutineEntry], _ texts: [RoutineID: RoutineText]) throws {
            var writes: [RoutineTextWrite] = []
            for entry in part {
                // One without an answer is gone since the list was read.
                guard let listed = byID[entry.id], let read = texts[entry.id] else { continue }
                let canComeLater = read.gap == .locked || read.gap == .notReadYet
                if canComeLater { isComplete = false }
                if case .failed = read.gap { isComplete = false }
                var text = read.text
                if text == nil, canComeLater {
                    // The text of an earlier pass stays and is marked as the
                    // old one, when the list tells that there is another.
                    guard let record = known[listed.key], record.textReadAt != nil,
                          record.mark == nil || record.mark != entry.mark || record.facts != listed.facts else { continue }
                } else if text != nil, !profile.keepsRoutineTexts {
                    // By the facts that are stored, as a text that is kept.
                    let facts = RoutineStorage.masked(entry.facts, driver: source.driver)
                    var found = names.scan.uses(of: entry.id, facts: facts, text: read)
                    if let gap = read.gap { found?.uses.gaps.append(gap) }
                    dropped[listed.key] = found
                    text = rowKeepsTexts ? nil : ""
                }
                let gap = read.text != nil && !profile.keepsRoutineTexts ? BerryStore.textNotKept : try RoutineStorage.gap(of: read)
                writes.append(RoutineTextWrite(
                    key: listed.key, mark: entry.mark, maskedFacts: listed.facts, maskedText: text, gap: gap,
                    maskVersion: RoutineStorage.maskVersion
                ))
            }
            try stored {
                try store.applyRoutineTexts(profileID: profileID, writes, scope: scope, now: startedAt, changeID: &changeID)
            }
        }

        var open = late.parts(of: profileID).map { $0.compactMap { byID[$0]?.entry } }.filter { !$0.isEmpty }, slow: [RoutineEntry] = []
        // Also when the reading is stopped.
        defer { late.keep((open + slow.map { [$0] }).map { $0.map(\.id) }, of: profileID) }

        /// False when the server gave no answer.
        func ask(_ part: [RoutineEntry]) async throws -> Bool {
            await progress(.texts(done: done, total: wanted.count))
            let read: RoutineSource.Texts
            do {
                read = try await answer(until: deadline) { isOver in try await source.texts(of: part, in: listing, isOver: isOver) }
            } catch is NoAnswer {
                if part.count == 1 { slow += part } else { open += RoutineSource.smallerParts(of: part) }
                return false
            }
            open += read.again
            slow += read.slow
            let waiting = Set(read.again.joined().map(\.id))
            try keep(part.filter { !waiting.contains($0.id) }, read.found)
            done += part.count - waiting.count
            return true
        }
        /// What was not asked for again.
        func left(isAnswered: Bool) throws -> (isComplete: Bool, dropped: [SchemaRoutineKey: Scanned], isAnswered: Bool) {
            let part = Array(open.joined())
            try keep(part, Dictionary(part.map { ($0.id, RoutineText(form: .statement, gap: .notReadYet)) }, uniquingKeysWith: { first, _ in first }))
            return (false, dropped, isAnswered)
        }

        let lateBefore = Set(open.joined().map(\.id))
        for part in RoutineSource.parts(of: wanted.map(\.entry).filter { !lateBefore.contains($0.id) }, driver: source.driver) {
            guard clock.uptime() < deadline else { return try left(isAnswered: true) }
            guard try await ask(part) else { return try left(isAnswered: false) }
        }
        if !open.isEmpty, clock.uptime() < deadline {
            guard try await beforeLate() else { return try left(isAnswered: false) }
        }
        while let part = open.first {
            guard clock.uptime() < deadline, !source.isTooLate else { return try left(isAnswered: true) }
            let isAnswered = try await ask(part)
            open.removeFirst()
            guard isAnswered else { return try left(isAnswered: false) }
        }
        await progress(.texts(done: done, total: wanted.count))
        return (isComplete, dropped, true)
    }

    // MARK: Uses

    private static let usesInPart = 200

    /// Scans the texts that were not scanned by these names yet, and joins
    /// what the server says. A routine whose text was not answered waits.
    ///
    /// - Parameters:
    ///   - mayAsk: false when the time is over or the server is silent. The texts
    ///     are then scanned without the names that it resolves.
    ///   - before: what it said about them earlier in this pass.
    /// - Returns: `isComplete` is false when these names did not come, and
    ///   `isAnswered` when the server was silent.
    private func readUses(
        names: Names, dropped: [SchemaRoutineKey: Scanned], in scope: SchemaScope, until deadline: Duration?, mayAsk: Bool,
        before: (named: RoutineSource.Named, isAnswered: Bool)? = nil
    ) async throws -> (isComplete: Bool, isAnswered: Bool) {
        let current = try stored { try store.currentRoutines(profileID: profileID) }
        var open = current.filter { record in
            guard record.textReadAt != nil || record.gap != nil else { return false }
            if dropped[record.key] != nil { return true }
            let known = StoredRoutineUses(json: record.uses), isOfTheseNames = record.usesVersion == names.version
            // Without its text it keeps what was found the last time.
            if record.gap == BerryStore.textNotKept { return isOfTheseNames && known?.lacksNames == true }
            // Behind a lock the server did not tell all that it can.
            return !isOfTheseNames || known?.lacksNames == true || known?.uses.gaps.contains(.locked) == true
        }
        guard !open.isEmpty else { return (true, true) }
        var (named, isAnswered) = (source.hasNames ? RoutineSource.Named.missing(.notReadYet) : .unavailable, true)
        if let before { (named, isAnswered) = before } else if mayAsk { (named, isAnswered) = try await askForNames(in: scope, until: deadline) }
        if named.isMissing { open.removeAll { dropped[$0.key] == nil && $0.usesVersion == names.version } }
        let former = try formerTargets()
        for start in stride(from: 0, to: open.count, by: Self.usesInPart) {
            try Task.checkCancellation()
            let part = open[start..<min(start + Self.usesInPart, open.count)]
            let texts = try stored { try store.routineTexts(ids: part.compactMap(\.id)) }
            var writes: [RoutineUsesWrite] = []
            for record in part {
                guard let id = record.id, let entry = RoutineStorage.entry(record) else { continue }
                var scanned = dropped[record.key] ?? texts[id].flatMap {
                    names.scan.uses(of: entry.id, facts: entry.facts, text: RoutineText(text: $0, form: .statement))
                }
                if scanned == nil, record.gap == BerryStore.textNotKept {
                    scanned = StoredRoutineUses(json: record.uses).map { (uses: $0.ofTheText, hasFormerName: $0.hasFormerName) }
                }
                let uses = joined(
                    named: named, for: entry.id, scanned: scanned?.uses, before: record, former: former,
                    isRenamed: record.usesVersion != names.version
                )
                let found = StoredRoutineUses(uses, hasFormerName: scanned?.hasFormerName ?? false, lacksNames: named.isMissing)
                writes.append(try write(found, of: record, id: id))
            }
            try stored { try store.applyRoutineUses(profileID: profileID, writes, version: names.version) }
        }
        return (!named.isMissing, isAnswered)
    }

    /// `isAnswered` is false when the server was silent.
    private func askForNames(in scope: SchemaScope, until deadline: Duration?) async throws -> (named: RoutineSource.Named, isAnswered: Bool) {
        guard source.hasNames else { return (.unavailable, true) }
        do {
            return (try await answer(until: deadline) { _ in try await source.named(in: scope) }, true)
        } catch is NoAnswer {
            return (.missing(.notReadYet), false)
        }
    }

    /// The store forgets the uses with the text they are of. So where there
    /// are some, the names alone have changed, and the details that the server
    /// told about the same text stay. Whether a name leads to nothing is asked
    /// anew.
    ///
    /// - Parameters:
    ///   - former: what is not there any more. A routine that used some of it
    ///     is asked for its details again, since the same name can lead to
    ///     another object now.
    ///   - isRenamed: the names are others than before. The server can now know
    ///     the columns of a table that was not there when it was asked.
    private func joined(
        named: RoutineSource.Named, for id: RoutineID, scanned: RoutineUses?, before record: SchemaRoutineRecord,
        former: Set<RoutineUse.Target>, isRenamed: Bool
    ) -> RoutineUses {
        let answer = named.answer(for: id)
        guard source.hasDetails, record.usesVersion != 0, var details = StoredRoutineUses(json: record.uses)?.uses,
              !details.gaps.contains(.notReadYet), !details.gaps.contains(.locked) else {
            return RoutineMerge.joined(server: answer, text: scanned, lacksDetails: source.hasDetails || named.isLate)
        }
        if details.uses.contains(where: { former.contains($0.target) }) || (isRenamed && details.gaps.contains(.columnsNotResolved)) {
            details.uses.removeAll { former.contains($0.target) }
            details.gaps.append(.notReadYet)
        }
        details.uses.removeAll { use in
            if case .notFound = use.target { return true }
            return use.basis == .text
        }
        let base = RoutineMerge.joined(server: answer, text: scanned, lacksDetails: false)
        return RoutineMerge.adding(details: details, to: base, isScanned: scanned.map { !$0.gaps.contains(.notGiven) } ?? false)
    }

    /// Only what the store had can be known to be gone. An object of another
    /// kind, such as a sequence, or of a schema that is not read is never
    /// there.
    private func formerTargets() throws -> Set<RoutineUse.Target> {
        guard source.hasDetails else { return [] }
        let names = try stored { try store.formerNames(profileID: profileID) }
        return Set(names.objects.map { RoutineUse.Target.object(TableRef(database: $0.database, name: $0.name)) })
            .union(names.routines.compactMap { RoutineStorage.id($0).map(RoutineUse.Target.routine) })
    }

    private func write(_ found: StoredRoutineUses, of record: SchemaRoutineRecord, id: Int64) throws -> RoutineUsesWrite {
        RoutineUsesWrite(id: id, uses: try found.json(), rows: RoutineStorage.rows(of: found.uses, by: record.key))
    }

    // MARK: Details

    /// Asks the server about one routine after the other, the ones that
    /// changed last first. `routines` are asked again also when their details
    /// are known; nil stands for all whose details are not. The names that the
    /// server resolves for all of them are read first, where they are missing.
    ///
    /// When it is cancelled, it keeps what it has read. Returns false when it
    /// did not get to all of them.
    func readDetails(of routines: [RoutineID]?, state: SchemaGraphStateRecord) async throws -> Bool {
        let scope = try scope(of: state), wanted = routines.map { Set($0.map(RoutineStorage.key)) }
        let lacksNames = try stored { try store.currentRoutines(profileID: profileID) }.contains { record in
            wanted?.contains(record.key) != false && StoredRoutineUses(json: record.uses)?.lacksNames == true
        }
        var isEveryNameRead = true
        if lacksNames {
            let read = try await readUses(names: try names(), dropped: [:], in: scope.read, until: nil, mayAsk: true)
            guard read.isAnswered else { throw NoAnswer() }
            isEveryNameRead = read.isComplete
        }
        let isEveryDetailRead = try await readDetails(of: wanted, isAsked: true, most: .max, until: nil, scope: scope)
        return isEveryNameRead && isEveryDetailRead
    }

    /// - Parameter isAsked: a person asked, so what failed or was refused the
    ///   last time is tried again. It comes after what was never read: a right
    ///   that stays missing would else use up the time of each reading. In the
    ///   background a pass over the tables ends the details, and the next
    ///   reading goes on with them.
    private func readDetails(
        of wanted: Set<SchemaRoutineKey>?, isAsked: Bool, most: Int, until end: Duration?, scope: Scope
    ) async throws -> Bool {
        guard source.hasDetails else { return true }
        var open: [SchemaRoutineRecord] = [], again: [SchemaRoutineRecord] = []
        for record in try stored({ try store.currentRoutines(profileID: profileID) }) where record.usesVersion != 0 {
            if let wanted {
                if wanted.contains(record.key) { open.append(record) }
                continue
            }
            guard let gaps = StoredRoutineUses(json: record.uses)?.uses.gaps else { continue }
            if gaps.contains(.notReadYet) {
                open.append(record)
            } else if isAsked, gaps.contains(where: RoutineMerge.canPass) {
                again.append(record)
            }
        }
        let records = Array([open, again].flatMap { $0.sorted { $0.firstSeen > $1.firstSeen } }.prefix(most))
        guard !records.isEmpty else { return true }
        func isOver() -> Bool { source.isTooLate || end.map { clock.uptime() >= $0 } == true }

        for start in stride(from: 0, to: records.count, by: limits.detailsInPart) {
            let wait = isAsked ? max(end.map { $0 - clock.uptime() } ?? limits.answer, .zero) : .zero
            guard try await areTablesRead(wait) else { return false }
            let present = try stored { try store.schemaGraphState(profileID: profileID) }
            guard let present, present.selectedSchemas == scope.written.selectedSchemas else { throw CancellationError() }

            var writes: [Int: [RoutineUsesWrite]] = [:], failure: (any Error)?
            for place in start..<min(start + limits.detailsInPart, records.count) {
                if isOver() { break }
                await progress(.details(done: place, total: records.count))
                let record = records[place]
                guard let id = record.id, let routine = RoutineStorage.id(record.key),
                      let before = StoredRoutineUses(json: record.uses) else { continue }
                do {
                    try Task.checkCancellation()
                    let isScanned = (record.gap == nil || record.gap == BerryStore.textNotKept) && !before.uses.gaps.contains(.notGiven)
                    let gaps = before.uses.gaps + [RoutineStorage.gap(record.gap)].compactMap { $0 }
                    guard let details = try await answer(until: end, { _ in
                        try await source.details(of: routine, isScanned: isScanned, gaps: gaps)
                    }) else { continue }
                    let uses = RoutineMerge.adding(details: details, to: before.uses, isScanned: isScanned)
                    writes[record.usesVersion, default: []].append(
                        try write(
                            StoredRoutineUses(uses, hasFormerName: before.hasFormerName, lacksNames: before.lacksNames), of: record, id: id
                        )
                    )
                } catch {
                    failure = error
                    break
                }
            }
            try stored(isLast: true) {
                for (version, uses) in writes { try store.applyRoutineUses(profileID: profileID, uses, version: version) }
            }
            if let failure { throw failure }
            if isOver() { return false }
        }
        await progress(.details(done: records.count, total: records.count))
        return true
    }
}
