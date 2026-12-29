import BerryDriverKit
import Foundation

/// The words about reading routines, for the screen, exports, the assistant
/// and agents alike.
///
/// A sentence says what was not read. None says that nothing uses a table: a
/// routine that builds a statement while it runs can use any.
public enum RoutineWords {
    /// Why the text of a routine, or a part of what it uses, is missing.
    public static func reason(_ gap: RoutineGap, in language: FindingWords.Language = .ofTheApp) -> String {
        reason(gap, spoken: FindingWords.Speech(language))
    }

    static func reason(_ gap: RoutineGap, spoken text: FindingWords.Speech) -> String {
        switch gap {
        case .missingRight(let right?): text("The account lacks the right \(right).")
        case .missingRight(nil): text("The account may not read it.")
        case .encrypted: text("Its text is encrypted.")
        case .tooLong(let bytes): text("Its text is too long to be read: \(text.number(Int64(bytes))) bytes.")
        case .notGiven: text("The server did not give the whole text.")
        case .notReadYet: text("Not read yet.")
        case .locked: text("Another session had locked it. BerryDB asks again at the next reading.")
        case .notSupported: text("BerryDB cannot read this kind.")
        case .failed(let code?): text("It could not be read. Error code: \(code)")
        case .failed(nil): text("It could not be read.")
        case .otherLanguage(let language): text("Written in \(language), so its text was not searched for tables.")
        case .notKept: text("This connection does not keep texts. The text was read and searched, but not stored.")
        case .notMasked: text("Its text was not kept: a password in it could not be masked for sure.")
        case .outsideScope(let schemas) where schemas.isEmpty: text("Only the chosen schemas were read.")
        case .outsideScope(let schemas): text("Schemas that were not read: \(firstNames(schemas))")
        case .partOfExtension(let name): text("Part of the extension \(name).")
        case .runTimeStatement: text("It builds a statement while it runs, so it can use more than its text shows.")
        case .columnsNotResolved: text("The server could not tell all columns.")
        case .dependsOnCaller(let name): text("Which object \(name) means depends on who runs it.")
        case .callsUnread(let id): text("It calls \(id.name), which was not read in full.")
        case .unknown: text("A later version of BerryDB stored the reason.")
        }
    }

    /// Why routines can be missing from a list.
    public static func listReason(_ gap: RoutineGap, in language: FindingWords.Language = .ofTheApp) -> String {
        listReason(gap, spoken: FindingWords.Speech(language))
    }

    static func listReason(_ gap: RoutineGap, spoken text: FindingWords.Speech) -> String {
        switch gap {
        case .missingRight(let right?): text("Some functions, procedures or triggers can be missing: the account lacks the right \(right).")
        case .missingRight(nil): text("Some functions, procedures or triggers can be missing: the account may not see all of them.")
        case .notSupported: text("Some functions, procedures or triggers are missing: BerryDB cannot read their kind or their name.")
        case .locked: text("Some functions, procedures or triggers can be missing: another session had locked them.")
        case .outsideScope: reason(gap, spoken: text)
        default: text("Some functions, procedures or triggers can be missing: the list could not be read in full.")
        }
    }

    /// What happened to a routine. A list from which some can be missing does
    /// not tell that one was removed.
    public static func change(_ kind: RoutineChange.Kind, in language: FindingWords.Language = .ofTheApp) -> String {
        change(kind, spoken: FindingWords.Speech(language))
    }

    static func change(_ kind: RoutineChange.Kind, spoken text: FindingWords.Speech) -> String {
        switch kind {
        case .added: text("Added")
        case .nowListed: text("Now listed")
        case .changed: text("Changed")
        case .noLongerListed: text("No longer listed")
        case .removed: text("Removed")
        }
    }

    /// What a reading has to tell. Nil when all went well.
    public static func notice(_ outcome: RoutineReadingOutcome, in language: FindingWords.Language = .ofTheApp) -> String? {
        notice(outcome, spoken: FindingWords.Speech(language))
    }

    static func notice(_ outcome: RoutineReadingOutcome, spoken text: FindingWords.Speech) -> String? {
        switch outcome {
        case .notNeeded, .cancelled, .read(isComplete: true): nil
        case .read(isComplete: false): text("Not all functions, procedures and triggers were read. The next reading goes on with the rest.")
        case .noConnection: text("Functions, procedures and triggers were not read: BerryDB could not open a second connection.")
        case .failed(.connectionFailed): text("Functions, procedures and triggers were not read: the connection was lost.")
        case .failed(.permissionDenied): text("Functions, procedures and triggers were not read: the account may not list them.")
        case .failed(.timeout): text("Functions, procedures and triggers were not read: the server did not answer in time.")
        case .failed(.storeWriteFailed): text("Functions, procedures and triggers were not stored: BerryDB could not write its data file.")
        case .failed: text("Functions, procedures and triggers were not read: the server reported an error.")
        }
    }

    /// Of routines about which the server can still tell more.
    public static func withoutDetails(_ count: Int, in language: FindingWords.Language = .ofTheApp) -> String {
        withoutDetails(count, spoken: FindingWords.Speech(language))
    }

    static func withoutDetails(_ count: Int, spoken text: FindingWords.Speech) -> String {
        text("Details not read yet: \(text.number(Int64(count)))")
    }

    /// Beside the sources of a view in `RoutineCatalog.viewsReadFromText`.
    public static func viewReadFromText(in language: FindingWords.Language = .ofTheApp) -> String {
        viewReadFromText(spoken: FindingWords.Speech(language))
    }

    static func viewReadFromText(spoken text: FindingWords.Speech) -> String { text("Found in the text of the view.") }

    /// For `RoutineInfo.hasFormerNameInText`.
    public static func formerName(in language: FindingWords.Language = .ofTheApp) -> String {
        formerName(spoken: FindingWords.Speech(language))
    }

    static func formerName(spoken text: FindingWords.Speech) -> String { text("The text still has the former name.") }

    /// Beside every text that is shown or exported.
    public static func maskedText(in language: FindingWords.Language = .ofTheApp) -> String {
        maskedText(spoken: FindingWords.Speech(language))
    }

    static func maskedText(spoken text: FindingWords.Speech) -> String {
        text("Values that look like passwords are masked. Others can remain.")
    }
}
