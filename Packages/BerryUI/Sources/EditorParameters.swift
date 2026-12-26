import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// The values for the parameters of one editor tab. They are kept here only:
/// nothing stores them, and they are gone when the tab closes.
@MainActor
@Observable
final class EditorParameters {
    /// The parameters of the text, each once, in the order they are written.
    private(set) var names: [String] = []
    /// By name. A name that left the text keeps its value, for an Undo.
    var inputs: [String: ParameterInput] = [:] {
        didSet { problems = problems.filter { inputs[$0.key] == oldValue[$0.key] } }
    }
    /// What kept the last run from starting.
    private(set) var problems: [String: ParameterInput.Problem] = [:]
    /// The field the keyboard goes to after such a run.
    var fieldToFill: String?
    /// Why a statement of the text cannot be run with values.
    private(set) var refusal: ParameterRefusal?
    /// What each bare `?` is compared with or written to, by the name of its
    /// field, such as `city =` for `?1`.
    private(set) var subjects: [String: String] = [:]
    /// The places without a name in the text that was read last.
    @ObservationIgnored private var unnamed: [Unnamed] = []
    /// The values such places had in the texts before, the latest last.
    @ObservationIgnored private var remembered: [(places: [Unnamed], inputs: [String: ParameterInput])] = []
    /// Each holds the code of its statements, so there is an end to them.
    private static let mostRemembered = 20

    /// What a run is sent with, taken when it starts.
    struct Values: Sendable {
        /// For each statement its own, by the names in it.
        var ofStatements: [[TypedParameter]] = []
        /// Each once, by the name its field has.
        var shown: [TypedParameter] = []
    }

    /// A `?`, or a `?5` with the number as its subject.
    struct Unnamed: Sendable, Equatable {
        /// The name its field has.
        let name: String
        let code: String
        let subject: String?
    }

    /// Where the parameters of a text stand.
    struct Places: Sendable {
        var names: [String] = []
        /// Of the first statement that takes no values. Its parameters are
        /// not among `names`, since nothing could be done with a value.
        var refusal: ParameterRefusal?
        /// By where they begin, in UTF-16 units of the text.
        fileprivate var byStart: [Int: String] = [:]
        fileprivate var bareCount = 0
        fileprivate var unnamed: [Unnamed] = []
    }

    /// The parameters of each statement of `text`. A bare `?` is numbered
    /// through the text. A text that cannot be cut is read as one statement.
    nonisolated static func places(in text: String, driver: DriverID?) -> Places {
        var places = Places()
        guard text.utf8.contains(where: { ":?$@".utf8.contains($0) }) else { return places }
        guard let statements = try? StatementSplitter.split(text, driver: driver, listsRounds: false) else {
            places.add(text, at: 0, driver: driver)
            return places
        }
        for statement in statements {
            if let driver, let reason = StatementParameters.refusal(of: statement.sql, driver: driver) {
                places.refusal = places.refusal
                    ?? ParameterRefusal(reason: reason, driver: driver, lineNumber: line(of: statement, in: text))
            } else {
                places.add(statement.sql, at: statement.range.location, driver: driver)
            }
        }
        return places
    }

    /// Without the rounds of a repeated batch, which can be 10,000 and stand
    /// in the same place.
    private nonisolated static func once(_ statements: [StatementSplitter.Statement]) -> [StatementSplitter.Statement] {
        var seen: Set<Int> = []
        return statements.filter { $0.repeats == 1 || seen.insert($0.range.location).inserted }
    }

    func show(_ places: Places) {
        if places.names != names { names = places.names }
        if places.refusal != refusal { refusal = places.refusal }
        if places.unnamed != unnamed { moveValues(to: places.unnamed) }
    }

