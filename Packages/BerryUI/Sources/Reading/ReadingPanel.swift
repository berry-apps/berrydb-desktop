import BerryCore
import BerryDriverKit
import SwiftUI

/// What a reading will take, how far it is and what it found, the same on
/// every screen. It reads the catalog as it appears, and no row before a click.
public struct ReadingPanel<Result: View>: View {
    @Bindable private var model: ReadingModel
    private let onClose: (() -> Void)?
    private let result: (ReadingResult) -> Result
    @State private var showsLimits = false
    /// Of the panel itself, so that Escape works from the first moment, and
    /// Tab goes on to what can be chosen.
    @FocusState private var hasFocus: Bool
    @AccessibilityFocusState private var isTitleSpoken: Bool

    /// - Parameter onClose: takes the panel off the screen. Without it there
    ///   is no button for that, and the screen calls `ReadingModel.close()`
    ///   when it goes.
    /// - Parameter result: what the screen shows of the numbers, also while
    ///   they grow (`ReadingResult.isOver`).
    public init(
        _ model: ReadingModel, onClose: (() -> Void)? = nil, @ViewBuilder result: @escaping (ReadingResult) -> Result
    ) {
        _model = Bindable(model)
        self.onClose = onClose
        self.result = result
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            title
            if let cost = model.cost { size(cost) }
            if model.isLoading {
                HStack(spacing: BerryTheme.Space.sm) {
                    ProgressView().controlSize(.small)
                    Text(L("Reading the size of the table…")).foregroundStyle(.secondary)
                }
            }
            if let problem = model.problem { ProblemLabel(problem) }
            if model.isRunning { progress }
            if let found = model.result { outcome(found) }
            if model.isChoosing, let cost = model.cost { choice(cost) }
            buttons
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ReadingText.title(model.reading))
        .focusable()
        .focusEffectDisabled()
        .focused($hasFocus)
        // Only while the focus is in here: a shortcut of the window would take
        // the key from the other panes.
        .onExitCommand { if !model.isRunning { onClose?() } }
        .task {
            // Not when a tab with it is shown again.
            if model.cost == nil, model.problem == nil { (hasFocus, isTitleSpoken) = (true, true) }
            model.load()
        }
    }

    private var title: some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            Text(databaseText: ReadingText.title(model.reading))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($isTitleSpoken)
            if model.isProduction { ProductionBadge().accessibilityLabel(L("PRODUCTION")) }
        }
    }

    @ViewBuilder
    private func size(_ cost: ReadingCost) -> some View {
        let evidence = cost.rowEvidence
        if EvidenceText.hasPanel(evidence) {
            EvidenceButton(evidence: evidence, text: ReadingText.size(cost))
        } else {
            EvidenceLabel(mark: evidence.mark, text: ReadingText.size(cost), alignment: .firstTextBaseline)
        }
    }

    // MARK: Before

    @ViewBuilder
    private func choice(_ cost: ReadingCost) -> some View {
        let offers = model.offers, notes = offers.first { $0.way == model.way }?.notes ?? []
        if offers.count == 1 {
            Text(verbatim: ReadingText.label(offers[0]))
        } else if !offers.isEmpty {
            Picker(L("How to read"), selection: $model.way) {
                ForEach(offers, id: \.way) { Text(verbatim: ReadingText.label($0)).tag(Optional($0.way)) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if let way = model.way {
                note(ReadingText.explanation(of: way))
                ForEach(notes, id: \.self) { note(ReadingText.note($0)) }
                extent(of: way)
                if model.work.driver == .sqlite, way == .whole {
                    note(L("In a file that is not in write-ahead mode, a change waits for the statement, and can fail when that takes more than three seconds."))
                }
            } else if !offers.isEmpty {
                note(L("Choose how to read the table."))
            }
            ForEach(ReadingText.notOffered(cost, countsOnly: model.countsOnly, besides: notes), id: \.self) { note($0) }
            if !cost.otherTables.isEmpty {
                let names = cost.otherTables.map { "“\($0.name)”" }.formatted(.list(type: .and))
                note(L("Rows are looked up in \(names) as well."))
            }
            note(ReadingText.connection(rests: model.limits.rests, way: model.way))
            if model.isTransactionOpen {
                note(L("The changes of the open transaction are not seen. If they lock the same rows, the statement waits until the time limit."))
            }
        }
        if let way = model.way, !way.isSample { foldedLimits(of: way) }
    }

    /// Where the reading ends, also when it goes on.
    @ViewBuilder
    private func extent(of way: ReadingWay) -> some View {
        note(ReadingText.limits(model.limits, of: way))
        if way == .parts, model.endsBeforeTheTable {
            note(L("The table seems to have more rows than that. To read all of them, set “Row limit” and “Time limit” to “No limit”."))
        }
    }

    @ViewBuilder
    private func foldedLimits(of way: ReadingWay) -> some View {
        FoldButton(title: L("Limits"), isOpen: $showsLimits)
        if showsLimits { limits(of: way).padding(.leading, BerryTheme.Space.lg) }
    }

    private func note(_ text: String) -> some View {
        Text(databaseText: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func limits(of way: ReadingWay) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if way == .whole {
                time($model.limits.wholeStatement, ReadingChoice.statements)
            } else {
                time($model.limits.run, ReadingChoice.runs)
                Picker(L("Row limit"), selection: $model.limits.mostRows) {
                    if let most = usualLimits.mostRows { Text(verbatim: ReadingText.rows(most)).tag(Optional(most)) }
                    Text(L("No limit")).tag(Int64?.none)
                }
                .fixedSize()
                if !model.isProduction {
                    Toggle(L("Without pauses"), isOn: Binding { !model.limits.rests } set: { model.limits.rests = !$0 })
                        .help(L("Ends sooner, and leaves the server no time for others in between."))
                }
            }
        }
        .font(.caption)
        .controlSize(.small)
    }

    private var usualLimits: ReadingLimits { .usual(for: .parts, driver: model.work.driver, isProduction: model.isProduction) }

    private func time(_ selection: Binding<Duration>, _ choices: [Duration]) -> some View {
        Picker(L("Time limit"), selection: selection) {
            ForEach(choices, id: \.self) { choice in
                Text(verbatim: choice < ReadingChoice.noLimit ? ReadingText.duration(choice) : L("No limit")).tag(choice)
            }
        }
        .fixedSize()
    }

    // MARK: Meanwhile and after

    private var progress: some View {
        let words = if model.isEnding {
            L("Stopping")
        } else if model.result?.isWaiting == true {
            L("Waits for another reading on the same server.")
        } else {
            ReadingText.progress(model.result, percent: model.percent, within: model.limits.run)
        }
        return VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            ProgressView(value: model.percent.map { Double($0) }, total: 100).progressViewStyle(.linear)
            Text(verbatim: words)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        // One element. The model says each tenth.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
    }

    @ViewBuilder
    private func outcome(_ found: ReadingResult) -> some View {
        result(found)
        if !model.isRunning {
            if let end = ReadingText.end(of: found, isPaused: model.isPaused) {
                Text(databaseText: end).fixedSize(horizontal: false, vertical: true)
            }
            if model.isPaused {
                note(ReadingText.progress(found, percent: model.percent))
                if onClose != nil { note(L("Once this is closed, the reading cannot go on from here.")) }
            }
            // That the numbers of a whole table stay goes without saying.
            if model.isKept == false {
                note(L("The numbers are not kept."))
            } else if model.isKept == true, model.isPaused {
                note(L("The numbers are kept."))
            }
            if model.isPaused {
                extent(of: .parts)
                foldedLimits(of: .parts)
            }
        }
        ForEach(found.notes, id: \.self) { note(ReadingText.note($0)) }
    }

    /// The last one stands at the right, or below the others in a narrow pane.
    private var buttons: some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            // The bar puts its first view at the left.
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if model.isRunning {
                if model.way == .parts {
                    // What it has read stays, so there is no second button
                    // that ends it.
                    Button(L("Pause")) { model.pause() }.disabled(!model.canPause)
                } else {
                    Button(L("Stop")) { model.stop() }.disabled(!model.canStop)
                }
            } else {
                if let onClose { Button(model.result == nil ? L("Cancel") : L("Done"), action: onClose) }
                if model.canTryAgain { Button(L("Try Again")) { model.load() }.disabled(!model.mayBegin()) }
                if let open = model.openStatement { Button(L("Open in a Query Tab"), action: open).buttonStyle(.borderedProminent) }
                if model.isChoosing {
                    Button(ReadingText.action(model.reading)) { model.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canStart)
                } else if model.result != nil {
                    Button(ReadingText.again(model.reading)) { model.startOver() }.disabled(!model.mayBegin())
                    if model.isPaused {
                        Button(L("Continue")) { model.goOn() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canGoOn)
                    }
                }
            }
        }
        .controlSize(.small)
    }
}
