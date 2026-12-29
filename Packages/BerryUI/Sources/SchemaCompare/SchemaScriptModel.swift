import AppKit
import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The target as it is when a script is written.
struct SchemaScriptTarget: Sendable {
    /// What has one of the names that were asked for.
    let objects: [SchemaSnapshot.Object]
    let designs: [SchemaObjectKey: TableDesign]
}

/// The script for what a comparison found: which differences are chosen, the
/// statements for them and those that lead back. It reads the target and never
/// writes to it.
@MainActor @Observable
final class SchemaScriptModel {
    typealias Item = SchemaScriptItem
    typealias Read = @MainActor (_ watched: Set<SchemaObjectKey>?, _ tables: [SchemaObjectKey]) async throws -> SchemaScriptTarget

    typealias Open = @MainActor (String) -> Void

    struct Names: Sendable {
        /// With the database, as the comparison shows them.
        let source: String
        let target: String
    }

    /// The differences of one table or view.
    struct Group: Identifiable, Sendable {
        let id: SchemaObjectKey
        let items: [Item]
    }

    /// A difference that a statement is for.
    struct Reason: Identifiable, Sendable {
        let id: Item.ID
        let text: String
    }

    /// One statement as it is shown.
    struct Row: Identifiable, Sendable {
        let id: Int
        /// Nil for a setting.
        let number: Int?
        let sql: String
        let reasons: [Reason]
        let notes: [SchemaNote]
    }

    private struct Written: Sendable {
        let script: SchemaScript
        let rows: [Row]
        let wayBack: [Row]
    }

    enum Phase: Equatable {
        /// `comparing` works out what can be written, `reading` asks the
        /// target, `writing` makes the statements.
        case comparing, reading, writing, done
        case failed(String)
    }

    let names: Names
    let gentler: OnlineSchemaChange?
    private(set) var phase = Phase.comparing
    private(set) var groups: [Group] = []
    private(set) var chosen: Set<Item.ID> = []
    /// Nil when nothing is chosen.
    private var written: Written?
    /// Whether the target is no longer what was compared.
    private(set) var isOutdated = false
    private(set) var isChecking = false
    /// Why a difference was not chosen, or a file not written.
    private(set) var notice: String?
    var showsWayBack = false
    var isGentle = false { didSet { if isGentle != oldValue { write() } } }

    @ObservationIgnored private(set) var builder: SchemaScriptBuilder?
    @ObservationIgnored private let make: @Sendable () -> SchemaScriptBuilder
    @ObservationIgnored private let driver: DriverID
    @ObservationIgnored private let dialect: any SQLDialect
    @ObservationIgnored private let version: String
    @ObservationIgnored private let readAt: Date
    /// What the comparison could not tell, for the file.
    @ObservationIgnored private let doubts: [String]
    /// Whether the last look at the target failed.
    @ObservationIgnored private var isUnchecked = false
    @ObservationIgnored private let read: Read
    /// Opens a text in an editor of the window. Nil while the window is not
    /// connected to the target.
    @ObservationIgnored private let editor: @MainActor () -> Open?
    @ObservationIgnored private var designs: [SchemaObjectKey: TableDesign] = [:]
    @ObservationIgnored private var checked: Set<SchemaObjectKey> = []
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Tells the answer of the last work from an older one.
    @ObservationIgnored private var turn = 0

    init(
        names: Names, driver: DriverID, dialect: any SQLDialect, version: String, readAt: Date, doubts: [String] = [],
        make: @escaping @Sendable () -> SchemaScriptBuilder, read: @escaping Read,
        editor: @escaping @MainActor () -> Open? = { nil }
    ) {
        self.names = names
        self.driver = driver
        self.dialect = dialect
        self.version = version
        self.readAt = readAt
        self.doubts = doubts
        self.make = make
        self.read = read
        self.editor = editor
        gentler = OnlineSchemaChange(driver)
    }

    var script: SchemaScript? { written?.script }
    /// The statements that are shown.
    var rows: [Row] { (showsWayBack ? written?.wayBack : written?.rows) ?? [] }
    var remarks: [String] { script.map { SchemaScriptText.remarks(on: $0, isWayBack: showsWayBack, in: builder) } ?? [] }

