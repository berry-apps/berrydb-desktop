import BerryDriverKit
import BerryGraph
import SwiftUI

/// The page of a function, procedure or trigger: why it was not read in full,
/// the table of a trigger, what it uses, its properties, and who calls it. Two
/// tables can have triggers of one name, and then each has its part of the page,
/// the one that was clicked first.
///
/// It names the account that the routine runs as. The server was just asked
/// for it, and it is shown and kept nowhere.
struct RoutineOverview<Missing: View>: View {
    let state: ObjectTabState
    let isUsable: Bool
    let hasHistory: Bool
    var reading = RoutineReadingNotice()
    let onAction: (ObjectAction) -> Void
    @ViewBuilder let missing: Missing
    @State private var scroller = PageScroller()

    private var object: SchemaObject { state.object }

    var body: some View {
        ObjectPageFrame { widths, bar in
            if state.routines.value != nil {
                let routines = state.routinesInOrder
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        header
                        if routines.isEmpty { RoutineWarnings([L("The server lists it and tells nothing more about it.")]) }
                        ForEach(routines) { routine in
                            if routines.count > 1 { ObjectPartHeader(title: RoutineWording.kind(routine.id)) }
                            if routines.count > 1, routine.id == state.chosen {
                                ObjectPartNote(RoutineWording.opened(besides: routines.count - 1))
                            }
                            RoutineParts(
                                routine: routine, isOneOfSeveral: routines.count > 1, state: state, widths: widths, isUsable: isUsable,
                                hasHistory: hasHistory, reading: reading, onAction: onAction
                            )
                        }
                    }
                    .padding(.bottom, BerryTheme.Space.lg)
                    .inObjectPage()
                }
                .scrolledByKeys(scroller)
                .onChange(of: state.chosen) { scroller.position.scrollTo(edge: .top) }
            } else {
                VStack(spacing: 0) {
                    header.inObjectPage()
                    missing.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.trailing, bar)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            ObjectPageName(name: object.name)
            ObjectPlaceText(object: object, database: state.database).font(.callout)
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, BerryTheme.Space.lg)
        .padding(.bottom, BerryTheme.Space.sm)
    }
}

/// All about one routine.
private struct RoutineParts: View {
    /// Two routines on one page have the same lists, so each is named by its
    /// routine too.
    private struct Place: Hashable {
        let routine: RoutineID
        let part: RoutinePart
    }

    let routine: RoutineInfo
    let isOneOfSeveral: Bool
    let state: ObjectTabState
    let widths: ObjectListWidths
    let isUsable: Bool
    let hasHistory: Bool
    let reading: RoutineReadingNotice
    let onAction: (ObjectAction) -> Void

    private var recorded: RecordedRoutine? { state.recorded?.value }

    var body: some View {
        RoutineWarnings(RoutineWording.missing(routine))
        if routine.uses.gaps.contains(.notReadYet) || routine.uses.gaps.contains(.locked) {
            Button(L("Read Now")) { state.read() }.controlSize(.small).disabled(!isUsable || state.isReading)
        }
        if routine.hasFormerNameInText { ObjectPartNote(RoutineWords.formerName()) }
        if let table = routine.id.table {
            // The part of one of several has the table in its title.
            if !isOneOfSeveral { ObjectPartHeader(title: L("Belongs To")) }
            RoutineLinkRow(
                name: ObjectText.name(of: table, besides: object), basis: .server, readAt: state.routines.readAt, note: "",
                widths: widths, isUsable: isUsable, open: opening(.object(table))
            )
            .objectRow(0)
        }
        // The button of the bar is for the page, and each of several has a
        // history of its own.
        if isOneOfSeveral, hasHistory {
            Button(L("Show Changes in Schema History")) { onAction(.showHistory(routine.id)) }
                .buttonStyle(.link)
                .font(.callout)
                .padding(.vertical, 3)
        }
        if routine.uses.uses.isEmpty { ObjectPartNote(RoutineWording.nothingFound) }
        let parts = RoutinePart.parts(of: routine.id)
        ForEach(ListRow.rows(of: routine.id, parts.count)) { row in
            let part = parts[row.place]
            if let action = part.action {
                uses(part, RoutineUseRow.rows(of: routine.uses.uses, doing: action))
            } else if part == .properties {
                ObjectPartHeader(title: RoutineWording.title(part))
                properties
            } else if let stored = state.recorded {
                ObjectPartHeader(title: RoutineWording.title(part))
                callers(stored)
            }
        }
    }

