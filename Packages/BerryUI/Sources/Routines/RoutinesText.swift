import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words of the screen for functions, procedures and triggers. Those about
/// a reading and what is missing in it are in `RoutineWords`.
///
/// None says that nothing uses a table, and where nothing was found it says
/// among how many.
enum RoutinesText {
    // MARK: The head

    static func total(_ count: Int) -> String { L("Functions, procedures and triggers: \(count)") }
    static func building(_ count: Int) -> String { L("Build statements while they run: \(count)") }
    static func unread(_ count: Int) -> String { L("Text not read: \(count)") }

    static func title(_ order: RoutineList.Order) -> String {
        switch order {
        case .tablesWritten: L("By tables written")
        case .name: L("By name")
        }
    }

    static func filtered(by table: TableRef) -> String { L("Only those that use the table or view \(name(of: table))") }

    /// Those with a gap can use the table unseen.
    static func canBeMissing(_ count: Int) -> String {
        L("Not read in full, so they can use this table or view too: \(count)")
    }

    // MARK: One row

    static func kind(_ kind: RoutineID.Kind) -> String {
        switch kind {
        case .function: L("Function")
        case .procedure: L("Procedure")
        case .aggregate: L("Aggregate")
        case .trigger: L("Trigger")
        }
    }

    /// Why it has no page to open. Nil for one that has.
    static func whyNoPage(_ id: RoutineID) -> String? {
        id.kind == .aggregate ? L("The server gives no definition of an aggregate.") : nil
    }

    /// - Parameter table: that of a trigger.
    static func kind(_ kind: RoutineID.Kind, on table: String?) -> String { table.map { L("Trigger on \($0)") } ?? self.kind(kind) }

    /// What stands below the name.
    static func details(_ row: RoutineList.Row, through view: String? = nil) -> String {
        var parts = [kind(row.id.kind, on: row.table)]
        if row.mark != .notChecked {
            parts += [L("Tables written: \(row.writes)"), L("Tables read: \(row.reads)")]
        }
        if let view { parts.append(through(view)) }
        if let name = row.account { parts.append(L("Runs as \(account(name))")) }
        return parts.joined(separator: " · ")
    }

    static func through(_ view: String) -> String { L("Through the view \(view)") }

    /// The store keeps no name of an account, and an empty one says nothing.
    static func account(_ name: String) -> String { name.isEmpty ? L("another account") : name }

    /// Why a routine is not read in full, each reason once.
    static func reasons(_ gaps: [RoutineGap]) -> String { eachReason(gaps).prefix(5).joined(separator: "\n") }

    static func eachReason(_ gaps: [RoutineGap]) -> [String] {
        var seen = Set<String>()
        return gaps.map { RoutineWords.reason($0) }.filter { seen.insert($0).inserted }
    }

    static func place(of hit: RoutineSearch.Hit) -> String {
        hit.count == 1 ? L("Line \(hit.line)") : L("Line \(hit.line), places in the text: \(hit.count)")
    }

    // MARK: Nothing found

    /// The filter by a table found nothing.
    static func noneNames(among searched: Int) -> String {
        L("Found no function, procedure or trigger that names this table or view, among the \(searched) that were read.")
    }

    static func noName(with typed: String, among listed: Int) -> String {
        L("No name contains “\(typed)”. Names searched: \(listed)")
    }

    static func noText(with typed: String, among texts: Int) -> String {
        L("No text contains “\(typed)”. Texts searched: \(texts)")
    }

    // MARK: Nothing to list

    struct Empty: Equatable {
        let title: String
        let detail: String
    }

    static func notRead(_ status: StoredSchemaStatus) -> Empty {
        if status.situation != .current { return Empty(title: status.title, detail: status.explanation) }
        return Empty(
            title: L("Functions, procedures and triggers were not read yet"),
            detail: L("BerryDB reads them after the tables, on a connection of their own.")
        )
    }

    /// The server listed none. What can be missing stands above it.
    static func none(_ driver: DriverID?, readAt: Date) -> Empty {
        let read = L("Last read on \(date(readAt)).")
        return switch driver {
        case .sqlite?: Empty(title: noneListed(driver), detail: L("SQLite has triggers and no stored functions or procedures.") + " " + read)
        case .libsql?: Empty(title: noneListed(driver), detail: L("libSQL has triggers and no stored functions or procedures.") + " " + read)
        default: Empty(title: noneListed(driver), detail: read)
        }
    }

