import AppKit
import BerryDiagram
import BerryDriverKit
import Observation

/// The tab of a diagram that was opened from one table. It holds what was
/// read for as long as the tab is open and writes nothing to disk.
@MainActor
@Observable
public final class DiagramTabState {
    /// How long before the tab offers to stop.
    static let longPatience = Duration.seconds(1)
    static let messageDuration = Duration.seconds(2)
    /// An error is longer to read and is not expected.
    static let errorDuration = Duration.seconds(6)

    let loader: DiagramLoader
    /// The database that was read. The connection can move to another one
    /// while the tab is open.
    let database: String
    let driver: DriverID

    /// What the canvas shows: the finished diagram, or after a moment the one
    /// table that is known from the start.
    private(set) var drawing: DiagramDrawing?
    /// What `drawing` was made from. Nil until a reading ended.
    private(set) var reading: DiagramReading?
    private(set) var showsProgress = false
    /// Why the diagram could not be read again. The one from before stays.
    private(set) var reloadFailure: String?
    /// The outcome of the last copy or reload, for a moment.
    private(set) var message: String?

    /// What a person scrolled or zoomed to. Nil before that.
    @ObservationIgnored var viewport: DiagramViewport?
    @ObservationIgnored var selection: DiagramTarget?
    /// The tables whose cards a person opened to all of their columns.
    @ObservationIgnored private var expanded: Set<DiagramNodeID> = []
    /// Set to give the keyboard to a canvas that is on the screen already.
    var wantsFocus = false

    /// How long the canvas stays empty before it shows that something is
    /// being read. Most diagrams are there sooner, and a card that comes and
    /// goes before them would only flicker.
    private let patience: Duration
    private let pasteboard: NSPasteboard
    private let picture: @Sendable (DiagramDrawing) -> Picture
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var arranging: Task<Void, Never>?
    /// What was read and is not on the screen yet.
    @ObservationIgnored private var unshown: DiagramReading?
    @ObservationIgnored private var copying: Task<Void, Never>?
    @ObservationIgnored private var announcing: Task<Void, Never>?

    init(
        loader: DiagramLoader, database: String, driver: DriverID, patience: Duration = .milliseconds(300),
        pasteboard: NSPasteboard = .general,
        picture: @escaping @Sendable (DiagramDrawing) -> Picture = { DiagramTabState.picture(of: $0) }
    ) {
        self.loader = loader
        self.database = database
        self.driver = driver
        self.patience = patience
        self.pasteboard = pasteboard
        self.picture = picture
        loader.onEnd = { [weak self] in self?.arrange($0) }
    }

    var table: SchemaObject { loader.table }
    var isReading: Bool { loader.progress != nil }
    private var isComplete: Bool { reading != nil && reading?.interruption == nil }

    /// The table of a card, when its columns were read. A card without them
    /// stands for a table that is not there or that the account cannot read.
    func readTable(_ id: DiagramNodeID) -> SchemaObject? {
        guard let ref = reading?.model.tables.first(where: { $0.id == id && $0.state == .loaded })?.ref else { return nil }
        return SchemaObject(kind: .table, name: ref.name, database: ref.database, catalog: table.catalog)
    }

    // MARK: Reading

    /// Reads the tables, or reads them again. A diagram that is complete stays
    /// on the screen until the next one is.
    func load() {
        guard !isReading else { return }
        message = nil
        loader.start()
        waiting?.cancel()
        waiting = Task {
            await showProgress()
        }
    }

    private func showProgress() async {
        try? await Task.sleep(nanoseconds: patience.nanoseconds)
        guard !Task.isCancelled else { return }
        if drawing == nil {
            let known = loader.placeholder
            let card = await Self.drawing(of: known, expanded: [])
            guard !Task.isCancelled, drawing == nil else { return }
            drawing = card
        }
        try? await Task.sleep(nanoseconds: max(Self.longPatience - patience, .zero).nanoseconds)
        guard !Task.isCancelled else { return }
        showsProgress = true
    }

    /// Lays out what was read and shows it in one step: cards that appear one
    /// after the other would have to move for each other.
    private func arrange(_ reading: DiagramReading) {
        if let interruption = reading.interruption, isComplete {
            endProgress()
            // Whoever stopped it knows, and nothing on the screen changed.
            if case .failed(let reason) = interruption { reloadFailure = reason }
            return
        }
        let earlier = isComplete ? drawing : nil
        unshown = reading
        show(reading, after: earlier) { [self] drawing in
            unshown = nil
            endProgress()
            reloadFailure = nil
            // The cards stand elsewhere than on one that was not complete.
            viewport = earlier.flatMap { earlier in viewport.map { drawing.viewport($0, after: earlier) } }
            // The diagram often looks the same as before.
            if earlier != nil { announce(DiagramText.reloaded(at: reading.readAt), for: Self.messageDuration) }
        }
    }

    /// Opens the card of a table to all of its columns, or folds it.
    func toggleColumns(of table: DiagramNodeID) {
        expanded.formSymmetricDifference([table])
        if let unshown {
            arrange(unshown)
        } else if let reading {
            show(reading, after: drawing, toggled: table)
        }
    }