    /// A `?` has no name, so its value goes by the code before it: the value
    /// for `city = ?` stays with `city =`. Where two places have the same
    /// code, or only the place in a list tells them apart as in
    /// `VALUES (?, ?)`, an edit leaves open which value belongs to which. The
    /// fields are empty then, until the code before every `?` is again what
    /// it was, as after an Undo: a value beside the wrong `?` would be sent.
    private func moveValues(to places: [Unnamed]) {
        let values = inputs.filter { Places.isBare($0.key) }
        remembered.removeAll { $0.places == unnamed }
        if !values.isEmpty { remembered.append((places: unnamed, inputs: values)) }
        if remembered.count > Self.mostRemembered { remembered.removeFirst() }

        var shown = inputs.filter { !Places.isBare($0.key) }
        if let known = remembered.first(where: { $0.places == places }) {
            for (name, input) in known.inputs { shown[name] = input }
        }
        let old = Self.namesBySubject(unnamed)
        for (subject, name) in Self.namesBySubject(places) {
            guard let before = old[subject], let input = values[before] else { continue }
            shown[name] = input
        }
        unnamed = places
        inputs = shown
        var labels: [String: String] = [:]
        for place in places where place.subject != place.name { labels[place.name] = place.subject }
        subjects = labels
    }

    /// Without a subject or a field that several places have.
    private static func namesBySubject(_ places: [Unnamed]) -> [String: String] {
        let bySubject = Dictionary(grouping: places, by: { $0.subject ?? "" })
        let byName = Dictionary(grouping: places, by: { $0.name })
        var names: [String: String] = [:]
        for place in places {
            guard let subject = place.subject, bySubject[subject]?.count == 1, byName[place.name]?.count == 1 else { continue }
            names[subject] = place.name
        }
        return names
    }

    /// The values of each statement that is about to run. Throws a
    /// `ParameterRefusal`, or `ValuesMissing` once the fields are marked.
    func values(
        for statements: [StatementSplitter.Statement], in text: String, driver: DriverID
    ) throws -> Values {
        let distinct = Self.once(statements)
        let used = distinct.map { StatementParameters.uses(in: $0.sql, driver: driver) }
        guard used.contains(where: { !$0.isEmpty }) else { return Values(ofStatements: statements.map { _ in [] }) }
        for statement in distinct {
            if let reason = StatementParameters.refusal(of: statement.sql, driver: driver) {
                throw ParameterRefusal(reason: reason, driver: driver, lineNumber: Self.line(of: statement, in: text))
            }
        }
        var places = Self.places(in: text, driver: driver)
        // A selection can be read in another way than the whole text, such as
        // a statement in a comment.
        for statement in distinct where !places.has(statement, driver: driver) {
            places.add(statement.sql, at: statement.range.location, driver: driver)
        }
        show(places)
        var problems: [String: ParameterInput.Problem] = [:]
        var values = Values()
        var byPlace: [Int: [TypedParameter]] = [:]
        for (statement, uses) in zip(distinct, used) {
            var own: [TypedParameter] = []
            for use in uses where !own.contains(where: { $0.name == use.name }) {
                guard let shown = places.name(of: use, in: statement) else { continue }
                let input = inputs[shown] ?? ParameterInput()
                do {
                    var value = TypedParameter(name: use.name, type: input.type, value: try input.value(for: driver))
                    own.append(value)
                    value.name = shown
                    if !values.shown.contains(value) { values.shown.append(value) }
                } catch {
                    problems[shown] = error
                }
            }
            byPlace[statement.range.location] = own
        }
        values.ofStatements = statements.map { byPlace[$0.range.location] ?? [] }
        guard problems.isEmpty else {
            self.problems = problems
            fieldToFill = names.first { problems[$0] != nil }
            throw ValuesMissing()
        }
        return values
    }

    private nonisolated static func line(of statement: StatementSplitter.Statement, in text: String) -> Int {
        LineStartIndex(text as NSString).line(at: statement.range.location)
    }
}

private extension EditorParameters.Places {
    static func isBare(_ name: String) -> Bool { name.hasPrefix("?") }

