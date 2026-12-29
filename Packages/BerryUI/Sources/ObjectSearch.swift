import BerryDriverKit
import Foundation

/// Finds tables, views and the other objects of a list by a part of their
/// names, or of the name that a person gave them in BerryDB. It is made once
/// for a list, and each search reads only the folded names, so it can run for
/// every key that is typed.
struct ObjectSearch: Sendable {
    struct GivenName: Sendable, Equatable {
        let text: String
        fileprivate let searched: SearchText

        init(_ text: String) {
            self.text = text
            searched = SearchText(text)
        }
    }

    private struct Name: Sendable {
        let own: SearchText
        /// With the schema before it.
        let qualified: SearchText

        init(_ object: SchemaObject, schema: SearchText?) {
            let name = SearchText(object.name)
            own = name
            qualified = schema.map { SearchText(name, of: $0) } ?? name
        }
    }

    private let names: [SchemaObject: Name]
    var given: [SchemaObject: GivenName]

    init(_ objects: [SchemaObject] = [], given: [SchemaObject: GivenName] = [:]) {
        // Many tables share a schema.
        let schemas = Dictionary(uniqueKeysWithValues: Set(objects.compactMap(\.database)).map { ($0, SearchText($0)) })
        names = Dictionary(
            objects.map { ($0, Name($0, schema: $0.database.flatMap { schemas[$0] })) }, uniquingKeysWith: { first, _ in first }
        )
        self.given = given
    }

    /// Those of `objects` whose own name matches come before those that only
    /// a given name finds.
    ///
    /// - Parameter withSchema: whether `schema.name` is searched instead of the
    ///   name.
    func found(_ typed: String, in objects: [SchemaObject], withSchema: Bool) -> [SchemaObject] {
        objects.found(by: typed) { object in
            let name = names[object] ?? Name(object, schema: object.database.map { SearchText($0) }), own = withSchema ? name.qualified : name.own
            return given[object].map { [own, $0.searched] } ?? [own]
        }
    }

    func givenName(of object: SchemaObject) -> String? { given[object]?.text }

    func spokenName(of object: SchemaObject) -> String {
        [object.name, givenName(of: object)].compactMap { $0 }.joined(separator: ", ")
    }

    /// Both names, since a narrow row cuts them. Empty, which shows nothing,
    /// for an object without a given one.
    func tooltip(of object: SchemaObject) -> String { given[object] == nil ? "" : spokenName(of: object) }
}
