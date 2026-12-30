import BerryDriverKit
import Foundation

/// A server with the routines that a test gives it. It keeps what it was asked
/// for, and in which scope of catalog reads.
class ScriptedRoutines: TableRulesReading, RoutineReading, CatalogReadScoping, @unchecked Sendable {
    struct Call: Equatable {
        let name: String
        var routines: [RoutineID] = []
    }

    private let lock = NSLock()
    private var recorded: [(call: Call, scope: CatalogReadScope?)] = []
    private var ended: [Bool] = []

    var objects: [SchemaObjectSummary] = []
    var sources: [ViewSources] = []
    var rules: [TableRef: TableRules] = [:]
    var entries: [RoutineEntry] = []
    var listGaps: [RoutineGap] = []
    /// One without a text here is gone when its text is asked for.
    var texts: [RoutineID: RoutineText] = [:]
    var listError: (any Error)?
    var textError: (any Error)?
    /// The error that ends a question for the text of such a one.
    var textErrors: [RoutineID: any Error] = [:]
    /// How many texts one question answers. The rest is not read yet.
    var mostTexts = Int.max
    var opensScopes = false
    /// Runs after a question is recorded and before it is answered.
    var onCall: (@Sendable (Call) async throws -> Void)?

    var calls: [Call] { lock.withLock { recorded.map(\.call) } }
    var names: [String] { calls.map(\.name) }
    var askedTexts: [RoutineID] { calls.filter { $0.name == "texts" }.flatMap(\.routines) }
    /// Whether each scope ended well.
    var endedScopes: [Bool] { lock.withLock { ended } }

    /// Every question for one of `routines`, or for any when nil, ends in `error`
    /// after some time.
    func answerLate(
        for routines: Set<RoutineID>? = nil, after seconds: TimeInterval = 15, by clock: ManualClock, error: DriverError = ServerRefusal.late()
    ) {
        onCall = { call in
            guard call.name == "texts", routines.map({ !$0.isDisjoint(with: call.routines) }) ?? true else { return }
            clock.advance(by: seconds)
            throw error
        }
    }

    func scopes(of name: String) -> [CatalogReadScope?] { lock.withLock { recorded.filter { $0.call.name == name }.map(\.scope) } }
    func forgetCalls() { lock.withLock { recorded = [] } }

    func record(_ name: String, _ routines: [RoutineID] = []) async throws {
        let call = Call(name: name, routines: routines), scope = CatalogReadScope.current
        lock.withLock { recorded.append((call, scope)) }
        try await onCall?(call)
    }

    /// Puts one there, or another text in its place.
    func put(_ id: RoutineID, _ text: String, mark: String? = "1", facts: RoutineFacts = RoutineFacts(settings: [], events: []), isRebuilt: Bool = false) {
        put(id, RoutineText(text: text, form: .statement), mark: mark, facts: facts, isRebuilt: isRebuilt)
    }

    func put(
        _ id: RoutineID, _ text: RoutineText, mark: String? = "1", facts: RoutineFacts = RoutineFacts(settings: [], events: []),
        isRebuilt: Bool = false
    ) {
        entries.removeAll { $0.id == id }
        entries.append(RoutineEntry(id: id, facts: facts, mark: mark, isRebuilt: isRebuilt))
        texts[id] = text
    }

    func addTable(_ name: String, in database: String? = "dbo") {
        objects.append(SchemaObjectSummary(ref: TableRef(database: database, name: name), kind: .table, fingerprint: nil))
    }

    func beginCatalogReads() async throws -> CatalogReadScope? { opensScopes ? CatalogReadScope() : nil }
    func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async { lock.withLock { ended.append(commit) } }

    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [] }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: []) }
    func tableStats(_ ref: TableRef) async throws -> TableStats {
        TableStats(estimatedRowCount: nil, sizeBytes: nil, engine: nil, comment: nil)
    }
    func ddl(of object: SchemaObject) async throws -> String { "" }
    func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        try await record("objects")
        return objects
    }
    func viewSources(scope: SchemaScope) async throws -> [ViewSources] {
        try await record("sources")
        return sources
    }
    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        try await record("rules")
        return rules.filter { refs.contains($0.key) }
    }

    func routines(in scope: SchemaScope) async throws -> RoutineListing {
        try await record("list")
        if let listError { throw listError }
        return RoutineListing(entries: entries, gaps: listGaps, serverIDs: [:])
    }

    func routineTexts(of routines: [RoutineID], in listing: RoutineListing) async throws -> [RoutineID: RoutineText] {
        try await record("texts", routines)
        if let error = textError ?? routines.lazy.compactMap({ self.textErrors[$0] }).first { throw error }
        var answer: [RoutineID: RoutineText] = [:]
        for (place, id) in routines.enumerated() {
            answer[id] = place < mostTexts ? texts[id] : RoutineText(form: .statement, gap: .notReadYet)
        }
        return answer
    }
}

/// One that also resolves names itself, as PostgreSQL does.
class ScriptedNames: ScriptedRoutines, RoutineReferenceReading, @unchecked Sendable {
    var named: [RoutineID: RoutineUses]? = [:]
    var namedError: (any Error)?

    func namedReferences(in scope: SchemaScope) async throws -> [RoutineID: RoutineUses]? {
        try await record("named")
        if let namedError { throw namedError }
        return named
    }
}

/// One that also tells more about a single routine, as SQL Server does.
final class ScriptedReferences: ScriptedNames, RoutineDetailReading, @unchecked Sendable {
    var details: [RoutineID: RoutineUses] = [:]
    var detailError: (any Error)?

    /// Those of which the reader said that it knows the text.
    private(set) var knownTexts: Set<RoutineID> = []

    func references(of routine: RoutineID, knowsText: Bool) async throws -> RoutineUses {
        try await record("details", [routine])
        if knowsText { knownTexts.insert(routine) }
        if let detailError { throw detailError }
        return details[routine] ?? RoutineUses(uses: [], gaps: [])
    }
}

/// Errors as the drivers give them.
enum ServerRefusal {
    static func lock(_ code: Int32 = 1222) -> DriverError {
        var fields = ServerErrorFields()
        fields.isStop = true
        return .queryFailed(message: "Lock request time out period exceeded.", code: code, fields: fields)
    }

    /// The statement took longer than its connection allows.
    static func late() -> DriverError {
        var fields = ServerErrorFields()
        fields.code = "57014"
        fields.isStop = true
        return .queryFailed(message: "canceling statement due to statement timeout", code: nil, fields: fields)
    }

    static func failure(_ code: Int32 = 1205) -> DriverError {
        .queryFailed(message: "The query processor ran into an internal error.", code: code, fields: ServerErrorFields())
    }

    static func right() -> DriverError {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        return .queryFailed(message: "permission denied for sekret_name", code: 229, fields: fields)
    }
}
