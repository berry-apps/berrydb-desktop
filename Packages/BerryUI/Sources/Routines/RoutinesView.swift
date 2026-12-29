import BerryDriverKit
import BerryGraph
import SwiftUI

/// Takes from the workspace what the list needs, so that a change there draws
/// this tab anew and not the panes around it.
struct RoutinesScreen: View {
    let workspace: WorkspaceViewModel
    let onClose: () -> Void

    var body: some View {
        RoutinesView(
            model: workspace.routinesModel, key: workspace.routinesKey, schema: workspace.schemaPanel,
            driver: workspace.session?.config.driver, production: workspace.productionRoutinesOffer,
            hasDetails: workspace.canReadRoutineDetails, isReading: !workspace.routineReadings.isEmpty,
            refresh: workspace.routineRefresh, notice: workspace.routineOutcome.flatMap { RoutineWords.notice($0) },
            onRead: { workspace.readRoutines(.asked) }, onStop: { workspace.stopRoutineRefresh() },
            onOpen: { workspace.openRoutine($0) }, onClose: onClose
        )
        // Another window can have read the schema since.
        .task { await workspace.reloadSchemaStatus() }
        .onChange(of: workspace.routinesTable, initial: true) { _, table in
            guard let table else { return }
            workspace.routinesTable = nil
            workspace.routinesModel.show(table: table)
        }
    }
}

/// Functions, procedures and triggers in one list, those that write to most
/// tables first. What was not read of them stands above it.
struct RoutinesView: View {
    @Bindable var model: RoutinesModel
    /// Moves when there is another list to load.
    let key: RoutinesModel.Key
    let schema: StoredSchemaPanel
    let driver: DriverID?
    /// On a production database, which is read only when a person asks.
    var production: ProductionRoutinesOffer?
    /// Whether the server tells more about a single routine.
    var hasDetails = false
    var isReading = false
    /// The reading that a person asked for.
    var refresh: RoutineRefresh?
    /// What the last reading has to tell.
    var notice: String?
    let onRead: () -> Void
    var onStop: () -> Void = {}
    let onOpen: (RoutineID) -> Void
    let onClose: () -> Void

    private struct Loading: Equatable {
        let key: RoutinesModel.Key
        let tries: Int
    }

    @State private var tries = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            bar.padding()
            Divider()
            if let production {
                ProductionRoutinesFrame(offer: production, schema: schema, readAt: model.list?.readAt) { content }
            } else {
                StoredSchemaFrame(panel: schema, isEmpty: isEmpty) {
                    VStack(spacing: 0) {
                        if let refresh, !isEmpty {
                            RoutineProgressNotice(step: refresh.step, stop: onStop)
                        } else if let notice {
                            TabNotice(notice, symbol: "exclamationmark.triangle") { readAgain }
                        }
                        content
                    }
                }
            }
        }
        .task(id: Loading(key: key, tries: tries)) { await model.load(key) }
    }

    private var isEmpty: Bool { if case .notRead = model.state { true } else { false } }

    private var bar: some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            HStack(spacing: BerryTheme.Space.sm) {
                Text(L("Routines")).font(.headline).accessibilityAddTraits(.isHeader)
                if isReading { ProgressView().controlSize(.small).accessibilityLabel(L("Reading…")) }
            }
            .fixedSize()
            Picker(L("Sort By"), selection: $model.order) {
                ForEach(RoutineList.Order.allCases, id: \.self) { Text(RoutinesText.title($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(model.list == nil)
            if production == nil {
                Button(L("Refresh"), systemImage: "arrow.clockwise", action: onRead)
                    .fixedSize()
                    .disabled(isReading || schema.status.situation != .current)
                    .help(L("Read functions, procedures and triggers again"))
            }
            Button(L("Close"), action: onClose).fixedSize()
        }
    }

    private var readAgain: some View { Button(L("Try Again"), action: onRead).disabled(isReading) }

    // MARK: Without a list

    @ViewBuilder private var content: some View {
        switch model.state {
        case .read(let list) where list.count == 0:
            VStack(spacing: 0) {
                RoutineGapLines(gaps: list.listGaps)
                explanation(RoutinesText.none(driver, readAt: list.readAt), symbol: "tray") { EmptyView() }
            }
        case .read(let list):
            VStack(spacing: 0) {
                notices(list)
                RoutineHead(model: model, list: list)
                Divider()
                RoutineRows(model: model, list: list, onOpen: onOpen)
            }
        case .reading:
            LateProgress(text: L("Reading…"))
        case .notRead:
            if let refresh {
                RoutineProgress(step: refresh.step, stop: onStop)
            } else if isReading {
                LateProgress(text: RoutinesText.progress(.listing))
            } else {
                explanation(RoutinesText.notRead(schema.status), symbol: "tray") {
                    if schema.status.situation == .current { Button(L("Read Now"), action: onRead) }
                }
            }
        case .failed:
            explanation(RoutinesText.Empty(title: RoutinesText.storeFailed, detail: ""), symbol: "exclamationmark.triangle") {
                Button(L("Try Again")) { tries += 1 }
            }
        }
    }

    private func explanation(_ words: RoutinesText.Empty, symbol: String, @ViewBuilder buttons: () -> some View) -> some View {
        ContentUnavailableView {
            Label(words.title, systemImage: symbol)
        } description: {
            Text(verbatim: words.detail)
        } actions: {
            buttons()
        }
        .scrollsWhereLow()
    }

    // MARK: Above the list

    @ViewBuilder private func notices(_ list: RoutineList) -> some View {
        if model.texts == .notKept { DeletedTextsNotice(model: model) }
        if model.isReadingRest {
            RoutineProgressNotice(step: model.restStep) { model.stop() }
        } else if hasDetails, !list.withoutDetails.isEmpty, production?.routines.check.isReading != true {
            TabNotice(RoutinesText.rest(list.withoutDetails.count)) {
                Button(L("Read the Rest")) {
                    if let production { production.routines.readRest() } else { Task { await model.readRest() } }
                }
                .disabled(isReading)
            }
        }
        if let words = model.restOutcome.flatMap({ RoutineWords.notice($0) }) {
            TabNotice(words, symbol: "exclamationmark.triangle") { EmptyView() }
        }
        RoutineGapLines(gaps: list.listGaps)
    }
}

/// Why some can be missing from the list, above it at all times.
private struct RoutineGapLines: View {
    let gaps: [RoutineGap]

    var body: some View {
        ForEach(gaps, id: \.self) { TabNotice(RoutineWords.listReason($0), symbol: "eye.slash") { EmptyView() } }
    }
}

/// Texts are not kept: whether something of earlier ones can be left, and a
/// way to remove it.
private struct DeletedTextsNotice: View {
    let model: RoutinesModel

    var body: some View {
        TabNotice(RoutinesText.deleted(model.deleted)) { EmptyView() }
        if model.deleted == .fileTooLarge {
            TabNotice(RoutinesText.rewrite(model.rewrite) ?? RoutinesText.rewritePause, symbol: "doc") {
                Button(L("Rewrite the File Now")) { Task { await model.rewriteFile() } }.disabled(model.rewrite == .running)
            }
        }
    }
}

/// The three numbers, of which each shows its rows, and what narrows the list.
private struct RoutineHead: View {
    @Bindable var model: RoutinesModel
    let list: RoutineList

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            WrappingBar(spacing: BerryTheme.Space.md, startsAtLeading: true) {
                number(RoutinesText.total(list.count), .all)
                if list.building > 0 { number(RoutinesText.building(list.building), .buildsStatements) }
                if list.unread > 0 { number(RoutinesText.unread(list.unread), .textNotRead) }
                Text(L("Last read on \(ReadTime.withDay(list.readAt))."))
                    .foregroundStyle(.secondary).fixedSize()
            }
            .font(.callout)
            if case .using(let table) = model.filter {
                HStack(spacing: BerryTheme.Space.sm) {
                    Label(RoutinesText.filtered(by: table), systemImage: "line.3.horizontal.decrease.circle")
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("Show All")) { model.filter = .all }.controlSize(.small)
                }
                .font(.callout)
                if let missing = model.use?.canBeMissing, missing > 0 {
                    AnnotationCaption(RoutinesText.canBeMissing(missing))
                }
            }
            FilterField(prompt: L("Search names and texts"), text: $model.typed)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    private func number(_ text: String, _ filter: RoutineList.Filter) -> some View {
        Button { model.filter = filter } label: {
            Text(verbatim: text).monospacedDigit().underline(model.filter == filter)
        }
        .buttonStyle(.link)
        .fixedSize()
        .accessibilityAddTraits(model.filter == filter ? .isSelected : [])
    }
}