    // MARK: - Working it out

    /// Starts it, or looks at the target again when it comes back in sight.
    func appear() async {
        if builder == nil { start() } else { await checkTarget() }
    }

    private func start() {
        self.turn += 1
        let turn = self.turn
        task?.cancel()
        phase = .comparing
        task = Task { [make] in
            let made = await Task.detached(priority: .userInitiated) { make() }.value
            guard turn == self.turn else { return }
            builder = made
            let grouped = Dictionary(grouping: made.items, by: \.id.object)
            var seen: Set<SchemaObjectKey> = []
            let objects = made.items.map(\.id.object).filter { seen.insert($0).inserted }
            groups = objects.map { Group(id: $0, items: grouped[$0] ?? []) }
            chosen = made.usual
            write()
        }
    }

    func stop() {
        turn += 1
        task?.cancel()
        task = nil
    }

    /// Writes the script for what is chosen, and reads those tables of the
    /// target first that it does not know yet.
    func write() {
        guard let builder else { return }
        self.turn += 1
        let turn = self.turn
        task?.cancel()
        let chosen = self.chosen
        guard !chosen.isEmpty else {
            written = nil
            phase = .done
            return
        }
        let watched = builder.watched(by: chosen)
        let missing = builder.tables(for: chosen).filter { designs[$0] == nil }
        let isKnown = checked.isSuperset(of: watched) && missing.isEmpty
        phase = isKnown ? .writing : .reading
        let (isGentle, driver, dialect, version) = (self.isGentle, self.driver, self.dialect, self.version)
        task = Task { [read] in
            do {
                if !isKnown {
                    let found = try await read(builder.reading(for: chosen), missing)
                    guard turn == self.turn else { return }
                    designs.merge(found.designs) { _, new in new }
                    checked.formUnion(watched)
                    if !builder.isCurrent(found.objects, for: chosen) { isOutdated = true }
                    phase = .writing
                }
                let known = designs
                let made = await Task.detached(priority: .userInitiated) { () -> Written? in
                    guard let script = builder.script(for: chosen, read: known, isGentle: isGentle) else { return nil }
                    let server = SchemaServer(driver: driver, version: version)
                    func rows(_ statements: [SchemaScript.Statement], isWayBack: Bool) -> [Row] {
                        SchemaScriptText.rows(
                            of: statements, isWayBack: isWayBack, server: server, driver: driver, dialect: dialect, in: builder
                        )
                    }
                    return Written(
                        script: script, rows: rows(script.statements, isWayBack: false), wayBack: rows(script.wayBack, isWayBack: true)
                    )
                }.value
                guard turn == self.turn else { return }
                written = made
                phase = .done
            } catch {
                guard turn == self.turn else { return }
                phase = .failed(SchemaScriptText.failure(error, names))
            }
        }
    }

    // MARK: - Choosing

    /// Why an item is not in the script, whether that was known before or came
    /// up when it was written.
    func obstacle(of item: Item) -> SchemaScriptObstacle? { item.obstacle ?? (chosen.contains(item.id) ? script?.left[item.id] : nil) }

    func set(_ item: Item, isChosen: Bool) {
        guard let builder, item.obstacle == nil else { return }
        notice = nil
        if isChosen {
            let answer = builder.adding(item.id, to: chosen)
            if !answer.missing.isEmpty { notice = SchemaScriptText.conflict(item, needs: answer.missing) }
            guard answer.chosen != chosen else { return }
            chosen = answer.chosen
        } else {
            chosen = builder.removing(item.id, from: chosen)
        }
        write()
    }

    /// Everything but what deletes data. Such a one stays when it was chosen
    /// by itself.
    func chooseAll() {
        guard let builder else { return }
        notice = nil
        chosen.formUnion(builder.usual)
        write()
    }

    func chooseNone() {
        notice = nil
        chosen = []
        write()
    }

    /// How many differences that could be written are not chosen because they
    /// delete data or need one that does.
    var deletingLeftOut: Int { builder?.unasked.filter { !chosen.contains($0.id) }.count ?? 0 }

    // MARK: - Whether the target is still the same

