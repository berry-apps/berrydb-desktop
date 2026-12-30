import BerryDiagram
import BerryDriverKit
import Foundation

/// What is said beside the pointer.
struct DiagramNote: Equatable {
    var title: String
    var sentences: [String] = []
}

extension DiagramText {
    /// How many keys are named where many run as one line.
    private static let listedKeys = 8

    /// What a line or a column means. For a card it is the table's name, and
    /// only where the zoom leaves the names out.
    /// - Parameter hasPlus: whether a click on a plus adds the missing table.
    ///   Then the note is short and leaves the diagram in sight.
    static func note(
        for target: DiagramTarget, in model: DiagramModel, zoom: CGFloat = 1, hasPlus: Bool = false, bundle: Bundle = berryModuleBundle
    ) -> DiagramNote? {
        switch target {
        // Their words are on them.
        case .note, .area: return nil
        case .table(let id):
            guard let table = model.tables.first(where: { $0.id == id }), zoom < DiagramScene.namesOnlyZoom || !table.mostReferenced.isEmpty
            else { return nil }
            return DiagramNote(title: name(of: table.ref, in: model), sentences: [mostReferenced(in: table, bundle: bundle)].compactMap { $0 })
        case .keys(let ids):
            let keys = model.lines.filter { ids.contains($0.id) }
            guard let first = keys.first else { return nil }
            if keys.count == 1 {
                let sentences = sentences(on: first, in: model, hasPlus: hasPlus, bundle: bundle)
                return DiagramNote(title: columns(of: first, in: model, bundle: bundle), sentences: hasPlus ? Array(sentences.prefix(2)) : sentences)
            }
            var lines = keys.prefix(listedKeys).map { key in
                [columns(of: key, in: model, bundle: bundle), key.constraint.onDelete.map { "ON DELETE \($0.rawValue)" }, key.keyCount?.there.formatted(), standing(of: key, bundle)]
                    .compactMap { $0 }.joined(separator: "  ")
                    + (back(of: key, in: model, bundle: bundle).map { "\n" + $0.columns + "  " + $0.count.formatted() } ?? "")
            }
            if keys.count > listedKeys { lines.append(localized("And \(keys.count - listedKeys) more", bundle)) }
            // Keys and likely relationships never run as one line.
            if first.isLikely {
                let confirmed = keys.count(where: \.isConfirmed), likely = keys.count - confirmed
                let parts = [likely > 0 ? likelyRelationships(likely, bundle) : nil, confirmed > 0 ? confirmedRelationships(confirmed, bundle) : nil]
                return DiagramNote(title: parts.compactMap { $0 }.joined(separator: ", "), sentences: lines)
            }
            return DiagramNote(title: foreignKeys(keys.reduce(0) { $0 + ($1.keyCount.map { $0.there + $0.back } ?? 1) }, bundle), sentences: lines)
        }
    }

    /// The keys between two groups that lead the other way.
    private static func back(of key: DiagramRelationship, in model: DiagramModel, bundle: Bundle) -> (columns: String, count: Int)? {
        guard let count = key.keyCount?.back, count > 0 else { return nil }
        let (child, parent) = ends(of: key, in: model, bundle: bundle)
        return (parent + " → " + child, count)
    }

    static func mostReferenced(in table: DiagramTable, bundle: Bundle = berryModuleBundle) -> String? {
        table.mostReferenced.isEmpty ? nil : localized("Most referenced: \(table.mostReferenced.joined(separator: ", "))", bundle)
    }

    static func foreignKeys(_ count: Int, _ bundle: Bundle) -> String {
        count == 1 ? localized("1 foreign key", bundle) : localized("\(count) foreign keys", bundle)
    }

    /// With the schema where the diagram has several.
    static func name(of table: TableRef, in model: DiagramModel) -> String {
        guard let schema = table.database, Set(model.tables.map(\.ref.database) + [schema]).count > 1 else { return table.name }
        return schema + "." + table.name
    }

    /// From the columns that have the key to those it refers to.
    static func columns(of key: DiagramRelationship, in model: DiagramModel, bundle: Bundle = berryModuleBundle) -> String {
        let (child, parent) = ends(of: key, in: model, bundle: bundle)
        return child + " → " + parent
    }

    static func ends(of key: DiagramRelationship, in model: DiagramModel, bundle: Bundle) -> (child: String, parent: String) {
        func side(_ table: TableRef, _ columns: [String]) -> String {
            let list = columns.joined(separator: ", ")
            return name(of: table, in: model) + (columns.isEmpty ? "" : columns.count == 1 ? "." + list : " (" + list + ")")
        }
        let (constraint, pairs) = (key.constraint, key.constraint.pairs)
        let parent = constraint.isTargetKnown
            ? side(constraint.target, pairs.compactMap(\.referencedColumn)) : localized("a table this account cannot see", bundle)
        return (side(constraint.source, pairs.map(\.column)), parent)
    }