/// Names first, and below them what the texts have.
private struct RoutineRows: View {
    let model: RoutinesModel
    let list: RoutineList
    let onOpen: (RoutineID) -> Void

    private enum Part: Hashable { case names, texts }

    private struct Selection: Equatable {
        let filter: RoutineList.Filter
        let order: RoutineList.Order
        let typed: String
    }

    @State private var scroller = PageScroller()

    var body: some View {
        let shown = model.shown, hits = model.hits
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if shown.isEmpty, let none { line(none) }
                ForEach(ListRow.rows(of: Part.names, shown.count)) { row in
                    let routine = shown[row.place]
                    RoutineRow(row: routine, through: model.use?.through[routine.id], open: opening(routine.id))
                }
                if !model.needle.isEmpty {
                    textHeader
                    ForEach(ListRow.rows(of: Part.texts, hits.count)) { row in
                        RoutineHitRow(hit: hits[row.place], open: opening(hits[row.place].id))
                    }
                }
            }
            .padding(.vertical, BerryTheme.Space.xs)
        }
        .scrolledByKeys(scroller)
        .onChange(of: Selection(filter: model.filter, order: model.order, typed: model.typed)) {
            scroller.position.scrollTo(edge: .top)
        }
    }

    /// Nil while it is not known yet that there is none.
    private var none: String? {
        guard model.isArranged else { return nil }
        if !model.needle.isEmpty { return RoutinesText.noName(with: model.needle, among: model.passing) }
        return model.use.map { RoutinesText.noneNames(among: $0.searched) }
    }

    @ViewBuilder private var textHeader: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            Text(L("In the text")).font(.headline).accessibilityAddTraits(.isHeader)
            if model.textSearch == .running { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal)
        .padding(.top, BerryTheme.Space.md)
        if let why = RoutinesText.whyNoTexts(model.texts) {
            line(why)
        } else if model.textSearch == .failed {
            line(L("The texts could not be searched."))
        } else if model.textSearch == .done, model.hits.isEmpty {
            line(RoutinesText.noText(with: model.needle, among: model.passingTexts))
        }
    }

    private func line(_ text: String) -> some View {
        Text(databaseText: text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal)
            .padding(.vertical, BerryTheme.Space.xs)
    }

    private func opening(_ id: RoutineID) -> (() -> Void)? {
        RoutinesText.whyNoPage(id) == nil ? { onOpen(id) } : nil
    }
}