    /// Reads what the script touches once more. When that fails, it is said
    /// and the script is taken as it is.
    func checkTarget() async {
        guard let builder, canTake else { return }
        let chosen = self.chosen
        isChecking = true
        isUnchecked = true
        defer { isChecking = false }
        do {
            let found = try await read(builder.reading(for: chosen), [])
            isUnchecked = false
            if !builder.isCurrent(found.objects, for: chosen) { isOutdated = true }
        } catch {
            if error is CancellationError { return }
            notice = L("It could not be checked whether the target changed. \(SchemaScriptText.failure(error, names))")
        }
    }

    // MARK: - Taking it along

    /// Not while the target is checked, so that it is not asked twice.
    var canTake: Bool { phase == .done && !isOutdated && !isChecking && !rows.isEmpty }
    var canOpen: Bool { editor() != nil }
    /// Why there are no files for a migration tool.
    var migrationReason: String? { script?.migrationObstacle.map(SchemaScriptText.reason) }

    /// Nil where the files hold no default that can be a secret.
    var migrationRemark: String? {
        guard migrationReason == nil, let columns = script?.defaultsOfTarget, !columns.isEmpty else { return nil }
        return SchemaScriptText.defaultsInFiles(columns)
    }

    /// Whether what is shown can still be taken after a look at the target.
    private func isReadyAfterCheck() async -> Bool {
        guard canTake else { return false }
        notice = nil
        await checkTarget()
        return canTake
    }

    /// The statements for the target or the way back as one text.
    func text(ofWayBack isWayBack: Bool, isMigration: Bool = false) -> String {
        guard let written else { return "" }
        let rows = isWayBack ? written.wayBack : written.rows
        let comments = Dictionary(rows.map { ($0.id, $0.reasons.map(\.text) + $0.notes.map(\.text)) }, uniquingKeysWith: { first, _ in first })
        let script = written.script
        let header = SchemaScriptText.header(
            names, script, version: version, readAt: readAt, isWayBack: isWayBack, chosen: chosen, doubts: doubts, isUnchecked: isUnchecked,
            in: builder
        )
        return script.text(of: isWayBack ? script.wayBack : script.statements, header: header, isMigration: isMigration) { statement in
            comments[statement.id] ?? []
        }
    }

    func copy() async {
        guard await isReadyAfterCheck() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text(ofWayBack: showsWayBack), forType: .string)
        NSAccessibility.announce(L("Script copied."))
    }

    func open() async {
        guard await isReadyAfterCheck(), let open = editor() else { return }
        open(text(ofWayBack: showsWayBack))
    }

    func save(chooseFile: @MainActor (String) -> URL? = { ExportPanel.chooseFile(named: $0, fileExtension: "sql") }) async {
        guard await isReadyAfterCheck() else { return }
        let name = showsWayBack ? L("Way back for \(names.target)") : L("Changes for \(names.target)")
        guard let url = chooseFile(name) else { return }
        write([(url, text(ofWayBack: showsWayBack))], options: .atomic)
    }

    /// Two files, for a tool that runs numbered migrations. One that is there
    /// is not written over.
    func saveMigration(at time: Date = Date(), chooseFolder: @MainActor () -> URL? = SchemaScriptModel.chooseFolder) async {
        guard migrationReason == nil, await isReadyAfterCheck(), let folder = chooseFolder() else { return }
        let name = SchemaMigrationName(at: time, title: names.target)
        var files = [(folder.appendingPathComponent(name.forward), text(ofWayBack: false, isMigration: true))]
        let back = text(ofWayBack: true, isMigration: true)
        if !back.isEmpty { files.append((folder.appendingPathComponent(name.back), back)) }
        if let there = files.first(where: { FileManager.default.fileExists(atPath: $0.0.path) }) {
            notice = L("“\(there.0.lastPathComponent)” is there already, so nothing was saved.")
            return
        }
        write(files, options: .withoutOverwriting)
    }

    private func write(_ files: [(url: URL, text: String)], options: Data.WritingOptions) {
        do {
            for file in files { try Data(file.text.utf8).write(to: file.url, options: options) }
            NSAccessibility.announce(L("SQL file saved."))
        } catch {
            notice = error.localizedDescription
        }
    }

    static func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = L("Choose")
        return panel.runModal() == .OK ? panel.url : nil
    }
}
