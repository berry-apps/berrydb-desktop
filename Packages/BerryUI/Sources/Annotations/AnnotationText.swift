import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words about names and descriptions.
public enum AnnotationScreenText {
    static func field(_ field: SchemaAnnotation.Field) -> String {
        switch field {
        case .displayName: L("Name")
        case .description: L("Description")
        case .refersTo: L("Refers to")
        case .refersNotTo: L("Does not refer to")
        // The word of a field that is not known is for the store and for files.
        default: field.check.map { FindingWords.name($0) } ?? L("Text of a newer version")
        }
    }

    static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }

    // MARK: On the page of a table

    /// What VoiceOver says before a text that stands without its title.
    static func label(_ field: SchemaAnnotation.Field, of name: String) -> String {
        field == .displayName ? L("Name of “\(name)”") : L("Description of “\(name)”")
    }

    /// The question before a text goes for good.
    static func delete(_ field: SchemaAnnotation.Field, of name: String) -> String {
        field == .displayName ? L("Delete the name of “\(name)”?") : L("Delete the description of “\(name)”?")
    }

    static func removed(_ column: String) -> String {
        L("The column “\(column)” was removed, so the text cannot be saved there. Copy it, or give it up with Cancel.")
    }

    static func add(_ field: SchemaAnnotation.Field) -> String {
        field == .displayName ? L("Add Name") : L("Add Description")
    }

    static func add(_ field: SchemaAnnotation.Field, to name: String) -> String {
        field == .displayName ? L("Add a name for “\(name)”") : L("Add a description for “\(name)”")
    }

    /// Who stands behind a text, and since when.
    public static func byline(_ entry: SchemaAnnotation) -> String {
        let day = date(entry.changedAt)
        switch entry.state {
        case .confirmed: return entry.author.map { L("Confirmed by \($0) on \(day)") } ?? L("Confirmed on \(day)")
        case .dismissed where entry.field == .refersNotTo:
            return entry.author.map { L("Ruled out by \($0) on \(day)") } ?? L("Ruled out on \(day)")
        case .dismissed: return entry.author.map { L("Set aside by \($0) on \(day)") } ?? L("Set aside on \(day)")
        case .suggested: return L("Suggested on \(day)")
        default: return day
        }
    }

    /// Who wrote it, beside the other text of a conflict. Two answers to a
    /// finding can have the same words and differ in what they mean.
    static func person(_ entry: SchemaAnnotation) -> String {
        entry.field.isFinding ? byline(entry) : [entry.author ?? L("No name given"), date(entry.changedAt)].joined(separator: ", ")
    }

    /// Of a query and of a comment only the mark is known, not what they were.
    ///
    /// - Parameter seen: what the texts were confirmed for.
    public static func changed(_ facts: Set<AnnotationFacts.Fact>, from seen: [AnnotationFacts], to now: AnnotationFacts?) -> String {
        /// Nil also when the texts were confirmed for different ones.
        func values(_ value: (AnnotationFacts) -> String?) -> (then: String, now: String)? {
            guard let now = now.flatMap(value) else { return nil }
            let before = Set(seen.compactMap(value)).subtracting([now])
            return before.count == 1 ? before.first.map { (then: $0, now: now) } : nil
        }
        let type = values { $0.type.map(shown) }
        let key = values { $0.primaryKey.map { $0.isEmpty ? L("none") : $0.map(shown).joined(separator: ", ") } }
        let order: [(AnnotationFacts.Fact, String)] = [
            (.type, type.map { L("type was \($0.then), now \($0.now)") } ?? L("type")),
            (.primaryKey, key.map { L("primary key was \($0.then), now \($0.now)") } ?? L("primary key")),
            (.query, L("query")), (.comment, L("comment in the database")),
        ]
        return L("Changed since it was confirmed: \(order.filter { facts.contains($0.0) }.map { $0.1 }.joined(separator: "; "))")
    }

    static let suggestion = L("Suggested, and confirmed by nobody yet.")

    /// A text that a person confirmed becomes a suggestion when its column was
    /// removed and another one got the name.
    static func doubt(_ count: Int) -> String {
        count == 1
            ? L("Written for an earlier table or column of this name. What does it belong to?")
            : L("The name and the description were written for an earlier table or column of this name. What do they belong to?")
    }

    /// The answer that a text belongs where it stands.
    static func here(_ column: String?, of object: SchemaObjectKey) -> String {
        if column != nil { return L("This Column") }
        return object.kind == SchemaObjectKind.table.rawValue ? L("This Table") : L("This View")
    }

    /// What was typed and not saved, as much of it as tells which text it is.
    static func setAside(_ text: String) -> String { L("Typed text, not saved: “\(linesJoined(text, limit: 80))”") }

    /// One of several lines, such as a list of codes, starts below its title,
    /// so that its lines stand in line.
    static func comment(_ text: String) -> String {
        let hasLines = text.split(whereSeparator: \.isNewline).count > 1
        return hasLines ? L("Comment in the database") + ":\n" + text : L("Comment in the database: \(text)")
    }

    static func noComments(_ reason: String) -> String { L("Comments of the columns not checked: \(reason)") }

    static func fromElsewhere(_ driver: DriverID) -> String {
        driver == .sqlite
            ? L("Some names were written while the connection led to another file.")
            : L("Some names were written while the connection led to another server.")
    }

    static func offer(_ offer: AnnotationEditor.Offer) -> String {
        L("Names and descriptions written for the database “\(offer.database)”: \(offer.count). Use them here?")
    }

    static let standingNotKnown = L("Not checked whether it still fits: what it was confirmed for is not known.")

    static let waiting = L(
        "The table or a column was renamed in a transaction that is still open. Its names and descriptions can be changed when the transaction ends."
    )

    /// Who sees names, descriptions and answers, and in whose name they are
    /// confirmed.
    static func reach(_ name: String??) -> String {
        [L("Kept in BerryDB on this Mac. Others get names, descriptions and answers with Export Names and Descriptions…"), author(name)]
            .compactMap { $0 }.joined(separator: " ")
    }

    private static func author(_ name: String??) -> String? {
        switch name {
        case nil: nil
        case .some(nil): L("Confirming without a name.")
        case .some(.some(let name)): L("Confirming as “\(name)”.")
        }
    }

    static func changedElsewhere(_ conflict: AnnotationMerge.Conflict) -> String {
        conflict.mine == nil ? L("This text was removed meanwhile.") : L("This text was changed meanwhile.")
    }

    static func changedMeanwhile(_ count: Int) -> String {
        L("Not saved, because another window changed the text meanwhile: \(count)")
    }

    // MARK: Taking names over

    /// Names of a file can hold characters that turn the words around them.
    static func shown(_ name: String) -> String { AnnotationText.shown(name) }

    static func place(_ place: SchemaAnnotation.Place) -> String {
        [place.object.qualifiedName, place.column].compactMap { $0 }.map(shown).joined(separator: " · ")
    }

    /// A place in another database of the connection.
    static func place(_ place: SchemaAnnotation.Place, in database: String?) -> String {
        [database.map(shown), Self.place(place)].compactMap { $0 }.joined(separator: " · ")
    }

    /// Why a place is proposed for texts of another one.
    static func proposal(_ reason: PlaceReason) -> String {
        switch reason {
        case .columns(let count, let total): L("Proposed, because it has these described columns: \(count) of \(total)")
        case .similarName: L("Proposed, because its name is similar")
        case .onlyOneLeft: L("Proposed, because it has the same type and is the only column left without a text")
        }
    }

    static let sameName = L("Proposed, because it has the same name here")

    /// What names were looked up in. A recorded schema says nothing about
    /// what came after it, so its time is always said.
    static func basis(_ basis: AnnotationBasis) -> String {
        switch basis {
        case .recorded(let date, _): L("Compared with the schema that BerryDB read on \(time(date)).")
        case .tables(nil): L("Only the tables were looked for: BerryDB has not recorded the columns of this database.")
        case .tables(let date?):
            L("Only the tables were looked for: the columns were recorded on \(time(date)), and the schema can be another one now.")
        }
    }

    static func notCovered(_ tables: [String]) -> String {
        L("Not checked, because this comparison does not cover these tables: \(tables.count) (\(firstNames(tables.map(shown))))")
    }

    static func ofLaterKinds(_ count: Int) -> String {
        L("Texts that a newer version of BerryDB added, and this one keeps without showing them: \(count)")
    }

    /// Where no name is left without its place.
    static func allFound(_ basis: AnnotationBasis?) -> String {
        guard let basis else {
            // The list was of one place, and says nothing about the rest.
            return L("Nothing is left to choose here.")
        }
        return basis.isComplete ? L("Every name has its table or column.") : L("Every name that was checked has its table or column.")
    }

    private static func time(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    static let noTables = L("Not checked which names have a table here: the tables of this database are not listed yet.")

    static func leftOut(_ entries: AnnotationFile.LeftOut) -> String {
        L("Entries that this version cannot use, and leaves out: \(entries.count) (\(firstNames(entries.names)))")
    }

    static func notInFile(_ entries: AnnotationFile.LeftOut) -> String {
        L("Not in the file, because their table or column has a name that a file cannot hold: \(entries.count) (\(firstNames(entries.names)))")
    }

    /// Which of several databases a question or a result is about.
    static func database(_ name: String, bundle: Bundle = berryModuleBundle) -> String {
        String(localized: "Database: \(name)", bundle: bundle)
    }

    static func withRowValues(_ count: Int) -> String {
        L("Not exported, because they hold values from rows: \(count)")
    }

    static func notShown(_ count: Int) -> String {
        L("Not exported, because this version cannot show them: \(count)")
    }

    // MARK: Failures

    /// Why the texts could not be read or saved.
    public static func failure(_ error: any Error) -> String {
        switch error {
        case SchemaAnnotations.Refusal.tooLong(let limit): L("The text is too long. It can have \(limit) characters.")
        case SchemaAnnotations.Refusal.notOneLine: L("A name has one line. Write the rest as a description.")
        case SchemaAnnotations.Refusal.unnamed: L("A column without a name can have no text.")
        case SchemaAnnotations.Refusal.otherState: L("Only a finding can be set aside.")
        case NotKept.empty: L("Write the text first.")
        case NotKept.connection: L("Names are kept only for a saved connection.")
        case NotKept.tables: noTables
        case SchemaFile.Failure.tooLarge: L("The file is larger than 64 MB, the most that BerryDB opens.")
        case SchemaFile.Failure.notSchemaFile: L("This is not a file of names that BerryDB saved.")
        case SchemaFile.Failure.damaged: L("The file is damaged: a part of it is missing or was changed so that it cannot be read.")
        case SchemaFile.Failure.unknownEngine(let name):
            L("The file is of a kind of server that this version does not know: \(shown(name)). Update BerryDB to open it.")
        case SchemaFile.Failure.newerVersion(let version):
            L("The file was written by a newer version of BerryDB (format \(version), this version reads up to \(AnnotationFile.version)). Update BerryDB to open it.")
        default: error.localizedDescription
        }
    }

    enum NotKept: Error {
        case connection
        /// The window lists the tables of another database, or none yet.
        case tables
        case empty
    }
}