    private func show(
        _ reading: DiagramReading, after earlier: DiagramDrawing?, toggled: DiagramNodeID? = nil,
        prepare: @escaping (DiagramDrawing) -> Void = { _ in }
    ) {
        arranging?.cancel()
        arranging = Task {
            guard let drawing = await Self.drawing(of: reading, expanded: expanded, after: earlier, toggled: toggled),
                  !Task.isCancelled else { return }
            prepare(drawing)
            self.reading = reading
            self.drawing = drawing
        }
    }

    private func endProgress() {
        waiting?.cancel()
        showsProgress = false
    }

    /// Off the main actor. Nil when the task is cancelled.
    private nonisolated static func drawing(
        of reading: DiagramReading, expanded: Set<DiagramNodeID>, after earlier: DiagramDrawing? = nil, toggled: DiagramNodeID? = nil
    ) async -> DiagramDrawing? {
        try? DiagramDrawing(reading, expanded: expanded, after: earlier, toggled: toggled)
    }

    /// Stops all work of a tab that is closed.
    func cancel() {
        loader.cancel()
        waiting?.cancel()
        arranging?.cancel()
        copying?.cancel()
        announcing?.cancel()
        showsProgress = false
    }

    // MARK: Messages

    private func announce(_ text: String, for duration: Duration) {
        message = text
        if let app = NSApp {
            NSAccessibility.post(element: app, notification: .announcementRequested, userInfo: [
                .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
        announcing?.cancel()
        announcing = Task {
            try? await Task.sleep(nanoseconds: duration.nanoseconds)
            guard !Task.isCancelled else { return }
            message = nil
        }
    }

    // MARK: Copying

    /// In pixels and in shapes; an app that is pasted into takes the one it
    /// prefers. A very large diagram has no pixels.
    typealias Picture = (png: Data?, pdf: Data?)

    nonisolated static func picture(of drawing: DiagramDrawing) -> Picture {
        let picture = DiagramPicture(drawing.scene, painter: DiagramDrawing.painter)
        return (picture.png(), picture.pdf())
    }

    /// False for the card that stands in while the tables are read.
    var canCopy: Bool { reading != nil && drawing != nil }

    /// Puts all of the diagram on the pasteboard.
    func copy(as format: DiagramCopyFormat) {
        guard canCopy, let drawing, let reading else { return }
        copying?.cancel()
        message = nil
        copying = Task {
            if let written = await Self.text(of: reading, expanded: expanded.union([reading.root]), as: format) {
                guard !Task.isCancelled else { return }
                GridCopy.write(written.text, formulaProtected: false, to: pasteboard)
                let missing = DiagramText.notIncluded(written.losses)
                announce(
                    ([DiagramText.copied(tableCount: reading.model.tables.count, as: format)] + missing).joined(separator: " "),
                    for: missing.isEmpty ? Self.messageDuration : Self.errorDuration
                )
                return
            }
            let made = await Self.make(picture, of: drawing)
            guard !Task.isCancelled else { return }
            if made.png != nil || made.pdf != nil { pasteboard.clearContents() }
            if let png = made.png { pasteboard.setData(png, forType: .png) }
            if let pdf = made.pdf { pasteboard.setData(pdf, forType: .pdf) }
            announce(
                DiagramText.copied(tableCount: reading.model.tables.count, hasPNG: made.png != nil, hasPDF: made.pdf != nil),
                for: made.png == nil ? Self.errorDuration : Self.messageDuration
            )
        }
    }

    /// Off the main actor: a large picture takes a while.
    private nonisolated static func make(
        _ picture: @Sendable (DiagramDrawing) -> Picture, of drawing: DiagramDrawing
    ) async -> Picture {
        picture(drawing)
    }

    /// Off the main actor. The text has the columns that the cards show, and
    /// every one of the table the diagram was opened from, whose card stops at
    /// 40. Nil for the picture.
    private nonisolated static func text(
        of reading: DiagramReading, expanded: Set<DiagramNodeID>, as format: DiagramCopyFormat
    ) async -> WrittenDiagram? {
        let (model, omitted) = (reading.model, reading.omittedTableCount)
        return switch format {
        case .picture: nil
        case .mermaid: MermaidWriter.text(of: model, detail: .keys, expanded: expanded, omittedTableCount: omitted)
        case .dbml: DBMLWriter.text(of: model, detail: .keys, expanded: expanded, omittedTableCount: omitted)
        }
    }

    /// What VoiceOver reads for the canvas as a whole.
    var summary: String {
        DiagramText.summary(of: table.name, neighbourCount: reading.map { $0.model.tables.count - 1 + $0.omittedTableCount })
    }
}

/// What Copy offers, in the order of its menu.
enum DiagramCopyFormat: String, CaseIterable {
    case picture, mermaid = "Mermaid", dbml = "DBML"

    var title: String {
        switch self {
        case .picture: L("Copy as Picture")
        case .mermaid: L("Copy as Mermaid")
        case .dbml: L("Copy as DBML")
        }
    }
}