    mutating func add(_ sql: String, at location: Int, driver: DriverID?) {
        for use in StatementParameters.uses(in: sql, driver: driver) {
            if use.isBare {
                bareCount += 1
            } else if Self.isBare(use.name) {
                bareCount = max(bareCount, Int(use.name.dropFirst()) ?? 0)
            }
            let name = use.isBare ? "?\(bareCount)" : use.name
            byStart[location + use.range.lowerBound.utf16Offset(in: sql)] = name
            if !names.contains(name) { names.append(name) }
            if use.isBare {
                unnamed.append(EditorParameters.Unnamed(name: name, code: use.code, subject: use.subject))
            } else if Self.isBare(name), !unnamed.contains(where: { $0.subject == name }) {
                unnamed.append(EditorParameters.Unnamed(name: name, code: name, subject: name))
            }
        }
    }

    func has(_ statement: StatementSplitter.Statement, driver: DriverID?) -> Bool {
        StatementParameters.uses(in: statement.sql, driver: driver).allSatisfy { name(of: $0, in: statement) != nil }
    }

    func name(of use: StatementParameters.Use, in statement: StatementSplitter.Statement) -> String? {
        byStart[statement.range.location + use.range.lowerBound.utf16Offset(in: statement.sql)]
    }
}

/// The run did not start, and the fields say why.
struct ValuesMissing: Error {}

/// Why a statement with parameters was not run.
struct ParameterRefusal: LocalizedError, Equatable {
    let reason: StatementParameters.Refusal
    let driver: DriverID
    let lineNumber: Int

    var errorDescription: String? { L("Nothing was run.") + " " + text }

    /// The same before a run.
    var text: String {
        let name = DriverRegistry.driverType(for: driver)?.displayName ?? driver.rawValue
        let line = String(lineNumber)
        return switch reason {
        case .engine:
            L("Line \(line): \(name) takes no values apart from the statement. Write the value into the statement.")
        case .statement(let lead):
            L("Line \(line): \(name) takes no parameters in a \(lead) statement. Write the value into the statement.")
        case .temporaryTable:
            L("Line \(line): SQL Server would drop this temporary table as soon as a statement with parameters ends. Create the table first, and fill it with INSERT.")
        case .clientCommand(let command):
            L("Line \(line): \(command) is a sqlcmd command, not SQL. Remove the line, or run the script with sqlcmd.")
        }
    }
}

/// What the assistant is told for a statement it cannot fill in.
struct ParametersForUser: LocalizedError {
    let names: [String]
    var errorDescription: String? {
        "The statement has the parameters \(names.joined(separator: ", ")), and only the user can fill them in and run it. BerryDB does not share the values."
    }
}

/// What the assistant is told for a statement that the server recorded and
/// the user has not changed. Running it would answer with its text.
struct ServerStatementForUser: LocalizedError {
    var errorDescription: String? {
        "The server recorded this statement, and the user has not changed it. It can be from another person, so only the user can run it."
    }
}

/// What the assistant is told for a batch that writes and that `GO` repeats.
/// It asks for each statement on its own, and such a batch is asked about
/// once as a whole.
struct RepeatedBatchForUser: LocalizedError {
    let counts: [Int]
    var errorDescription: String? {
        "A batch that writes runs several times (\(counts.map { "GO \($0)" }.joined(separator: ", "))), and only the user can run it."
    }
}

/// Puts into the question that `base` asks what the text of the statements
/// does not say.
struct RunPrompter: WritePrompter {
    let base: any WritePrompter
    let values: [TypedParameter]

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        await base.present(prompt.showing(values))
    }

    func explain(_ refusal: ReadOnlyRefusal, on target: WriteTarget) async {
        await base.explain(refusal, on: target)
    }

    func stillApproves(_ prompt: WritePrompt) async -> Bool {
        await base.stillApproves(prompt)
    }
}
