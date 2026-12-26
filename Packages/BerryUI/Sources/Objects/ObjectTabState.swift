import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// One thing read from the server: what the last successful read brought and
/// when, and why the last one failed.
struct ObjectReading<Value: Sendable>: Sendable {
    private(set) var value: Value?
    private(set) var readAt: Date?
    private(set) var failure: QueryFailure?
    private(set) var isReading = false

    mutating func begin() { isReading = true }

    mutating func stop() { isReading = false }

    mutating func finish(_ value: Value, at date: Date) {
        self.value = value
        readAt = date
        failure = nil
        isReading = false
    }

    /// What was read before stays.
    mutating func fail(_ failure: QueryFailure) {
        self.failure = failure
        isReading = false
    }
}

/// What an object tab asks the server. Tests answer in its place.
struct ObjectReader: Sendable {
    var detail: @Sendable (TableRef) async throws -> TableDetail
    var foreignKeys: @Sendable (TableRef) async throws -> [ForeignKeyConstraint]
    var stats: @Sendable (TableRef) async throws -> TableStats
    var definition: @Sendable (SchemaObject) async throws -> String
    var isListed: @Sendable (SchemaObject) async throws -> Bool
}

extension ObjectReader {
    init(catalog: SchemaCatalog) {
        self.init(
            detail: { try await catalog.tableDetail($0) },
            foreignKeys: { try await catalog.foreignKeys(touching: $0) },
            stats: { try await catalog.tableStats($0) },
            definition: { try await catalog.ddl(of: $0) },
            isListed: { try await catalog.isListed($0) }
        )
    }
}

/// The foreign keys of a table in both directions. A key of a table to itself
/// is in both.
struct ObjectKeys: Sendable, Equatable {
    let outgoing: [ForeignKeyConstraint]
    let incoming: [ForeignKeyConstraint]

    /// `touching` has only keys that `table` has or that refer to it.
    init(_ touching: [ForeignKeyConstraint], of table: TableRef) {
        let own = TableRef(database: table.database, name: table.name)
        outgoing = touching.filter { $0.source == own }
        incoming = touching.filter { $0.target == own || $0.source != own }
    }
}

/// The tab of one table, view, routine or trigger: what it is and its
/// definition.
@MainActor
@Observable
public final class ObjectTabState {
    enum Section: String, CaseIterable, Identifiable {
        case overview, definition

        var id: Self { self }
    }

    let object: SchemaObject
    let driver: DriverID
    /// The database that holds the object, or the file.
    let database: String

    /// Reads the section when it is shown for the first time.
    var section: Section {
        didSet {
            guard section != oldValue else { return }
            message = nil
            readIfNeeded()
        }
    }

    private(set) var detail = ObjectReading<TableDetail>()
    private(set) var keys = ObjectReading<ObjectKeys>()
    private(set) var stats = ObjectReading<TableStats>()
    private(set) var definition = ObjectReading<String>()
    /// Lines of `definition`, counted once for a text of any length.
    private(set) var lineCount = 0
    /// When the server was found not to list the object any more.
    private(set) var goneSince: Date?
    /// What the last copy or save did.
    private(set) var message: String?
    /// One-shot: the definition takes the keyboard.
    var wantsFocus = false
    /// Counts up when the schema was listed again and what is shown may be
    /// out of date. The view that shows the tab then reads it again.
    private(set) var revision = 0

    /// By which the text view keeps the size of its letters.
    @ObservationIgnored let documentID = UUID()
    @ObservationIgnored private let reader: ObjectReader
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let now: @MainActor () -> Date
    /// One for each section, so that a long count of rows goes on while the
    /// definition is read.
    @ObservationIgnored private var readings: [Section: Task<Void, Never>] = [:]
    @ObservationIgnored private var outdated: Set<Section> = []

    init(
        _ object: SchemaObject, at section: Section, driver: DriverID, database: String, reader: ObjectReader,
        pasteboard: NSPasteboard = .general, now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.object = object
        self.driver = driver
        self.database = database
        self.reader = reader
        self.pasteboard = pasteboard
        self.now = now
        self.section = object.kind.isRelational ? section : .definition
    }

    /// A routine or a trigger has no columns, keys or rows to show.
    var hasOverview: Bool { object.kind.isRelational }

    var isGone: Bool { goneSince != nil }

    /// Whether the shown section has something to show.
    var hasContent: Bool {
        switch section {
        case .overview: detail.value != nil
        case .definition: definition.value != nil
        }
    }

    var isReading: Bool {
        switch section {
        case .overview: detail.isReading || keys.isReading || stats.isReading
        case .definition: definition.isReading
        }
    }

    /// Why the shown section could not be read the last time.
    var failure: QueryFailure? {
        switch section {
        case .overview: detail.failure
        case .definition: definition.failure
        }
    }

    /// When the oldest part of the shown section was read.
    var readAt: Date? {
        switch section {
        case .overview:
            let times: [Date?] = [detail.readAt, keys.readAt, stats.readAt]
            return times.compactMap(\.self).min()
        case .definition:
            return definition.readAt
        }
    }

    /// The engine has foreign keys, and the object can have them.
    var hasForeignKeys: Bool { object.kind == .table && WorkspaceViewModel.hasDiagrams(driver) }

    /// SQLite and libSQL count the rows, and to count those of a view they
    /// have to run it.
    var readsStats: Bool { !(object.kind == .view && ObjectText.countsRows(driver)) }

    // MARK: Reading

