import BerryStore

/// The names and descriptions of one table or view with its columns, without
/// the answers to findings. A column is found as the server compares names.
package struct ObjectAnnotations: Sendable {
    package let isEmpty: Bool
    private let entries: PlaceIndex<SchemaAnnotation>
    /// Whether one of them was written while the connection led to another
    /// server or file.
    package let hasSomeFromElsewhere: Bool

    init(_ annotations: [SchemaAnnotation], rule: NameRule) {
        var entries = PlaceIndex<SchemaAnnotation>(rule)
        for annotation in annotations { entries.insert(annotation, at: Self.parts(annotation.place.column, annotation.field)) }
        self.entries = entries
        hasSomeFromElsewhere = annotations.contains(where: \.isFromElsewhere)
        isEmpty = annotations.isEmpty
    }

    /// - Parameter column: nil for the table or view itself.
    package subscript(column: String?, field: SchemaAnnotation.Field) -> SchemaAnnotation? {
        entries[Self.parts(column, field)]
    }

    private static func parts(_ column: String?, _ field: SchemaAnnotation.Field) -> [NamePart] {
        [.column(column), .word(field.rawValue)]
    }
}
