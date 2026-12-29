import BerryCore
import BerryDriverKit

/// What a definition of either side means where a script will run. The texts
/// were read in a mode that changes no names.
struct SchemaScriptMeaning: Sendable {
    private let modes: Set<String>

    init(target: SchemaSnapshot) { modes = SQLModeMeaning.modes(in: target.facts?.sqlMode ?? "") }

    func obstacle(type: String? = nil, _ expressions: String?...) -> SchemaScriptObstacle? {
        SQLModeMeaning.changing(type: type, expressions.compactMap { $0 }, in: modes).map { .otherMeaning(mode: $0) }
    }
}
