import BerryGraph
import BerryStore
import SwiftUI

/// Shows the sheet about names or comments over the window that
/// `WorkspaceViewModel.annotationSheetPlace` names.
struct AnnotationSheets: ViewModifier {
    let viewModel: WorkspaceViewModel
    let place: String?

    func body(content: Content) -> some View {
        let isHere = viewModel.annotationSheetPlace == place
        content.sheet(item: Binding(
            get: { isHere ? viewModel.annotationSheet : nil },
            set: { if $0 == nil { viewModel.annotationSheet = nil } }
        )) { sheet in
            let width: CGFloat = 520, close = { viewModel.annotationSheet = nil }
            switch sheet {
            case .importing(let model): AnnotationImportSheet(model: model, onClose: close).frame(width: width)
            case .placing(let model): AnnotationPlacingSheet(model: model, onClose: close).frame(width: width)
            case .comment(let draft): CommentSheet(draft: draft, onClose: close).frame(width: width)
            case .reviewing(let model): ReviewChangesSheet(model: model)
            }
        }
    }
}

/// What a file of names would change here, the texts that two people wrote
/// differently, and afterwards the names that have no table.
struct AnnotationImportSheet: View {
    let model: AnnotationImport
    let onClose: () -> Void
    @State private var showsAdded = false

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Text(L("Import Names and Descriptions")).font(.headline)
            AnnotationCaption(L("From \(model.source) into \(model.destination). Nothing in the database changes."))
            switch model.phase {
            case .reading, .saving:
                ProgressView().controlSize(.small).accessibilityLabel(L("Reading…"))
            case .failed(let reason):
                ProblemLabel(reason)
            case .review:
                if let merge = model.merge { review(merge) }
            case .done(let outcome):
                done(outcome)
                if model.placing.phase != .shown || !model.placing.rows.isEmpty { AnnotationPlacingList(model: model.placing) }
            }
            buttons
        }
        .padding()
        .task { await model.load() }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            if case .done = model.phase {
                Button(L("Done"), action: onClose).keyboardShortcut(.defaultAction)
            } else {
                Button(L("Cancel"), action: onClose).keyboardShortcut(.cancelAction).disabled(model.phase == .saving)
                Button(L("Import")) { model.save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canSave)
            }
        }
    }

    private func done(_ outcome: AnnotationImport.Outcome) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Label(L("Texts saved: \(outcome.added + outcome.updated + outcome.taken)"), systemImage: "checkmark.circle")
            counts([
                (outcome.added, L("New: \(outcome.added)")), (outcome.updated, L("Updated: \(outcome.updated)")),
                (outcome.unchanged, L("Already here: \(outcome.unchanged)")),
                (outcome.taken, L("Conflicts, the other text taken: \(outcome.taken)")),
                (outcome.kept, L("Conflicts, the text here kept: \(outcome.kept)")),
            ])
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    /// Without those of which there are none.
    private func counts(_ lines: [(count: Int, text: String)]) -> some View {
        ForEach(lines.filter { $0.count > 0 }, id: \.text) { Text(verbatim: $0.text) }
    }

    @ViewBuilder
    private func review(_ merge: AnnotationMerge) -> some View {
        if let problem = model.problem { ProblemLabel(problem) }
        if let saved = model.savedBefore {
            ProblemLabel(L("Another window changed some texts meanwhile. Saved so far: \(saved). Look at the rest again."))
        }
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            let added = merge.added.count, lost = merge.addedWithoutObject
            counts([(added, lost > 0 ? L("New: \(added), of which without a table or column here: \(lost)") : L("New: \(added)"))])
            missing(merge)
            counts([
                (merge.updated.count, L("Updated: \(merge.updated.count)")),
                (merge.unchanged, L("Already here: \(merge.unchanged)")),
                (merge.conflicts.count, L("In conflict: \(merge.conflicts.count)")),
            ])
            if merge.saves + merge.unchanged + merge.conflicts.count == 0 { Text(L("There is nothing to import.")) }
            if merge.withoutObject == nil {
                EvidenceLabel(mark: .notChecked, text: AnnotationScreenText.noTables).foregroundStyle(.secondary)
            } else if let basis = model.basis {
                AnnotationBasisLine(basis: basis)
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        ForEach(merge.schemas.keys.sorted(), id: \.self) { theirs in
            AnnotationCaption(L("The schema “\(AnnotationScreenText.shown(theirs))” there is taken for “\(merge.schemas[theirs] ?? "")” here."))
        }
        if merge.leftOut.count > 0 { AnnotationCaption(AnnotationScreenText.leftOut(merge.leftOut)) }
        if !merge.conflicts.isEmpty { question }
        if !merge.added.isEmpty { Toggle(L("Show the new texts"), isOn: $showsAdded).font(.callout) }
        texts(of: merge)
    }

    /// Right below the new ones, most of which it is about.
    @ViewBuilder
    private func missing(_ merge: AnnotationMerge) -> some View {
        if let count = merge.withoutObject {
            // Where they are not only the new ones, which say so themselves.
            if count > merge.addedWithoutObject { Text(L("Not found in this database: \(count)")) }
            if count > 0 { AnnotationCaption(L("They are kept all the same. After the import you can choose the table or column they belong to.")) }
        }
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(L("Two people confirmed different texts. Which one stays?")).font(.callout.weight(.semibold))
            HStack {
                Button(L("Keep All Texts Here")) { model.chooseAll(theirs: false) }
                Button(L("Take All Other Texts")) { model.chooseAll(theirs: true) }
            }
            .controlSize(.small)
        }
    }

    /// The conflicts first, which wait for an answer, then what replaces a
    /// text here. There can be thousands, so a card is made when it comes into
    /// view.
    @ViewBuilder
    private func texts(of merge: AnnotationMerge) -> some View {
        let changes = merge.changes
        let count = merge.conflicts.count + changes.count + (showsAdded ? merge.added.count : 0)
        if count > 0 {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    ForEach(merge.conflicts) { conflict in row(conflict) }
                    if !changes.isEmpty { AnnotationCaption(L("These texts take the place of the ones here:")) }
                    ForEach(ListRow.rows(of: "changed", changes.count)) { row in
                        AnnotationTextCard(text: changes[row.place].new) { _ in
                            AnnotationSide(name: L("Now"), text: changes[row.place].old)
                            AnnotationSide(name: L("After the import"), text: changes[row.place].new)
                        }
                    }
                    if showsAdded {
                        if !merge.added.isEmpty { AnnotationCaption(L("These texts are new here:")) }
                        ForEach(ListRow.rows(of: "added", merge.added.count)) { row in
                            AnnotationTextCard(text: merge.added[row.place]) { _ in AnnotationSide(text: merge.added[row.place]) }
                        }
                    }
                }
            }
            .frame(height: min(320, CGFloat(count) * 112))
        }
    }

    private func row(_ conflict: AnnotationMerge.Conflict) -> some View {
        AnnotationTextCard(text: conflict.theirs) { title in
            Picker(title, selection: Binding(
                get: { conflict.takesTheirs }, set: { model.choose(theirs: $0, for: conflict.id) }
            )) {
                if let mine = conflict.mine { AnnotationSide(name: L("Here"), text: mine).tag(false) }
                AnnotationSide(name: model.otherSide, text: conflict.theirs).tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
    }
}

/// What a text is about, above what is said of it.
private struct AnnotationTextCard<Content: View>: View {
    private let title: String
    private let content: Content

    /// - Parameter content: gets the title, for VoiceOver.
    init(text: SchemaAnnotation, @ViewBuilder content: (String) -> Content) {
        title = AnnotationScreenText.place(text.place) + " · " + AnnotationScreenText.field(text.field)
        self.content = content(title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(databaseText: title).font(.caption).foregroundStyle(.secondary)
            content
        }
        .annotationCard()
    }
}

extension View {
    /// With a line around it: in the dark look the fill alone hardly differs
    /// from the sheet.
    fileprivate func annotationCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .bentoCard()
            .overlay(RoundedRectangle(cornerRadius: BerryTheme.Radius.bento).strokeBorder(BerryTheme.hairline))
    }
}

