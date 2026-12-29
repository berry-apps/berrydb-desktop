import AppKit
import BerryDiagram

/// A part of the diagram for VoiceOver, which otherwise sees one picture.
/// AppKit declares these methods without an actor and calls them on the main
/// thread, where the elements are also made and used.
final class DiagramElement: NSAccessibilityElement, @unchecked Sendable {
    /// What the part selects. Nil for one that only says something.
    let target: DiagramTarget?
    private weak var canvas: DiagramCanvasView?
    /// In the scene: the place on the screen changes with every scroll.
    private let area: CGRect
    private let press: (@MainActor @Sendable () -> Void)?

    @MainActor
    init(
        _ role: NSAccessibility.Role, _ label: String, help: String? = nil, target: DiagramTarget? = nil, area: CGRect,
        in canvas: DiagramCanvasView, parent: Any, press: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.target = target
        self.area = area
        self.canvas = canvas
        self.press = press
        super.init()
        setAccessibilityRole(role)
        setAccessibilityLabel(label)
        setAccessibilityHelp(help)
        setAccessibilityParent(parent)
    }

    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { [canvas, area] in canvas?.frameOnScreen(of: area) ?? .zero }
    }

    override func isAccessibilityFocused() -> Bool {
        MainActor.assumeIsolated { [canvas, target] in
            guard let canvas, let target else { return false }
            return canvas.aids.selected == target && canvas.window?.firstResponder === canvas
        }
    }

    override func setAccessibilityFocused(_ isFocused: Bool) {
        MainActor.assumeIsolated { [canvas, target] in
            if isFocused, let target { canvas?.focus(on: target) }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated { [press] in press?() }
        return press != nil
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let target else { return false }
        MainActor.assumeIsolated { [canvas] in
            canvas?.focus(on: target)
            // The menu stays open until something is chosen, and VoiceOver
            // waits for this to return.
            DispatchQueue.main.async { canvas?.showContextMenuForSelection(nil) }
        }
        return true
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(accessibilityPerformPress): press != nil
        case #selector(accessibilityPerformShowMenu), #selector(setAccessibilityFocused): target != nil
        default: super.isAccessibilitySelectorAllowed(selector)
        }
    }
}

extension DiagramDrawing {
    /// The cards with their columns in the order of the arrow keys, and then
    /// the lines between them.
    @MainActor
    func elements(in canvas: DiagramCanvasView) -> [DiagramElement] {
        let tables = Dictionary(uniqueKeysWithValues: model.tables.map { ($0.id, $0) })
        // Once for all cards: there can be thousands of lines.
        let undeclared = DiagramText.undeclared(in: model)
        let cards = (tablesInOrder + [Self.omittedCard]).compactMap { id -> DiagramElement? in
            guard let table = tables[id], let frame = frame(of: id) else { return nil }
            guard id != Self.omittedCard else { return DiagramElement(.staticText, table.ref.name, area: frame, in: canvas, parent: canvas) }
            let target = DiagramTarget.table(id)
            let isGroup = table.state == .group
            // A group is opened, as a double click does.
            let card = DiagramElement(
                isGroup ? .button : .group, DiagramText.description(of: table, in: model, undeclared: undeclared[id] ?? []),
                help: DiagramText.mostReferenced(in: table),
                target: target, area: frame, in: canvas, parent: canvas
            ) { [weak canvas] in if isGroup { canvas?.onTable(.openDiagram, id) } else { canvas?.focus(on: target) } }
            let lines = scene.lines(of: id)
            let columns = lines.columns.compactMap { name, area in
                table.columns.first { $0.name == name }.map {
                    DiagramElement(.staticText, DiagramText.description(of: $0), area: area, in: canvas, parent: card)
                }
            }
            let footnote = lines.footnote.map { text, area in
                guard scene.isExpanded(id) != nil else { return DiagramElement(.staticText, text, area: area, in: canvas, parent: card) }
                return DiagramElement(.button, text, area: area, in: canvas, parent: card) { [weak canvas] in canvas?.onToggleColumns(id) }
            }
            let openEnds = scene.openEnds(of: id).compactMap { end -> DiagramElement? in
                guard let names = canvas.missingParents(of: end.keys)?.names else { return nil }
                return DiagramElement(.button, L("Add \(names)"), area: end.area, in: canvas, parent: card) { [weak canvas] in
                    canvas?.addParents(of: end.keys)
                }
            }
            card.setAccessibilityChildren(columns + openEnds + [footnote].compactMap { $0 })
            return card
        }
        let keys = model.lines.compactMap { key -> DiagramElement? in
            guard let place = scene.place(ofKey: key.id) else { return nil }
            let target = DiagramTarget.keys([key.id])
            return DiagramElement(
                // A level line has no height, and nothing to put a frame around.
                .staticText, DiagramText.description(of: key, in: model), help: DiagramText.sentences(on: key, in: model).joined(separator: " "),
                target: target, area: place.area.insetBy(dx: -3, dy: -3), in: canvas, parent: canvas
            ) { [weak canvas] in canvas?.focus(on: target) }
        }
        var marks: [(target: DiagramTarget, text: String, frame: CGRect?)] = []
        for area in board?.areas ?? [] {
            marks.append((target: .area(area.id), text: DiagramText.description(of: area, in: model), frame: scene.frame(ofArea: area.id)))
        }
        for note in board?.notes ?? [] {
            marks.append((target: .note(note.id), text: DiagramText.description(of: note, in: model), frame: scene.frame(ofNote: note.id)))
        }
        return cards + keys + marks.compactMap { mark in
            mark.frame.map { frame in
                DiagramElement(.staticText, mark.text, target: mark.target, area: frame, in: canvas, parent: canvas) { [weak canvas] in
                    canvas?.focus(on: mark.target)
                }
            }
        }
    }
}

