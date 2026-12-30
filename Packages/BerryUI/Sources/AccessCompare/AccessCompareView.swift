import AppKit
import BerryCore
import BerryGraph
import SwiftUI

/// Compares the accounts of two servers: the choice of the pair on top, then
/// what each side is and what was not checked, then the accounts.
/// `AccessCompareModel` does the work.
struct AccessCompareView: View {
    @Bindable var model: AccessCompareModel
    let onClose: () -> Void

    private typealias Side = SchemaComparison.Side

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WrappingBar(spacing: BerryTheme.Space.sm) {
                Text(L("Compare Users and Privileges")).font(.headline).fixedSize().accessibilityAddTraits(.isHeader)
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            chooser.padding(.horizontal).padding(.vertical, BerryTheme.Space.sm)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: [model.choice.source, model.choice.target]) { model.followChoice() }
        // It can take minutes.
        .onChange(of: model.ending) {
            if let ending = model.ending { NSAccessibility.announce(ending.text) }
        }
        .confirmationDialog(
            L("Read the accounts of \(AccessCompareText.quoted(model.question?.names ?? []))?"),
            isPresented: Binding(get: { model.question != nil }, set: { if !$0 { model.question = nil } }),
            titleVisibility: .visible, presenting: model.question
        ) { question in
            Button(L("Read Once")) { model.confirm(question) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { question in
            Text(verbatim: AccessCompareText.aboutProduction(question.names))
        }
    }

    // MARK: The pair

    private var chooser: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            PairPicker(model.choice, isRunning: model.isRunning) {
                if model.reading.isEmpty {
                    Button(L("Compare")) { model.compare() }.buttonStyle(.borderedProminent).disabled(!model.canCompare)
                } else {
                    Button(L("Stop")) { model.stop() }
                }
            }
            if model.isSameConnection {
                AnnotationCaption(L("Both sides are the same connection. Choose another one for one of them."))
            } else if model.choice.isSameTwice {
                AnnotationCaption(L("Both connections lead to the same database, as far as their settings tell. What differs then is what each account may see."))
            }
        }
    }

    @ViewBuilder private var content: some View {
        if model.isOfChoice, let shown = model.shown {
            VStack(spacing: 0) {
                head
                Divider()
                // Until then the list below is of an earlier reading.
                if model.isRunning {
                    TabNotice(model.reading.isEmpty ? L("Comparing…") : Self.progress, symbol: "arrow.clockwise") { EmptyView() }
                }
                switch shown {
                case .comparison(let result): AccessCompareList(model: model, result: result)
                case .oneSide(let summary): AccessOneSideList(summary: summary)
                case .notComparable(let reason): message(AccessCompareText.notCompared, reason)
                case .nothing: message(AccessCompareText.neither, L("Nothing is known about the accounts of either server."))
                }
            }
        } else if !model.reading.isEmpty {
            StoppableProgress(text: Self.progress, done: nil, total: 0) { model.stop() }
        } else if model.isComparing {
            ProgressView(L("Comparing…"))
        } else {
            start
        }
    }

    private static var progress: String { L("Reading the privileges of all accounts…") }

    private func message(_ title: String, _ text: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(databaseText: text)
        }
        .scrollsWhereLow()
    }

    private var start: some View {
        ContentUnavailableView {
            Label(L("Compare the accounts of two servers"), systemImage: "person.line.dotted.person")
        } description: {
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                Text(L("Choose two connections of the same engine: PostgreSQL, MySQL, MariaDB or SQL Server."))
                ForEach(AccessCompareText.about) { line in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: line.label).fontWeight(.medium)
                        Text(verbatim: line.text)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: 460, alignment: .leading)
        }
        .scrollsWhereLow()
    }

    // MARK: What each side is

    private var head: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: BerryTheme.Space.lg) {
                side(.source)
                Divider()
                side(.target)
            }
            // As high as the longer side, with the line between them.
            .fixedSize(horizontal: false, vertical: true)
            .fitsFrom(width: 400)
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                side(.source)
                Divider()
                side(.target)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    @ViewBuilder private func side(_ side: Side) -> some View {
        if let kept = model.kept[side] {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: kept.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(kept.name)
                    Spacer(minLength: BerryTheme.Space.sm)
                    Button(kept.read == nil ? L("Read") : L("Read Again")) { model.readAgain(side) }
                        .controlSize(.small)
                        .disabled(!model.canCompare)
                        .accessibilityLabel(kept.read == nil ? L("Read “\(kept.name)”") : L("Read “\(kept.name)” again"))
                }
                if let reading = kept.read?.reading {
                    Text(verbatim: AccessCompareText.product(reading))
                    AnnotationCaption(AccessCompareText.database(reading))
                    AnnotationCaption(L("Read at \(ReadTime.text(kept.readAt))"))
                    // What a side does not show depends on it.
                    AnnotationCaption(L("Read with the account \(reading.listing.scope.reader.text)"))
                    if let failure = kept.failure { ProblemLabel(L("Could not be read again: \(failure)")) }
                } else {
                    ProblemLabel(L("Not checked") + ". " + (kept.failure ?? ""))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// What differs between the servers and what was not checked, then the
/// accounts, those that differ first, and how they were compared.
private struct AccessCompareList: View {
    @Bindable var model: AccessCompareModel
    let result: AccessCompareResult

    private typealias RowID = AccessCompareModel.RowID

    /// The lines above the accounts. The list draws one row in place of
    /// another where the ids of two are equal, in different sections too, and
    /// `result.unchecked` has plain numbers.
    private enum NoteID: Hashable { case timing(Int), server(Int) }

    private var summary: some View {
        Label(AccessCompareText.summary(result), systemImage: AccessCompareText.symbol(result))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var search: some View { TextField(L("Search"), text: $model.search).textFieldStyle(.roundedBorder) }

    /// By number, since two databases can have names that look the same.
    private func notes(_ lines: [String], _ id: (Int) -> NoteID) -> [(id: NoteID, text: String)] {
        lines.enumerated().map { (id: id($0.offset), text: $0.element) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                    summary
                    Spacer(minLength: BerryTheme.Space.sm)
                    search.frame(maxWidth: 200)
                }
                .fitsFrom(width: 588)
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    summary
                    search
                }
            }
            .padding(.horizontal)
            .padding(.vertical, BerryTheme.Space.sm)
            List(selection: $model.selection) {
                // Above the accounts, since it changes how they are read.
                if !result.timing.isEmpty || !result.server.isEmpty {
                    Section {
                        ForEach(notes(result.timing, NoteID.timing), id: \.id) { note in
                            AccessNote(text: note.text, symbol: "exclamationmark.triangle.fill", color: .orange)
                        }
                        ForEach(notes(result.server, NoteID.server), id: \.id) { note in
                            AccessNote(text: note.text, symbol: "server.rack", color: .secondary, font: .body)
                        }
                    }
                    .selectionDisabled()
                }
                if !result.unchecked.isEmpty {
                    let isOpen = model.isOpen(.notChecked)
                    Section {
                        FindingDisclosure(title: L("Not checked: \(result.unchecked.count.formatted())"), isOpen: isOpen) {
                            model.setOpen(.notChecked, !isOpen)
                        }
                        .fontWeight(.medium)
                        .accessibilityAddTraits(.isHeader)
                        .tag(RowID.notChecked)
                        if isOpen {
                            ForEach(result.unchecked) { line in
                                AccessUncheckedRow(line: line) {}.padding(.leading, BerryTheme.Space.lg).tag(RowID.unchecked(line.id))
                            }
                        }
                    }
                }
                Section {
                    ForEach(AccessCompareRow.Group.allCases, id: \.self) { group($0) }
                    if model.hasNoMatch {
                        Text(L("No matches")).foregroundStyle(.secondary).selectionDisabled()
                    }
                } header: {
                    Text(L("Accounts and roles")).accessibilityAddTraits(.isHeader)
                }
                Section {
                    ForEach(AccessCompareText.method(result), id: \.self) { AnnotationCaption($0) }
                } header: {
                    Text(L("How this was compared")).accessibilityAddTraits(.isHeader)
                }
                .selectionDisabled()
            }
            .listStyle(.inset)
            .accessibilityLabel(L("Compared accounts"))
            .onKeyPress(.return) { model.activate() ? .handled : .ignored }
            .onKeyPress(.rightArrow) { model.fold(true) ? .handled : .ignored }
            .onKeyPress(.leftArrow) { model.fold(false) ? .handled : .ignored }
        }
    }

    @ViewBuilder private func group(_ group: AccessCompareRow.Group) -> some View {
        let rows = model.rows(in: group), listed = model.listed(rows, of: group), isOpen = model.isOpen(.group(group))
        if !rows.isEmpty {
            FindingDisclosure(title: AccessCompareText.title(group, result.names), note: L("Accounts and roles: \(rows.count)"), isOpen: isOpen) {
                model.setOpen(.group(group), !isOpen)
            }
            .fontWeight(.medium)
            .accessibilityAddTraits(.isHeader)
            .tag(RowID.group(group))
            if isOpen {
                ForEach(listed) { row in account(row).padding(.leading, BerryTheme.Space.lg).tag(RowID.account(row.id)) }
                if listed.count < rows.count {
                    Button(L("Show All \(rows.count)")) { model.showAll(group) }
                        .buttonStyle(.link)
                        .padding(.leading, BerryTheme.Space.lg)
                        .tag(RowID.all(group))
                }
            }
        }
    }

    private func account(_ row: AccessCompareRow) -> some View {
        let isOpen = model.isOpen(.account(row.id))
        return VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            FindingDisclosure(title: row.title, note: row.note.isEmpty ? nil : row.note, isOpen: isOpen) {
                model.setOpen(.account(row.id), !isOpen)
            }
            if isOpen {
                ForEach(Array(AccessCompareText.parts(row, in: result).enumerated()), id: \.offset) { _, part in
                    if let heading = part.heading { Text(databaseText: heading).fontWeight(.medium) }
                    ForEach(Array(part.lines.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(databaseText: line.title).fixedSize(horizontal: false, vertical: true)
                            ForEach(Array(line.details.enumerated()), id: \.offset) { _, detail in AnnotationCaption(detail) }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.leading, BerryTheme.Space.lg)
            }
        }
        .padding(.vertical, 1)
    }
}

/// What the review found on the one side that was read. Nothing in it is a
/// difference.
private struct AccessOneSideList: View {
    let summary: AccessReviewSummary

    var body: some View {
        List {
            Section {
                Text(verbatim: AccessCompareText.oneSide)
                if let coverage = UserAccessText.coverage(summary.review.listing.scope) { AnnotationCaption(coverage) }
                AnnotationCaption(AccessReviewText.limits(summary.review.listing.scope.product))
                if let hidden = AccessReviewText.hidden(summary.review) {
                    AccessNote(text: hidden, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                if summary.found.isEmpty { Text(verbatim: AccessReviewText.nothing(summary.review)) }
            }
            ForEach(summary.found) { found in
                Section {
                    ForEach(found.risks) { AccessRiskRow(risk: $0, summary: summary, open: nil) { EmptyView() } }
                } header: {
                    Text(verbatim: "\(AccessReviewText.title(found.kind)) – \(AccessReviewText.count(found, on: summary.review.listing.scope.product))").accessibilityAddTraits(.isHeader)
                }
            }
            if !summary.unchecked.isEmpty {
                Section {
                    ForEach(summary.unchecked) { AccessUncheckedRow(line: $0) {} }
                } header: {
                    Text(L("Not checked")).accessibilityAddTraits(.isHeader)
                }
            }
            if !summary.nothingFound.isEmpty {
                Section {
                    ForEach(summary.nothingFound) { AccessNothingFoundRow(rule: $0) }
                } header: {
                    Text(L("No findings")).accessibilityAddTraits(.isHeader)
                }
            }
            if !summary.absent.isEmpty {
                AnnotationCaption(L("Rules that do not apply to this server: \(AccessReviewText.names(summary.absent))."))
            }
        }
        .listStyle(.inset)
        .accessibilityLabel(L("Review"))
    }
}