/// A text with who wrote it, and which one of two it is.
private struct AnnotationSide: View {
    var name: String?
    let text: SchemaAnnotation

    var body: some View {
        Text(databaseText: (name.map { $0 + ": " } ?? "") + text.value + "\n" + AnnotationScreenText.byline(text))
            // A person decides about every target of a list.
            .lineLimit(text.field == .refersNotTo ? nil : 6)
            .help(text.value)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Says in what the names were looked up, and marks what was not checked.
private struct AnnotationBasisLine: View {
    let basis: AnnotationBasis

    var body: some View {
        let text = AnnotationScreenText.basis(basis)
        if case .recorded(_, let tables) = basis {
            AnnotationCaption(text)
            if !tables.isEmpty { notChecked(AnnotationScreenText.notCovered(tables)) }
        } else {
            notChecked(text)
        }
    }

    private func notChecked(_ text: String) -> some View {
        EvidenceLabel(mark: .notChecked, text: text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The names that have no table or column in the database.
struct AnnotationPlacingSheet: View {
    let model: AnnotationPlacing
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Text(L("Names without a Place")).font(.headline)
            AnnotationPlacingList(model: model)
            HStack {
                Spacer()
                Button(L("Done"), action: onClose).keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .task { await model.load() }
    }
}

struct AnnotationPlacingList: View {
    let model: AnnotationPlacing

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            if let note = model.note { ProblemLabel(note) }
            switch model.phase {
            case .reading: ProgressView().controlSize(.small).accessibilityLabel(L("Reading…"))
            case .failed(let reason): ProblemLabel(reason)
            case .notChecked:
                EvidenceLabel(mark: .notChecked, text: AnnotationScreenText.noTables)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .shown: shown
            }
        }
    }

    @ViewBuilder
    private var shown: some View {
        let own = model.rows.filter { $0.database == nil }, others = model.rows.filter { $0.database != nil }
        if let basis = model.basis { AnnotationBasisLine(basis: basis) }
        if model.ofLaterKinds > 0 { AnnotationCaption(AnnotationScreenText.ofLaterKinds(model.ofLaterKinds)) }
        if own.isEmpty {
            Text(AnnotationScreenText.allFound(model.basis)).foregroundStyle(.secondary)
        } else {
            AnnotationCaption(L("These texts have no table or column of their own here: it was renamed or removed, or has not been made yet. Nothing is moved unless you choose it."))
        }
        if !model.rows.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    ForEach(own) { AnnotationPlacingRow(model: model, row: $0) }
                    if !others.isEmpty {
                        AnnotationCaption(L("Written for other databases of this connection. They stay there unless you move or delete them."))
                        ForEach(others) { AnnotationPlacingRow(model: model, row: $0) }
                    }
                }
            }
            .frame(height: min(360, CGFloat(model.rows.count) * 120))
        }
    }
}