    @ViewBuilder
    private var properties: some View {
        let properties = RoutineWording.properties(of: routine, on: state.driver)
        ForEach(ListRow.rows(of: Place(routine: routine.id, part: .properties), properties.count)) { row in
            RoutinePropertyRow(property: properties[row.place], widths: widths).objectRow(row.place)
        }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(state.unexplainedChanges[routine.id] ?? [], id: \.self) { ObjectPartNote($0) }
        }
    }

    @ViewBuilder
    private func uses(_ part: RoutinePart, _ rows: [RoutineUseRow]) -> some View {
        if !rows.isEmpty {
            ObjectPartHeader(title: RoutineWording.title(part), number: rows.count)
            ForEach(ListRow.rows(of: Place(routine: routine.id, part: part), rows.count)) { row in
                let use = rows[row.place], note = RoutineWording.note(on: use, recorded)
                RoutineLinkRow(
                    name: RoutineWording.name(of: use.target, besides: object), basis: use.basis, readAt: state.routines.readAt,
                    note: note, widths: widths, isUsable: isUsable, open: opening(use.target)
                )
                .objectRow(row.place)
            }
        }
    }

    @ViewBuilder
    private func callers(_ stored: StoredRoutines<RecordedRoutine>) -> some View {
        if let recorded = stored.value {
            let callers = recorded.callers[routine.id] ?? []
            ForEach(ListRow.rows(of: Place(routine: routine.id, part: .calledBy), callers.count)) { row in
                let caller = callers[row.place], target = caller.target
                // When the caller was read is not kept beside it.
                RoutineLinkRow(
                    name: RoutineWording.name(of: target, besides: object), basis: caller.basis, readAt: nil,
                    note: caller.kind, widths: widths, isUsable: isUsable, open: opening(target)
                )
                .objectRow(row.place)
            }
            if callers.isEmpty { ObjectPartNote(RoutineWording.noCallers(among: recorded.searched)) }
            RoutineWarnings(RoutineWording.callersCanBeMissing(recorded, of: routine.id, on: state.driver))
            ObjectPartNote(RoutineWording.notSearched(state.driver))
        } else {
            UnreadRoutines(stored: stored, isUsable: isUsable, reading: reading, onAction: onAction)
        }
    }

    private var object: SchemaObject { state.object }

    /// Nil for a name that leads to no known object, or to several.
    private func opening(_ target: RoutineUse.Target) -> (() -> Void)? {
        switch target {
        case .object(let table): return { onAction(.showDetails(table)) }
        case .routine(let id): return { onAction(.showRoutine(id)) }
        case .elsewhere, .notFound, .temporary, .oneOf: return nil
        }
    }
}

extension RecordedRoutine.Caller {
    var target: RoutineUse.Target {
        switch caller {
        case .routine(let id): .routine(id)
        case .view(let view): .object(view)
        }
    }

    var kind: String {
        switch caller {
        case .routine(let id): RoutineWording.kind(id)
        case .view: L("View")
        }
    }
}

/// Something that a routine uses, or that calls it: its name, how that is
/// known, and what else there is to say.
private struct RoutineLinkRow: View {
    let name: String
    let basis: RoutineUse.Basis
    let readAt: Date?
    let note: String
    let widths: ObjectListWidths
    let isUsable: Bool
    /// Nil where there is no page to open.
    let open: (() -> Void)?

    private var evidence: Evidence {
        RoutineUse(target: .notFound(""), action: .named, basis: basis).evidence(readAt: readAt)
    }

    var body: some View {
        ObjectListRow(isNarrow: widths.isNarrow, widths: widths.ofKeys) {
            if let open { ObjectLink(name: name, isUsable: isUsable, open: open) } else { ObjectCode(name) }
        } second: {
            EvidenceButton(evidence: evidence, text: RoutineWording.basis(basis), spoken: RoutineWording.basis(basis))
        } third: {
            Text(databaseText: note)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .help(note)
        }
    }
}

private struct RoutinePropertyRow: View {
    let property: RoutineWording.Property
    let widths: ObjectListWidths

    var body: some View {
        ObjectListRow(isNarrow: widths.isNarrow, widths: widths.ofProperties) {
            Text(databaseText: property.label).foregroundStyle(.secondary)
        } second: {
            Text(databaseText: property.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } third: {
            EmptyView()
        }
        .accessibilityElement(children: .combine)
    }
}