extension DiagramText {
    /// - Parameter undeclared: the lines of the table that no foreign key
    ///   declares, where they are known already.
    static func description(
        of table: DiagramTable, in model: DiagramModel, undeclared: [DiagramRelationship]? = nil, bundle: Bundle = berryModuleBundle
    ) -> String {
        if table.state == .group { return table.ref.name + ", " + localized("group", bundle) }
        let (columns, keys) = (table.columns.count, model.relationships.count { $0.child == table.id || $0.parent == table.id })
        let undeclared = undeclared ?? model.guesses.filter { $0.child == table.id || $0.parent == table.id }
        let confirmed = undeclared.count(where: \.isConfirmed), likely = undeclared.count - confirmed
        return [
            table.ref.name,
            table.ref.database.map { localized("table in schema \($0)", bundle) } ?? localized("table", bundle),
            table.state != .loaded ? nil : columns == 1 ? localized("1 column", bundle) : localized("\(columns) columns", bundle),
            keys == 1 ? localized("1 relationship", bundle) : localized("\(keys) relationships", bundle),
            likely == 0 ? nil : likelyRelationships(likely, bundle), confirmed == 0 ? nil : confirmedRelationships(confirmed, bundle),
            planned(table.mark, bundle),
        ].compactMap { $0 }.joined(separator: ", ")
    }

    static func description(of area: DiagramBoard.Area, in model: DiagramModel, bundle: Bundle = berryModuleBundle) -> String {
        let names = model.tables.filter { area.tables.contains($0.id) }.map(\.ref.name)
        return localized("group \(area.title)", bundle) + ", " + names.joined(separator: ", ")
    }

    static func description(of note: DiagramBoard.Note, in model: DiagramModel, bundle: Bundle = berryModuleBundle) -> String {
        let table = note.table.flatMap { id in model.tables.first { $0.id == id }?.ref.name }
        return (table.map { localized("note on \($0)", bundle) } ?? localized("note", bundle)) + ", " + note.text
    }

    /// Says what the key and the question mark beside a column show.
    static func description(of column: DiagramColumn, bundle: Bundle = berryModuleBundle) -> String {
        [
            column.name, column.type.isEmpty ? nil : column.type,
            column.isPrimaryKey ? localized("Primary key", bundle) : nil,
            column.isForeignKey ? localized("Foreign key", bundle) : nil,
            column.isNullable ? localized("may be NULL", bundle) : nil,
            planned(column.mark, bundle),
        ].compactMap { $0 }.joined(separator: ", ")
    }

    static func description(of key: DiagramRelationship, in model: DiagramModel, bundle: Bundle = berryModuleBundle) -> String {
        let (child, parent) = ends(of: key, in: model, bundle: bundle)
        if let evidence = key.evidence {
            guard !evidence.isConfirmed else {
                return localized("confirmed relationship", bundle) + ", " + localized("\(child) refers to \(parent)", bundle)
            }
            return ([localized("likely relationship", bundle), localized("\(child) may refer to \(parent)", bundle)]
                + reasons(evidence, for: key, in: model, bundle)).joined(separator: ", ")
        }
        let isKnown = knownEnds(of: key, in: model)
        return [
            localized("\(child) references \(parent)", bundle), key.keyCount.map { foreignKeys($0.there, bundle) },
            key.keyCount.flatMap { $0.back == 0 ? nil : localized("\(parent) references \(child)", bundle) + ", " + foreignKeys($0.back, bundle) },
            !isKnown.parent ? nil : key.cardinality.parent == .exactlyOne ? localized("required", bundle) : localized("optional", bundle),
            !isKnown.child ? nil : key.cardinality.child == .zeroOrMany ? localized("many to one", bundle) : localized("one to one", bundle),
            planned(key.mark, bundle),
        ].compactMap { $0 }.joined(separator: ", ")
    }

    /// What the sign beside a part means.
    static func planned(_ mark: DiagramMark?, _ bundle: Bundle) -> String? {
        switch mark {
        case .added?: localized("New, not applied yet", bundle)
        case .changed?: localized("Changed, not applied yet", bundle)
        case .removed?: localized("To be removed, not applied yet", bundle)
        case nil: nil
        }
    }
}