private struct AnnotationPlacingRow: View {
    let model: AnnotationPlacing
    let row: AnnotationPlacing.Row
    @State private var isChoosing = false
    @State private var isDeleting = false

    /// Enough to know them again.
    private static let listed = 3

    private var name: String { AnnotationScreenText.place(row.place, in: row.database) }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(databaseText: name).font(.callout).fontDesign(.monospaced)
            ForEach(Array(row.texts.prefix(Self.listed).enumerated()), id: \.offset) { _, text in
                // What is no name of the table has to say what it is.
                let kind = text.field.isNameOrDescription ? "" : AnnotationScreenText.field(text.field) + ": "
                Text(databaseText: kind + text.value).font(.caption).lineLimit(2).help(text.value)
            }
            if row.texts.count > Self.listed { AnnotationCaption(L("And \(row.texts.count - Self.listed) more")) }
            if let reason = row.whyProposed { AnnotationCaption(reason) }
            WrappingBar(spacing: BerryTheme.Space.sm, startsAtLeading: true) {
                if let target = row.target {
                    Button { model.move(row) } label: { Text(databaseText: L("Move to “\(AnnotationScreenText.place(target))”")) }
                }
                Button(row.target == nil ? L("Move to…") : L("Choose…")) { isChoosing = true }
                    .accessibilityLabel(L("Choose where “\(name)” belongs"))
                    .popover(isPresented: $isChoosing, arrowEdge: .bottom) {
                        AnnotationTargetList(row: row, work: model.work) { target in
                            model.choose(target, for: row)
                            isChoosing = false
                        }
                    }
                Button(L("Delete…")) { isDeleting = true }.accessibilityLabel(L("Delete the texts of “\(name)”"))
            }
            .controlSize(.small)
            .disabled(model.isWorking)
        }
        .textSelection(.enabled)
        .annotationCard()
        .confirmsDeletingTexts(L("Delete the texts of “\(name)”?"), isPresented: $isDeleting) { model.delete(row) }
    }
}

/// The tables, or the columns of one table, to choose from. A list and not a
/// menu, since there can be thousands.
private struct AnnotationTargetList: View {
    let row: AnnotationPlacing.Row
    let work: AnnotationPlacing.Work
    let onChoose: (SchemaAnnotation.Place) -> Void

    @State private var filter = ""
    @State private var selection: SchemaAnnotation.Place?
    @FocusState private var isListFocused: Bool
    @State private var choices: [SchemaAnnotation.Place]?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            FilterField(prompt: row.place.column == nil ? L("Filter tables") : L("Filter columns"), text: $filter)
                // From the filter the arrows go on in the list.
                .onKeyPress(.downArrow) {
                    selection = selection ?? shown.first
                    isListFocused = true
                    return .handled
                }
                .onSubmit { choose(selection ?? shown.first) }
            if let failure {
                ProblemLabel(failure)
            } else if choices != nil {
                List(shown, id: \.self, selection: $selection) { choice in
                    Text(databaseText: label(choice)).fontDesign(.monospaced).frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { choose(choice) }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { choose(choice) }
                }
                .focused($isListFocused)
                .onKeyPress(.return) {
                    choose(selection)
                    return .handled
                }
                .onChange(of: filter) { if let selection, !shown.contains(selection) { self.selection = nil } }
                .overlay { if shown.isEmpty { Text(L("Nothing found")).foregroundStyle(.secondary) } }
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(L("Reading…"))
            }
        }
        .padding()
        .frame(width: 300, height: 320, alignment: .top)
        .task {
            do {
                choices = try await work.choices(row)
            } catch {
                failure = AnnotationScreenText.failure(error)
            }
        }
    }

    private var shown: [SchemaAnnotation.Place] {
        let choices = choices ?? []
        return filter.isEmpty ? choices : choices.filter { label($0).localizedCaseInsensitiveContains(filter) }
    }

    private func choose(_ choice: SchemaAnnotation.Place?) {
        if let choice { onChoose(choice) }
    }

    private func label(_ choice: SchemaAnnotation.Place) -> String { choice.column ?? choice.object.qualifiedName }
}

struct AnnotationCaption: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(databaseText: text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