    /// Which ends of a line say what is so. One that claims less can also mean
    /// that the columns or the unique keys were not read.
    static func knownEnds(of key: DiagramRelationship, in model: DiagramModel) -> (parent: Bool, child: Bool) {
        let table = model.tables.first { $0.id == key.child }
        return (
            parent: key.cardinality.parent == .exactlyOne || table?.state == .loaded,
            child: key.cardinality.child == .zeroOrOne || table?.uniqueKeys != nil
        )
    }

    /// What the key means for the rows of both tables. "Refer to" also fits a
    /// table that refers to itself.
    static func sentences(
        on key: DiagramRelationship, in model: DiagramModel, hasPlus: Bool = false, bundle: Bundle = berryModuleBundle
    ) -> [String] {
        if let count = key.keyCount {
            return [foreignKeys(count.there, bundle), back(of: key, in: model, bundle: bundle).map { $0.columns + ": " + foreignKeys($0.count, bundle) }]
                .compactMap { $0 }
        }
        let constraint = key.constraint
        let (child, parent) = (name(of: constraint.source, in: model), name(of: constraint.target, in: model))
        let isParentShown = model.tables.contains { $0.id == key.parent }
        let missing = isParentShown ? [] : [
            hasPlus ? localized("\(parent) is not on this diagram. Click the plus to add it.", bundle)
                : localized("\(parent) is not on this diagram.", bundle),
        ]
        if let evidence = key.evidence {
            let standing = evidence.isConfirmed
                ? localized("A person confirmed this relationship. No foreign key declares it.", bundle)
                : localized("Likely relationship. No foreign key declares it.", bundle)
            return [standing] + missing + reasons(evidence, for: key, in: model, bundle).map { $0 + "." }
        }
        let plan = planned(key.mark, bundle).map { [$0 + "."] } ?? []
        guard constraint.isTargetKnown else { return plan }
        let place = plan + missing
        if constraint.isEnforced == false { return place + [localized("The database does not enforce this key.", bundle)] }

        let isKnown = knownEnds(of: key, in: model)
        let ofParent: String? = if constraint.matchesPeriod {
            localized("Rows in \(parent) must cover the whole period of each row in \(child).", bundle)
        } else if key.cardinality.parent == .exactlyOne {
            localized("Each row in \(child) refers to exactly one row in \(parent).", bundle)
        } else if !isKnown.parent {
            nil
        } else {
            localized("A row in \(child) can refer to one row in \(parent), or to none.", bundle)
        }
        let ofChild = if !isKnown.child {
            localized("It is not known whether several rows in \(child) can refer to the same row in \(parent).", bundle)
        } else if key.cardinality.child == .zeroOrMany {
            localized("Any number of rows in \(child) can refer to one row in \(parent).", bundle)
        } else {
            localized("At most one row in \(child) can refer to a row in \(parent).", bundle)
        }
        let unchecked = constraint.isValidated == false
            ? localized("The database has not checked every existing row against this key.", bundle) : nil
        return place + [ofParent, ofChild, unchecked, deletion(on: constraint, child: child, parent: parent, bundle)].compactMap { $0 }
    }

    /// SQLite and libSQL check keys only on a connection that asks for it, so
    /// there it is what the key says and not what happens.
    private static func deletion(on key: ForeignKeyConstraint, child: String, parent: String, _ bundle: Bundle) -> String? {
        let columns = (key.onDeleteColumns ?? key.pairs.map(\.column)).joined(separator: ", ")
        guard key.isEnforced != nil else {
            return switch key.onDelete {
            case .cascade, .setNull, .setDefault:
                localized("The key says ON DELETE \(key.onDelete?.rawValue ?? ""). It applies only on connections that turn foreign keys on.", bundle)
            case .noAction, .restrict, nil: localized("The key is checked only on connections that turn foreign keys on.", bundle)
            }
        }
        return switch key.onDelete {
        case .cascade: localized("Deleting a row in \(parent) also deletes the rows in \(child) that refer to it.", bundle)
        case .setNull: localized("Deleting a row in \(parent) sets \(columns) to NULL in the rows in \(child) that refer to it.", bundle)
        case .setDefault:
            localized("Deleting a row in \(parent) sets \(columns) to its default value in the rows in \(child) that refer to it.", bundle)
        case .restrict, .noAction: localized("A row in \(parent) cannot be deleted while rows in \(child) refer to it.", bundle)
        case nil: nil
        }
    }
}
