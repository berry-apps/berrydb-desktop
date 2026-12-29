import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// How a routine is written into the store and read back. Everything that is
/// written goes through here, so that nothing gets there unmasked.
enum RoutineStorage {
    /// Rises when `SQLSecretRedactor.redact(routine:driver:)`, `redact(prose:)`
    /// or `masked(_:driver:)` masks something that it left before, so that
    /// what is stored is masked again.
    static let maskVersion = 4

    // MARK: Masking

    /// Without a password and without the name of an account. The list and the
    /// texts are compared by these facts, so both are made here.
    ///
    /// An account that a definition names stays one, without its name. So a
    /// routine that gets another owner is not another version.
    static func masked(_ facts: RoutineFacts, driver: DriverID) -> RoutineFacts {
        var facts = withoutSecrets(facts, driver: driver)
        facts.runsAs = switch facts.runsAs {
        case .owner?: .owner(nil)
        case .account?: .account("")
        case .caller?: .caller
        case nil: nil
        }
        return facts
    }

    /// Without a password. An account that may read the routine may also see
    /// whose rights it runs with, so that stays for the screen.
    static func withoutSecrets(_ facts: RoutineFacts, driver: DriverID) -> RoutineFacts {
        var facts = facts
        facts.signature = facts.signature.flatMap { SQLSecretRedactor.redact(routine: $0, driver: driver) }
        facts.settings = facts.settings.map { SQLSecretRedactor.redact(prose: $0) }
        return facts
    }

    /// A text that cannot be masked is neither kept nor scanned.
    static func masked(_ text: RoutineText, driver: DriverID) -> RoutineText {
        guard let plain = text.text else { return text }
        guard let masked = SQLSecretRedactor.redact(routine: plain, driver: driver) else {
            return RoutineText(form: text.form, gap: text.gap ?? .notMasked)
        }
        return RoutineText(text: masked, form: text.form, gap: text.gap)
    }

    /// What `BerryStore.maskRoutinesAgain` takes.
    static func maskedAgain(
        _ record: SchemaRoutineRecord, driver: DriverID
    ) throws -> (maskedFacts: String, maskedText: String?, gap: String?) {
        // Facts that cannot be read are of a later version of the app, which
        // has masked them by its own rules.
        let facts = try Self.facts(record.facts).map { try json(Self.masked($0, driver: driver)) } ?? record.facts
        guard let text = record.text else { return (facts, nil, record.gap) }
        guard let masked = SQLSecretRedactor.redact(routine: text, driver: driver) else {
            return (facts, nil, try json(RoutineGap.notMasked))
        }
        return (facts, masked, record.gap)
    }

    // MARK: Shapes

    /// The same value is always the same text, since the store compares it.
    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func facts(_ json: String) -> RoutineFacts? { try? JSONDecoder().decode(RoutineFacts.self, from: Data(json.utf8)) }

    /// The gap of a text that was read now. A server can give the first part of
    /// a text alone, and later no text at all. The store then keeps the first
    /// part with the new gap, so the two have to be told apart by the gap.
    static func gap(of read: RoutineText) throws -> String? {
        if read.text != nil, read.gap == .notGiven { return firstPartAlone }
        return try read.gap.map { try json($0) }
    }

    /// Of a numbered procedure on SQL Server. Reads as `notGiven`, which has no
    /// value of its own.
    static let firstPartAlone = #"{"notGiven":{"firstPartAlone":true}}"#

    static func gap(_ json: String?) -> RoutineGap? {
        guard let json else { return nil }
        return (try? JSONDecoder().decode(StoredRoutineGap.self, from: Data(json.utf8)))?.gap ?? .unknown
    }

    static func gaps(_ json: String?) -> [RoutineGap] {
        guard let json else { return [] }
        return (try? JSONDecoder().decode([StoredRoutineGap].self, from: Data(json.utf8)))?.map(\.gap) ?? [.unknown]
    }

    // MARK: Names

    static func key(_ id: RoutineID) -> SchemaRoutineKey {
        SchemaRoutineKey(
            database: id.database, name: id.name, kind: id.kind.rawValue, onDatabase: id.table?.database, onTable: id.table?.name
        )
    }

    /// Nil for a kind that only a later version of the app knows.
    static func id(_ key: SchemaRoutineKey) -> RoutineID? {
        RoutineID.Kind(rawValue: key.kind).map { kind in
            RoutineID(
                kind: kind, name: key.name, database: key.database, table: key.onTable.map { TableRef(database: key.onDatabase, name: $0) }
            )
        }
    }

    /// The kind of a target that is a table or a view, beside those of
    /// `RoutineID.Kind`.
    static let object = "object"

    /// What is known by its name here. A name that leads to nothing, or out of
    /// the database, is in `StoredRoutineUses` alone.
    static func rows(of uses: RoutineUses, by key: SchemaRoutineKey) -> [SchemaRoutineUseRecord] {
        uses.uses.flatMap { use -> [SchemaRoutineUseRecord] in
            func row(_ database: String?, _ name: String, _ kind: String) -> SchemaRoutineUseRecord {
                SchemaRoutineUseRecord(
                    routine: key, targetDatabase: database, targetName: name, targetKind: kind, action: use.action.rawValue,
                    basis: use.basis.rawValue
                )
            }
            return switch use.target {
            case .object(let table): [row(table.database, table.name, object)]
            case .oneOf(let tables): tables.map { row($0.database, $0.name, object) }
            case .routine(let id): [row(id.database, id.name, id.kind.rawValue)]
            case .elsewhere, .notFound, .temporary: []
            }
        }
    }

    // MARK: Records

    static func entry(_ record: SchemaRoutineRecord) -> RoutineEntry? {
        guard let id = Self.id(record.key) else { return nil }
        // Facts that cannot be read are not known, and not empty.
        let facts = Self.facts(record.facts)
        return RoutineEntry(
            id: id, facts: facts ?? RoutineFacts(settings: [], events: []), mark: record.mark, isRebuilt: false,
            gap: reason(record) ?? (facts == nil ? .unknown : nil)
        )
    }

    /// Why the text of the last reading is not there. The text of an earlier
    /// one can still be. A current text of the place that the connection led
    /// to before is not the one of this place.
    static func reason(_ record: SchemaRoutineRecord) -> RoutineGap? {
        if let gap = Self.gap(record.gap) { return gap }
        return record.removedAt == nil && record.textReadAt == nil ? .notReadYet : nil
    }

    /// Of a record that was read with its text.
    static func text(_ record: SchemaRoutineRecord) -> RoutineText {
        let isOfThisPlace = record.removedAt != nil || record.textReadAt != nil
        return RoutineText(text: isOfThisPlace ? record.text : nil, form: .statement, gap: reason(record))
    }
}