    /// Without a full stop. SQLite and libSQL have triggers alone.
    static func noneListed(_ driver: DriverID?, bundle: Bundle = berryModuleBundle) -> String {
        driver == .sqlite || driver == .libsql
            ? String(localized: "No triggers", bundle: bundle)
            : String(localized: "No functions, procedures or triggers in the list of the server", bundle: bundle)
    }

    // MARK: Texts

    /// Why texts are not searched. Nil when they are.
    static func whyNoTexts(_ texts: RoutinesModel.Texts) -> String? {
        texts == .notKept ? L("This connection does not keep texts, so there is none to search.") : nil
    }

    /// Says that none is stored only when no part of one can be left. Whether
    /// there ever was one is not known any more.
    static func deleted(_ content: BerryStore.DeletedContent?) -> String {
        let off = L("This connection does not keep the text of functions, procedures and triggers.")
        guard let content else { return off }
        let rest = switch content {
        case .erased: L("None is stored now.")
        case .waiting: L("Parts of deleted content can still be in BerryDB's data file. BerryDB rewrites the file later to remove them.")
        case .fileTooLarge: L("Parts of deleted content can still be in BerryDB's data file. The file is too large for BerryDB to rewrite it by itself.")
        }
        return off + " " + rest
    }

    static let rewritePause = L("BerryDB can pause for some seconds while it rewrites the file.")

    static func rewrite(_ state: RoutinesModel.Rewrite) -> String? {
        switch state {
        case .idle: nil
        case .running: L("Rewriting the file…")
        case .gaveWay: L("BerryDB stopped rewriting the file because the file was in use. Try again.")
        case .needsSpace(let bytes): L("Rewriting the file needs \(Int64(bytes).formatted(.byteCount(style: .file))) of free space.")
        case .failed: L("The file could not be rewritten.")
        }
    }

    // MARK: Readings

    static func progress(_ step: RoutineCatalog.Step?) -> String {
        switch step {
        case nil: L("Starting. Another reading may have to end first.")
        case .listing?: L("Listing functions, procedures and triggers…")
        case let .texts(done, total)?: L("Texts read: \(done) of \(total)")
        case let .details(done, total)?: L("Details read: \(done) of \(total)")
        }
    }

    /// Nil while it is not known how much there is.
    static func count(_ step: RoutineCatalog.Step?) -> (done: Int, total: Int)? {
        switch step {
        case nil, .listing?: nil
        case let .texts(done, total)?, let .details(done, total)?: done < total ? (done, total) : nil
        }
    }

    private static var aboutDetails: String { L("Details are the tables and columns that the server finds in each text.") }

    /// What is left, and what it takes to read it.
    static func rest(_ count: Int) -> String {
        RoutineWords.withoutDetails(count) + ". " + aboutDetails + " " + L("BerryDB would send at least one statement for each.")
    }

    /// The words of an error can hold names and values, so only its kind is
    /// shown.
    static func failure(_ error: any Error) -> String {
        RoutineWords.notice(.failed(HarvestErrorCode(error))) ?? ""
    }

    static let storeFailed = L("The stored functions, procedures and triggers could not be read.")

    // MARK: Production

    static func readOnce(at date: Date) -> String {
        L("Read once on \(self.date(date)). The result is gone when the connection closes.")
    }

    /// What happens after a click on the buttons, before anybody clicks them.
    static func aboutOnce(_ driver: DriverID, hasDetails: Bool) -> [String] {
        var lines = [
            L("BerryDB does not read a production database by itself. “Read Once” reads the catalog one time: tables and views, functions, procedures and triggers, and their texts. It reads no rows and runs none of them.")
        ]
        // These two give one definition at a time.
        if driver == .mysql { lines.append(L("“Read Once” sends one statement for each of them.")) }
        if hasDetails {
            lines.append(L("“Read Once with Details” also sends at least one statement for each function, procedure and trigger.") + " " + aboutDetails)
        }
        return lines + [ProductionCheckText.connection(driver), L("What it reads stays in memory until the connection closes. Nothing of it is saved.")]
    }

    // MARK: Parts

    static func date(_ date: Date) -> String { ReadTime.withDay(date) }

    static func name(of id: RoutineID) -> String {
        SchemaObjectKey(database: id.database, name: id.name, kind: id.kind.rawValue).qualifiedName
    }

    static func name(of table: TableRef) -> String {
        SchemaObjectKey(database: table.database, name: table.name, kind: "table").qualifiedName
    }
}