    /// Shows a section with what the server says now.
    func show(_ section: Section) {
        let wanted = hasOverview ? section : .definition
        outdated.remove(wanted)
        // Through `section` it would be read twice.
        let isShown = self.section == wanted
        if !isShown { self.section = wanted }
        if wanted == .definition { wantsFocus = true }
        if isShown || !isReading { read() }
    }

    /// Reads the shown section unless it is there and up to date.
    func readIfNeeded() {
        let isOutdated = outdated.remove(section) != nil
        guard isOutdated || !(hasContent || isReading) else { return }
        // The rows are not counted again for a change of the structure.
        read(withStats: !isOutdated || stats.value == nil)
    }

    /// Reads the shown section again. What it shows stays until then.
    func read(withStats: Bool = true) {
        let section = section
        stopReading(section)
        message = nil
        switch section {
        case .overview:
            detail.begin()
            if hasForeignKeys { keys.begin() }
            if withStats, readsStats { stats.begin() }
        case .definition:
            definition.begin()
        }
        readings[section] = Task { [weak self] in
            switch section {
            case .overview: await self?.readOverview(withStats: withStats)
            case .definition: await self?.readDefinition()
            }
        }
    }

    /// The schema was listed again, by the user or after a statement that
    /// changed it.
    func schemaWasListed() {
        outdated = Set(Section.allCases)
        revision += 1
    }

    /// Ends the reading of a tab that is closed.
    func close() {
        for section in Section.allCases { stopReading(section) }
    }

    func waitUntilRead() async { await readings[section]?.value }

    private func stopReading(_ section: Section) {
        readings.removeValue(forKey: section)?.cancel()
        markStopped(section)
    }

    private func markStopped(_ section: Section) {
        switch section {
        case .overview:
            detail.stop()
            keys.stop()
            stats.stop()
        case .definition:
            definition.stop()
        }
    }

    /// One after another, since they share the connection of the user's own
    /// statements, and with the numbers last, which can take long.
    private func readOverview(withStats: Bool) async {
        let reader = reader, ref = object.ref
        let columns = await Self.outcome { try await reader.detail(ref) }
        guard !Task.isCancelled else { return }
        switch columns {
        case .success(let found):
            // SQLite answers for a table that does not exist with no columns.
            if found.columns.isEmpty, await noteIfGone(.overview) { return }
            guard !Task.isCancelled else { return }
            goneSince = nil
            detail.finish(found, at: now())
        case .failure(let failure):
            if await noteIfGone(.overview) { return }
            guard !Task.isCancelled else { return }
            detail.fail(failure)
            markStopped(.overview)
            return
        }
        if hasForeignKeys {
            let touching = await Self.outcome { try await reader.foreignKeys(ref) }
            guard !Task.isCancelled else { return }
            switch touching {
            case .success(let found): keys.finish(ObjectKeys(found, of: ref), at: now())
            case .failure(let failure): keys.fail(failure)
            }
        }
        if withStats, readsStats {
            let numbers = await Self.outcome { try await reader.stats(ref) }
            guard !Task.isCancelled else { return }
            switch numbers {
            case .success(let found): stats.finish(found, at: now())
            case .failure(let failure): stats.fail(failure)
            }
        }
    }

    private func readDefinition() async {
        let reader = reader, object = object
        let text = await Self.outcome { try await reader.definition(object) }
        guard !Task.isCancelled else { return }
        switch text {
        case .success(let found):
            goneSince = nil
            lineCount = Self.lines(in: found)
            definition.finish(found, at: now())
        case .failure(let failure):
            if await noteIfGone(.definition) { return }
            guard !Task.isCancelled else { return }
            definition.fail(failure)
        }
    }

    /// Whether the server says that it does not list the object. When it
    /// does not answer, that is not known, and the failure before it counts.
    private func noteIfGone(_ section: Section) async -> Bool {
        let reader = reader, object = object
        let answer = await Self.outcome { try await reader.isListed(object) }
        guard !Task.isCancelled, case .success(let isListed) = answer, !isListed else { return false }
        goneSince = now()
        markStopped(section)
        return true
    }

    private enum Outcome<Value: Sendable>: Sendable {
        case success(Value)
        case failure(QueryFailure)
    }

    private static func outcome<Value: Sendable>(
        of read: @Sendable () async throws -> Value
    ) async -> Outcome<Value> {
        do {
            return .success(try await read())
        } catch {
            return .failure(QueryFailure(error))
        }
    }

    /// As the editor numbers them.
    static func lines(in text: String) -> Int { LineStartIndex(text as NSString).lineCount }

    // MARK: The definition as text

    var canCopy: Bool { definition.value?.isEmpty == false }

    func copyDefinition() {
        guard let text = definition.value else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        say(L("Definition copied."))
    }

    /// `chooseFile` shows the save panel and returns nil when it is
    /// cancelled.
    func saveDefinition(chooseFile: @MainActor (String) -> URL? = { ExportPanel.chooseFile(named: $0, fileExtension: "sql") }) {
        guard let text = definition.value else { return }
        guard let url = chooseFile(object.name) else { return }
        do {
            // A script ends with a line break, or the next one joined to it
            // would go on in its last line.
            let script = text.hasSuffix("\n") ? text : text + "\n"
            try Data(script.utf8).write(to: url, options: .atomic)
            say(L("Saved as \(url.lastPathComponent)."))
        } catch {
            say(error.localizedDescription)
        }
    }

    private func say(_ text: String) {
        message = text
        NSAccessibility.announce(text)
    }
}
