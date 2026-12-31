import AppKit
import BerryDiagram
import BerryGraph
import SwiftUI

/// What the diagram offers for a table and the workspace does.
enum DiagramTableAction { case openData, openDiagram, showDDL }

/// A diagram that can be scrolled and zoomed.
struct DiagramCanvas: NSViewRepresentable {
    let state: DiagramTabState
    let controls: DiagramCanvasControls
    /// Nil while nothing can be read.
    let onReload: (() -> Void)?
    let onAdd: ((DiagramAddition) -> Void)?
    /// Whether the diagram could be kept, which it has to be to be changed.
    let canKeep: Bool
    let onTable: (DiagramTableAction, DiagramNodeID) -> Void
    /// Nil where the app has no way to change a table.
    var schema: DiagramSchemaEditing?

    func makeNSView(context: Context) -> DiagramScrollView {
        let view = DiagramScrollView()
        controls.view = view
        // The view is made when its tab is opened or chosen.
        view.canvas.takeFocus()
        return view
    }

    func updateNSView(_ view: DiagramScrollView, context: Context) {
        let state = state
        view.canvas.onTable = onTable
        view.canvas.onReload = onReload
        view.canvas.onAdd = onAdd
        let isAnyTakenOff = state.reading?.choice.removed.isEmpty == false
        view.canvas.onPutBack = isAnyTakenOff ? onAdd.map { add in { add(.takenOff) } } : nil
        view.canvas.onRemove = state.canChange ? { state.remove($0) } : nil
        view.canvas.onToggleColumns = { state.toggleColumns(of: $0) }
        view.canvas.onSelect = { state.selection = $0 }
        view.canvas.onFind = { state.finder.open() }
        view.canvas.onStep = { [controls] isBack in
            if let item = state.finder.step(isBack: isBack) { controls.show(item, of: state) }
        }
        view.canvas.onShowPath = state.canChange ? { state.finder.choosePathEnd(from: $0) } : nil
        view.canvas.editor = state.canEdit ? state : nil
        view.canvas.schema = schema
        view.canvas.onDragWithoutEditor = canKeep ? { if state.keepingHint == nil { state.keepingHint = true } } : {}
        view.canvas.onDraft = { [controls] in controls.draft = $0 }
        view.canvas.showsLikely = state.showsLikely
        view.canvas.onLikely = state.canChange ? { state.toggleLikely() } : nil
        view.canvas.onHideLikely = state.canChange ? { state.hideLikely($0) } : nil
        view.canvas.decider = state.relationships == nil ? nil : state
        view.canvas.onDecide = state.reading?.decided == nil || state.relationships?.editor.isSaving == true ? nil : { decision, id in
            guard let line = state.reading?.model.guesses.first(where: { $0.id == id }) else { return }
            if decision == .confirm, state.replacesAnother(line) {
                state.wanted = .keys([id])
            } else if let subject = RelationshipSubject(line.constraint) {
                state.decide(decision, on: subject)
            }
        }
        view.canvas.mark(state.finder.marks)
        view.canvas.onNote = { [controls] in controls.note = $0 }
        view.canvas.onCopy = state.canCopy ? { state.copy(as: $0) } : nil
        view.canvas.onExport = state.canExport ? { state.export() } : nil
        view.canvas.onPrint = state.canExport ? { state.print() } : nil
        view.canvas.copyFormats = state.copyFormats
        view.canvas.setAccessibilityLabel(state.summary)
        view.onViewport = { [controls] viewport, zoom in
            state.viewport = viewport
            // Not for each step of a scroll: the buttons are drawn again.
            if controls.zoom != zoom { controls.zoom = zoom }
            controls.updateVisible()
        }
        if let drawing = state.drawing { view.show(drawing, restoring: state.viewport, selecting: state.selection) }
        if let wanted = state.wanted {
            view.go(to: wanted)
            // What is wanted by then can be something else.
            DispatchQueue.main.async { if state.wanted == wanted { state.wanted = nil } }
        }
        if state.wantsFocus {
            view.canvas.takeFocus()
            DispatchQueue.main.async { state.wantsFocus = false }
        }
    }
}

/// Connects the canvas with the buttons and the note that belong to it.
@MainActor
@Observable
final class DiagramCanvasControls {
    fileprivate(set) var zoom: CGFloat = 1
    fileprivate(set) var note: PlacedDiagramNote?
    /// What a person writes in a sheet.
    var draft: DiagramDraft?
    @ObservationIgnored weak var view: DiagramScrollView?
    /// The part of the scene that is shown.
    private(set) var visible = CGRect.zero
    /// Whether a map would cover too much of the canvas.
    private(set) var isSmall = false

    func updateVisible() {
        guard let view else { return }
        let hasNoRoom = view.bounds.width < 500 || view.bounds.height < 280
        if isSmall != hasNoRoom { isSmall = hasNoRoom }
        guard view.contentView.bounds != visible else { return }
        visible = view.contentView.bounds
    }

    /// Selects on the canvas what a line of the list stands for, and brings
    /// it into view. A card that leaves the column out is opened first.
    func show(_ item: DiagramOutlineItem, of state: DiagramTabState) {
        guard let canvas = view?.canvas else { return }
        switch item {
        case .table(let id): canvas.go(to: .table(id))
        case .key(let id, _): canvas.go(to: .keys([id]))
        case .column(let name, let id):
            if canvas.drawing?.scene.lines(of: id).columns.contains(where: { $0.name == name }) == false,
               canvas.drawing?.scene.isExpanded(id) == false {
                state.toggleColumns(of: id, showing: name)
            } else {
                canvas.go(to: .table(id), column: name)
            }
        case .absent: break
        }
    }
}

/// Scrolls and zooms the canvas. Its magnification is the only place that
/// holds the zoom, so clicks, scrolling and drawing cannot disagree about it.
final class DiagramScrollView: NSScrollView {
    let canvas = DiagramCanvasView()
    /// Reports what is shown after each change; nil until a person has
    /// scrolled or zoomed.
    var onViewport: (DiagramViewport?, CGFloat) -> Void = { _, _ in }

    private static let step: CGFloat = 1.25

    private enum Aim: Equatable {
        case opening
        case all
        /// What a person has scrolled or zoomed to.
        case chosen(DiagramViewport)
    }

    /// What to show, also after the window has changed its size.
    private var aim = Aim.opening
    private var drawnZoom: CGFloat = 0
    /// Where the diagram was when the pointer last left what it was over.
    private var pointedOrigin = CGPoint.zero
    private var isPlacing = false
    /// What to go to once the view has a size, without which nothing fits.
    private var wanted: DiagramTarget?
    private let clip = CenteringClipView()

    init() {
        super.init(frame: .zero)
        contentView = clip
        documentView = canvas
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        // A diagram is as much wide as it is tall: two fingers move it in any
        // direction.
        usesPredominantAxisScrolling = false
        allowsMagnification = true
        minMagnification = DiagramViewport.zooms.lowerBound
        maxMagnification = DiagramViewport.zooms.upperBound
        contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        // Also sent for a drag of a scroller.
        center.addObserver(self, selector: #selector(personScrolled), name: NSScrollView.willStartLiveScrollNotification, object: self)
        center.addObserver(self, selector: #selector(personMoved), name: NSScrollView.willStartLiveMagnifyNotification, object: self)
        updateBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Shows `drawing` unless it is on the canvas already. `viewport` is what
    /// a person looked at when the tab was last open, and `selection` what was
    /// selected then.
    func show(_ drawing: DiagramDrawing, restoring viewport: DiagramViewport?, selecting selection: DiagramTarget? = nil) {
        guard canvas.drawing?.id != drawing.id else { return }
        let isReturning = canvas.drawing == nil && viewport != nil
        let focus = canvas.drawing == nil ? nil : drawing.focus
        let kept = canvas.drawing.flatMap { $0.board != nil && drawing.board != nil ? drawing.viewport(self.viewport, after: $0) : nil }
            ?? drawing.anchor.flatMap { self.viewport(keeping: $0, on: drawing) }
        let selection = canvas.aids.selected ?? selection
        canvas.drawing = drawing
        canvas.point(at: nil)
        canvas.select(selection.flatMap { drawing.contains($0) ? $0 : nil })
        if let kept {
            aim = .chosen(kept)
        } else if let viewport {
            aim = .chosen(viewport)
        } else if case .chosen = aim {
            aim = .opening
        }
        clip.isCentering = kept == nil && !isReturning
        takeAim()
        if let focus, drawing.contains(focus) { canvas.go(to: focus, column: drawing.focusedColumn) }
        if !isReturning, !drawing.isReloaded { fadeIn() }
    }

    private func fadeIn() {
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        canvas.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            canvas.animator().alphaValue = 1
        }
    }

    // MARK: Place

    override func setFrameSize(_ newSize: NSSize) {
        // The scroll view moves the canvas while it changes its own size.
        isPlacing = true
        super.setFrameSize(newSize)
        isPlacing = false
        takeAim()
        if let wanted { go(to: wanted) }
    }

    func go(to target: DiagramTarget) {
        wanted = bounds.width > 0 && bounds.height > 0 ? nil : target
        if wanted == nil { canvas.go(to: target) }
    }

    private func takeAim() {
        guard let drawing = canvas.drawing, bounds.width > 0, bounds.height > 0 else { return }
        switch aim {
        case .opening: place(.opening(drawing, in: bounds.size))
        case .all: place(.overview(of: drawing.scene.size, in: bounds.size))
        case .chosen(let viewport): place(viewport)
        }
    }

    private var viewport: DiagramViewport {
        let visible = contentView.bounds
        return DiagramViewport(zoom: magnification, center: CGPoint(x: visible.midX, y: visible.midY))
    }

    /// What to show of `next`, for which the card of `table` was opened,
    /// folded or given more tables beside it: its name stays where it is on
    /// the screen, or the line that was clicked when only the end of a long
    /// card is shown.
    private func viewport(keeping table: DiagramNodeID, on next: DiagramDrawing) -> DiagramViewport? {
        guard let old = canvas.drawing?.frame(of: table), let new = next.frame(of: table) else { return nil }
        var result = viewport
        result.center.x += new.minX - old.minX
        result.center.y += old.minY >= contentView.bounds.minY ? new.minY - old.minY : new.maxY - old.maxY
        return result
    }

    /// Scrolls no farther than it takes to show the area, or its beginning
    /// when it is larger than the window.
    func reveal(_ area: CGRect) {
        let visible = contentView.bounds
        let wanted = area.insetBy(dx: -DiagramPicture.margin, dy: -DiagramPicture.margin)
        guard !visible.contains(wanted) else { return }
        personMoved()
        scroll(to: CGPoint(
            x: max(min(visible.minX, wanted.minX), min(wanted.maxX - visible.width, wanted.minX)),
            y: max(min(visible.minY, wanted.minY), min(wanted.maxY - visible.height, wanted.minY))
        ))
    }

    /// Shows all of an area, from farther away when it is larger than the
    /// window, but not from where a column has no name.
    func revealAll(_ area: CGRect) {
        let visible = contentView.bounds
        let wanted = area.insetBy(dx: -DiagramPicture.margin, dy: -DiagramPicture.margin)
        let share = min(visible.width / max(wanted.width, 1), visible.height / max(wanted.height, 1))
        if share < 1 { zoom(to: max(magnification * share, DiagramScene.namesOnlyZoom), around: CGPoint(x: area.midX, y: area.midY)) }
        reveal(area)
    }

    /// Puts a point of the scene into the middle, as far as the canvas goes.
    func center(on point: CGPoint) {
        let size = contentView.bounds.size
        personMoved()
        scroll(to: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2))
    }

    /// Zooms and scrolls in one step, so that nothing is drawn in between.
    private func place(_ viewport: DiagramViewport) {
        isPlacing = true
        canvas.updateFrame(zoom: viewport.zoom)
        magnification = viewport.zoom
        let visible = contentView.bounds.size
        scroll(to: CGPoint(x: viewport.center.x - visible.width / 2, y: viewport.center.y - visible.height / 2))
        isPlacing = false
        boundsChanged()
    }

    private func scroll(to origin: CGPoint) {
        let bounds = contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size))
        contentView.scroll(to: bounds.origin)
        reflectScrolledClipView(contentView)
    }

    @objc private func personMoved() { aim = .chosen(viewport) }

    /// A trackpad starts a scroll also where there is nothing to scroll to.
    @objc private func personScrolled() {
        if canScroll { personMoved() }
    }

    @objc private func boundsChanged() {
        guard !isPlacing, canvas.drawing != nil else { return }
        let origin = contentView.bounds.origin
        // Something else is under the pointer now, unless a pass of the
        // layout has only put the diagram on whole pixels.
        if magnification != drawnZoom || hypot(origin.x - pointedOrigin.x, origin.y - pointedOrigin.y) * magnification >= 1 {
            pointedOrigin = origin
            canvas.point(at: nil)
        }
        if magnification != drawnZoom {
            drawnZoom = magnification
            canvas.updateFrame(zoom: magnification)
            // Which text is drawn depends on the zoom.
            canvas.needsDisplay = true
        }
        var chosen: DiagramViewport?
        if case .chosen = aim {
            chosen = viewport
            aim = .chosen(viewport)
        }
        let zoom = magnification
        // Not at once: this can run while SwiftUI updates its views.
        DispatchQueue.main.async { [weak self] in self?.onViewport(chosen, zoom) }
    }

    // MARK: Zoom

    func zoomIn() { zoom(to: magnification * Self.step) }
    func zoomOut() { zoom(to: magnification / Self.step) }
    func zoomToActualSize() { zoom(to: 1) }

    func zoomToFit() {
        aim = .all
        clip.isCentering = true
        takeAim()
    }

    /// - Parameter point: a point of the scene that stays where it is. Nil for
    ///   the middle of the window.
    func zoom(to zoom: CGFloat, around point: CGPoint? = nil) {
        guard canvas.drawing != nil else { return }
        personMoved()
        let limits = DiagramViewport.zooms
        let visible = contentView.bounds
        setMagnification(
            min(max(zoom, limits.lowerBound), limits.upperBound), centeredAt: point ?? CGPoint(x: visible.midX, y: visible.midY)
        )
        boundsChanged()
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else {
            super.scrollWheel(with: event)
            // A wheel does not start a live scroll.
            if event.phase == [], event.momentumPhase == [] { personScrolled() }
            return
        }
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)
        guard delta != 0 else { return }
        zoom(to: magnification * exp(delta), around: canvas.convert(event.locationInWindow, from: nil))
    }

    private var canScroll: Bool {
        // A diagram that just fits can come out larger by a rounding error.
        let visible = contentView.bounds.insetBy(dx: -0.5, dy: -0.5).size
        return canvas.frame.width > visible.width || canvas.frame.height > visible.height
    }

    /// A double tap with two fingers: the real size at that place, and from
    /// there all of the diagram.
    override func smartMagnify(with event: NSEvent) {
        if magnification < 1 {
            zoom(to: 1, around: canvas.convert(event.locationInWindow, from: nil))
        } else {
            zoomToFit()
        }
    }

    /// Moves the diagram by a distance on the screen.
    func pan(by distance: CGVector) {
        guard canScroll else { return }
        personMoved()
        let origin = contentView.bounds.origin
        scroll(to: CGPoint(x: origin.x - distance.dx / magnification, y: origin.y - distance.dy / magnification))
    }

    // MARK: Colours

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
        canvas.needsDisplay = true
    }

    private func updateBackground() { backgroundColor = canvas.palette.canvas.nsColor }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The window can differ from the app, whose appearance a view has
        // before it is in one.
        updateBackground()
        let center = NSWorkspace.shared.notificationCenter
        center.removeObserver(self)
        if window != nil {
            center.addObserver(
                self, selector: #selector(contrastChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
            )
        }
    }

    @objc private func contrastChanged() { canvas.needsDisplay = true }
}

/// Keeps a diagram that is smaller than the window in its middle, or where it
/// is as long as all of it can be seen there.
private final class CenteringClipView: NSClipView {
    var isCentering = true

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var result = super.constrainBoundsRect(proposed)
        guard let document = documentView?.frame else { return result }
        if result.width >= document.width {
            result.origin.x = isCentering ? document.midX - result.width / 2 : min(max(proposed.minX, document.maxX - result.width), document.minX)
        }
        if result.height >= document.height {
            result.origin.y = isCentering ? document.midY - result.height / 2 : min(max(proposed.minY, document.maxY - result.height), document.minY)
        }
        return result
    }
}

/// Draws the diagram. Its coordinates are those of the scene; the margin
/// around it has negative ones, so a change of the margin moves nothing.
final class DiagramCanvasView: NSView, NSUserInterfaceValidations {
    fileprivate(set) var drawing: DiagramDrawing? {
        didSet {
            needsDisplay = true
            guard elements != nil else { return }
            elements = nil
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }
    var onTable: (DiagramTableAction, DiagramNodeID) -> Void = { _, _ in }
    /// Nil while there is no finished diagram to copy.
    var onCopy: ((DiagramCopyFormat) -> Void)?
    var onExport: (() -> Void)?
    var onPrint: (() -> Void)?
    var copyFormats = DiagramCopyFormat.allCases
    var onReload: (() -> Void)?
    /// Nil while nothing can be read.
    var onAdd: ((DiagramAddition) -> Void)?
    /// Nil while nothing is taken off.
    var onPutBack: (() -> Void)?
    /// Nil while the diagram is not complete.
    var onRemove: ((DiagramNodeID) -> Void)?
    var onToggleColumns: (DiagramNodeID) -> Void = { _ in }
    var onSelect: (DiagramTarget?) -> Void = { _ in }
    var onFind: () -> Void = {}
    /// Goes to the next match of the search, or the one before.
    var onStep: (_ isBack: Bool) -> Void = { _ in }
    /// Nil while no path can be looked for.
    var onShowPath: ((DiagramNodeID) -> Void)?
    var showsLikely = false
    var onLikely: (() -> Void)?
    var onHideLikely: (([String]) -> Void)?
    /// Set where a panel opens for a selected line that no foreign key
    /// declares, and where a decision about it can be undone.
    var decider: DiagramTabState?
    /// Says what the line of this id is. Nil where that cannot be kept.
    var onDecide: ((RelationshipDecisions.Decision, String) -> Void)?
    var onNote: (PlacedDiagramNote?) -> Void = { _ in }
    /// Set while the tables can be moved.
    var editor: DiagramTabState?
    /// What can be planned for the tables. Nil where nothing can.
    var schema: DiagramSchemaEditing?
    /// The foreign key that is being drawn from a column to another.
    var keyDrag: DiagramKeyDrag?
    /// A person tried to move a table where none can be moved.
    var onDragWithoutEditor: () -> Void = {}
    var onDraft: (DiagramDraft) -> Void = { _ in }
    var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// What is moved by the drag that is under way, and how far.
    private(set) var grabbed: Set<DiagramTarget> = []
    private(set) var moved = CGVector.zero
    private var grabPlace = CGPoint.zero
    /// Where the menu was opened, in the scene.
    private(set) var menuPoint = CGPoint.zero

    /// What the pointer is over and what is selected.
    private(set) var aids = DiagramAids()
    /// The way the arrow keys came to the selected key.
    private var trail: DiagramTrail?
    /// Made when VoiceOver asks for them.
    private var elements: [DiagramElement]?
    private var hasNote = false
    private var resting: Task<Void, Never>?

    private var wantsFocus = false
    /// Where the button was pressed, or the pointer was at the last event of a
    /// drag, in the window.
    private var dragged: CGPoint?
    private var isDragging = false
    /// Whether the first click of two opened or folded a card. The second one
    /// is then over something else.
    private var hasToggled = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    init() {
        super.init(frame: .zero)
        focusRingType = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        // It follows what is shown of the canvas.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var palette: DiagramPalette {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let palette = isDark ? DiagramPalette.dark : .light
        return NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? palette.withIncreasedContrast : palette
    }

    fileprivate func updateFrame(zoom: CGFloat) {
        guard let size = drawing?.scene.size else { return }
        let margin = DiagramViewport.margin(at: zoom)
        let area = CGRect(origin: .zero, size: size).insetBy(dx: -margin, dy: -margin)
        guard frame != area else { return }
        frame = area
        bounds = area
    }

    private var scrollView: DiagramScrollView? { enclosingScrollView as? DiagramScrollView }

    override func draw(_ dirtyRect: NSRect) {
        guard let drawing, let context = NSGraphicsContext.current?.cgContext else { return }
        DiagramDrawing.painter.draw(drawing.scene, in: context, palette: palette, zoom: zoom, aids: aids)
        drawMoved(in: context)
        drawKeyDrag(in: context)
    }

    var zoom: CGFloat { scrollView?.magnification ?? 1 }

    // MARK: Focus and keys

    override var acceptsFirstResponder: Bool { true }

    /// Takes the keyboard as soon as there is a window, so that ⌘C copies
    /// without a click first.
    func takeFocus() {
        wantsFocus = true
        focusWhenShown()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusWhenShown()
    }

    /// Tab shows where it has come to. Opening a diagram selects nothing, so
    /// that the first look is at all of it.
    override func becomeFirstResponder() -> Bool {
        if aids.selected == nil, let window, window.keyViewSelectionDirection != .directSelection { walk(.down) }
        return super.becomeFirstResponder()
    }

    private func focusWhenShown() {
        guard window != nil, wantsFocus else { return }
        // After the click or the key that opened the tab has been handled:
        // the control it went to would take the keyboard back.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window, wantsFocus else { return }
            wantsFocus = false
            window.makeFirstResponder(self)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if window?.firstResponder === self, let steps, event.charactersIgnoringModifiers?.lowercased() == "z", modifiers.subtracting(.shift) == .command {
            if modifiers.contains(.shift) { steps.redo() } else { steps.undo() }
            return true
        }
        guard window?.firstResponder === self, let scrollView, let command = Self.zoomCommand(of: event) else {
            return super.performKeyEquivalent(with: event)
        }
        switch command {
        case .zoomIn: scrollView.zoomIn()
        case .zoomOut: scrollView.zoomOut()
        case .actualSize: scrollView.zoomToActualSize()
        case .fit: scrollView.zoomToFit()
        }
        return true
    }

    enum ZoomCommand { case zoomIn, zoomOut, actualSize, fit }

    static func zoomCommand(of event: NSEvent) -> ZoomCommand? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers == .command || modifiers == [.command, .shift] else { return nil }
        switch event.charactersIgnoringModifiers {
        // The plus of many keyboards is the equals sign with Shift.
        case "+", "=": return .zoomIn
        case "-" where modifiers == .command: return .zoomOut
        case "0" where modifiers == .command: return .actualSize
        case "9" where modifiers == .command: return .fit
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if let step = DiagramStep(event) { return walk(step) }
        if editor != nil, let distance = CGVector(moving: event) { return nudge(by: distance) }
        let isPlain = event.modifierFlags.isDisjoint(with: [.command, .shift, .option, .control])
        // Space moves the canvas together with the mouse in drawing programs.
        // A drag does so here with and without it, so it only must not beep,
        // and chooses a table together with others where they can be moved.
        switch event.charactersIgnoringModifiers {
        case " ": if case .table(let id)? = aids.selected { toggleChosen(id) }
        case "\u{1B}" where aids.selected != nil || !aids.chosen.isEmpty:
            choose([])
            select(nil)
        case "\r" where isPlain, "\u{3}" where isPlain:
            switch aids.selected {
            case .table(let id)?: if isRead(id) || isGroup(id) { onTable(firstAction(for: id), id) }
            case .keys(let ids)?: addParents(of: ids)
            case .note?, .area?: aids.selected.map(write)
            case nil: break
            }
        case "\u{7F}" where isPlain, "\u{F728}" where isPlain:
            switch aids.selected {
            case .table(let id)? where id != drawing?.root: onRemove?(id)
            case .note?, .area?: aids.selected.map { editor?.delete($0) }
            default: super.keyDown(with: event)
            }
        // Not to the next table: out of a large diagram it would take as many
        // presses as there are tables.
        case "\t" where !event.modifierFlags.contains(.control): window?.selectKeyView(following: self)
        case "\u{19}" where !event.modifierFlags.contains(.control): window?.selectKeyView(preceding: self)
        default: super.keyDown(with: event)
        }
    }

    private func walk(_ step: DiagramStep) {
        guard let next = drawing?.target(step, from: aids.selected, on: trail) else { return }
        go(to: next.target, on: next.trail)
    }

    private func isRead(_ table: DiagramNodeID) -> Bool { drawing?.model.tables.first { $0.id == table }?.state == .loaded }

    private func isGroup(_ table: DiagramNodeID) -> Bool { drawing?.model.tables.first { $0.id == table }?.state == .group }

    /// What Return and a double click do.
    private func firstAction(for table: DiagramNodeID) -> DiagramTableAction { isGroup(table) ? .openDiagram : .openData }

    /// What adds the tables that keys refer to and that are not here, with
    /// their names. Nil when all are here.
    func missingParents(of keys: [String]) -> (names: String, addition: DiagramAddition)? {
        guard let model = drawing?.model, let table = model.lines.first(where: { keys.contains($0.id) })?.child else { return nil }
        let parents = model.absentParents(of: model.lines.lazy.filter { keys.contains($0.id) })
        guard !parents.isEmpty else { return nil }
        return (parents.map { DiagramText.name(of: $0, in: model) }.joined(separator: ", "), .tables(parents, nextTo: table))
    }

    func addParents(of keys: [String]) { missingParents(of: keys).map { onAdd?($0.addition) } }

    @objc func copy(_ sender: Any?) { onCopy?(.picture) }
    @objc func undo(_ sender: Any?) { steps?.undo() }
    @objc func redo(_ sender: Any?) { steps?.redo() }

    /// Nil where nothing can be undone at any time.
    private var steps: DiagramUndo? {
        schema?.steps ?? (editor ?? decider).map { DiagramUndo(state: $0, edits: nil) }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): onCopy != nil
        case #selector(undo(_:)): steps?.canUndo == true
        case #selector(redo(_:)): steps?.canRedo == true
        default: false
        }
    }

    // MARK: Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        say(nil)
        let place = convert(event.locationInWindow, from: nil)
        menuPoint = place
        return isOmittedCard(at: place) ? moreTables : menu(for: drawing?.target(at: place, zoom: zoom))
    }

    /// Whether the card that counts the tables left out is there.
    private func isOmittedCard(at place: CGPoint) -> Bool {
        drawing?.frame(of: DiagramDrawing.omittedCard)?.contains(place) == true
    }

    /// Each table left out, by name. Typing goes to one, as in every menu.
    private var moreTables: NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let drawing, let root = drawing.root else { return menu }
        for table in drawing.omittedTables {
            menu.addItem(ActionMenuItem(DiagramText.name(of: table, in: drawing.model), key: "", isEnabled: onAdd != nil) { [onAdd] in
                onAdd?(.tables([table], nextTo: root))
            })
        }
        return menu
    }

    /// Also for the keyboard and VoiceOver: below the name of the selected
    /// table, or where the selected line starts.
    override func showContextMenuForSelection(_ sender: Any?) {
        menuPoint = menuPlace
        menu(for: aids.selected).popUp(positioning: nil, at: menuPlace, in: self)
    }

    var menuPlace: CGPoint {
        let shown = visibleRect.intersection(bounds)
        let place: CGPoint? = switch aids.selected {
        case .table(let id): drawing?.frame(of: id).map { CGPoint(x: $0.minX + 12, y: $0.minY + 28) }
        case .keys(let ids): ids.first.flatMap { drawing?.scene.place(ofKey: $0)?.start }
        case .note(let id): drawing?.scene.frame(ofNote: id)?.origin
        case .area(let id): drawing?.scene.frame(ofArea: id)?.origin
        case nil: nil
        }
        guard let place else { return CGPoint(x: shown.midX, y: shown.midY) }
        return CGPoint(x: min(max(place.x, shown.minX), shown.maxX), y: min(max(place.y, shown.minY), shown.maxY))
    }

    func menu(for target: DiagramTarget?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, key: String = "", isEnabled: Bool = true, _ action: @escaping () -> Void) {
            menu.addItem(ActionMenuItem(title, key: key, isEnabled: isEnabled, action))
        }
        func addPutBack() {
            if let onPutBack { add(L("Put Back Tables Taken Off"), onPutBack) }
        }
        switch target {
        case .table(let id) where isGroup(id):
            add(L("Open Group")) { [onTable] in onTable(.openDiagram, id) }
        case .table(let id):
            let table = drawing?.model.tables.first { $0.id == id }
            // A table that is only planned has no rows and no definition.
            let isPlanned = DiagramPlan.isNew(id)
            let isRead = !isPlanned && self.isRead(id)
            add(L("Open Data"), isEnabled: isRead) { [onTable] in onTable(.openData, id) }
            if id != drawing?.root { add(L("Open Diagram"), isEnabled: isRead) { [onTable] in onTable(.openDiagram, id) } }
            if let isExpanded = drawing?.scene.isExpanded(id) {
                add(isExpanded ? L("Show Fewer Columns") : L("Show All Columns")) { [onToggleColumns] in onToggleColumns(id) }
            }
            menu.addItem(.separator())
            let parents = missingParents(of: (drawing?.model.lines ?? []).filter { $0.child == id }.map(\.id))
            add(L("Add Tables It Refers To"), isEnabled: onAdd != nil && parents != nil) { [onAdd] in parents.map { onAdd?($0.addition) } }
            add(L("Add Tables That Refer to It"), isEnabled: onAdd != nil && isRead) { [onAdd] in onAdd?(.children(of: id)) }
            if id != drawing?.root {
                add(L("Remove from Diagram"), key: "\u{8}", isEnabled: onRemove != nil && !isPlanned) { [onRemove] in onRemove?(id) }
                menu.items.last?.keyEquivalentModifierMask = []
            } else if let count = drawing?.omittedTables.count, count > 0 {
                add(DiagramText.moreTables(count)) {}
                menu.items.last?.submenu = moreTables
            }
            addPutBack()
            add(L("Show Path To…"), isEnabled: onShowPath != nil) { [onShowPath] in onShowPath?(id) }
            menu.addItem(.separator())
            addSchemaItems(to: menu, for: target)
            addKeptItems(to: menu, for: target)
            add(L("Copy Name")) { GridCopy.write(table?.ref.name ?? "", formulaProtected: false) }
            add(L("Show DDL"), isEnabled: isRead) { [onTable] in onTable(.showDDL, id) }
        case .keys(let ids):
            guard let drawing else { break }
            let keys = drawing.model.lines.filter { ids.contains($0.id) }
            var known: Set<DiagramNodeID> = []
            for id in keys.map(\.child) + keys.map(\.parent) where known.insert(id).inserted {
                guard let table = drawing.model.tables.first(where: { $0.id == id }) else { continue }
                add(L("Go to \(DiagramText.name(of: table.ref, in: drawing.model))")) { [weak self] in self?.focus(on: .table(id)) }
            }
            if let parents = missingParents(of: ids) {
                add(L("Add \(parents.names)"), isEnabled: onAdd != nil) { [onAdd] in onAdd?(parents.addition) }
            }
            if keys.count == 1, let line = keys.first, line.isLikely, let onDecide {
                let decisions: [RelationshipDecisions.Decision] = line.isConfirmed ? [.takeBack] : [.confirm, .reject]
                for decision in decisions {
                    // The panel opens first and names what goes.
                    let asks = decision == .confirm && decider?.replacesAnother(line) == true
                    add(RelationshipText.title(decision) + (asks ? "…" : "")) { onDecide(decision, line.id) }
                }
            }
            // One that a person confirmed is always shown.
            let guesses = keys.filter { $0.isLikely && !$0.isConfirmed }
            if !guesses.isEmpty {
                add(L("Hide on This Diagram"), isEnabled: onHideLikely != nil) { [onHideLikely] in onHideLikely?(guesses.map(\.id)) }
            }
            addSchemaItems(to: menu, for: target)
        case .note, .area: addKeptItems(to: menu, for: target)
        case nil:
            addSchemaItems(to: menu, for: nil)
            addKeptItems(to: menu, for: nil)
            for format in copyFormats {
                add(format.title, key: format == .picture ? "c" : "", isEnabled: onCopy != nil) { [onCopy] in onCopy?(format) }
            }
            add(L("Export…"), isEnabled: onExport != nil) { [onExport] in onExport?() }
            add(L("Print…"), isEnabled: onPrint != nil) { [onPrint] in onPrint?() }
            menu.addItem(.separator())
            add(L("Zoom to Fit"), key: "9", isEnabled: drawing != nil) { [weak self] in self?.scrollView?.zoomToFit() }
            add(L("Show Likely Relationships"), isEnabled: onLikely != nil) { [onLikely] in onLikely?() }
            menu.items.last?.state = showsLikely ? .on : .off
            add(L("Reload"), key: "r", isEnabled: onReload != nil) { [onReload] in onReload?() }
            addPutBack()
        }
        return menu
    }

    // MARK: Pointing and selecting

    override func mouseMoved(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) {
        point(at: nil)
        NSCursor.arrow.set()
    }

    /// Lights what is under the pointer, and says what it means once the
    /// pointer rests there: on its way across the diagram it passes many
    /// lines.
    /// - Parameter place: a point of the scene. Nil when the pointer is gone.
    func point(at place: CGPoint?) {
        guard let drawing else { return }
        let target = place.flatMap { drawing.scene.detailedTarget(at: $0, zoom: zoom) }
        if place != nil {
            let isButton = place.map { place in
                drawing.scene.columnsToggle(at: place, zoom: zoom) != nil || drawing.scene.link(at: place, zoom: zoom) != nil
                    || onAdd != nil && (drawing.scene.openEnd(at: place, zoom: zoom) != nil || isOmittedCard(at: place))
            } ?? false
            let startsKey = !isButton && (place.map { keyStart(at: $0) != nil } ?? false)
            (startsKey ? NSCursor.crosshair : isButton ? .pointingHand : .arrow).set()
        }
        if target != aids.pointed || place == nil { say(nil) }
        guard target != aids.pointed else { return }
        change { $0.pointed = target }
        guard let target, let place else { return }
        resting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Duration.milliseconds(300).nanoseconds)
            if !Task.isCancelled { self?.say(target, at: place) }
        }
    }

    private func say(_ target: DiagramTarget?, at place: CGPoint = .zero) {
        resting?.cancel()
        let note = target.flatMap { target in
            drawing.flatMap { DiagramText.note(for: target, in: $0.model, zoom: zoom, hasPlus: onAdd != nil && $0.scene.isOpen(target, zoom: zoom)) }
        }
        guard note != nil || hasNote else { return }
        hasNote = note != nil
        // With the rows at both ends of a line, which are higher than it is.
        let ids: [String] = if case .keys(let ids)? = target { ids } else { [] }
        let places = ids.compactMap { drawing?.scene.place(ofKey: $0) }
        let line = places.map(\.area).reduce(CGRect(origin: place, size: .zero)) { $0.union($1) }.insetBy(dx: 0, dy: -14)
        let placed = note.map {
            PlacedDiagramNote(
                text: $0, place: convert(place, to: scrollView), line: convert(line, to: scrollView),
                rows: places.flatMap(\.rows).map { convert($0, to: scrollView) }
            )
        }
        // Not at once: this can run while SwiftUI updates its views. It holds
        // on to a canvas that goes, whose note has to go too.
        DispatchQueue.main.async { self.onNote(placed) }
    }

    /// Selects a table or keys, and makes the rest of the diagram fainter.
    func select(_ target: DiagramTarget?) {
        say(nil)
        guard target != aids.selected else { return }
        trail = nil
        change { $0.selected = target }
        onSelect(target)
    }

    /// Whether a panel says what the note would, and more.
    private func opensPanel(_ target: DiagramTarget?) -> Bool {
        guard decider != nil, case .keys(let ids)? = target, ids.count == 1 else { return false }
        return drawing?.model.guesses.contains { $0.id == ids[0] } == true
    }

    /// Goes to it with the keyboard, which another view can have when the
    /// command comes from VoiceOver or a menu.
    func focus(on target: DiagramTarget) {
        window?.makeFirstResponder(self)
        go(to: target)
    }

    /// Chooses tables, to do something with all of them.
    func choose(_ tables: Set<DiagramNodeID>) {
        guard aids.chosen != tables else { return }
        aids.chosen = tables
        needsDisplay = true
    }

    /// Marks what a search found.
    func mark(_ found: [DiagramNodeID: Set<String>]) {
        guard aids.found != found else { return }
        aids.found = found
        needsDisplay = true
    }

    /// Selects it, scrolls there, and says what a line means.
    /// - Parameter column: of a table, the one to show, close enough to read.
    func go(to target: DiagramTarget, column: String? = nil, on trail: DiagramTrail? = nil) {
        select(target)
        self.trail = trail
        switch target {
        case .table(let id):
            if let frame = drawing?.frame(of: id) { scrollView?.reveal(frame) }
            guard let column, let row = drawing?.scene.lines(of: id).columns.first(where: { $0.name == column })?.area else { break }
            if zoom < DiagramScene.everythingZoom {
                scrollView?.zoom(to: DiagramScene.everythingZoom, around: CGPoint(x: row.midX, y: row.midY))
            }
            scrollView?.reveal(row)
        case .note, .area:
            if let frame = frames(of: [target]).last { scrollView?.reveal(frame) }
        case .keys(let ids) where ids.count > 1:
            guard let area = drawing?.scene.area(of: target), !area.isNull else { break }
            scrollView?.revealAll(area)
        case .keys(let ids):
            guard let place = ids.first.flatMap({ drawing?.scene.place(ofKey: $0) }) else { break }
            scrollView?.reveal(place.area)
            // Of a line longer than the window, the end with the child.
            scrollView?.reveal(CGRect(origin: place.start, size: .zero))
            if !opensPanel(target) { say(target, at: place.start) }
        }
        // The list beside the canvas keeps the keyboard, and VoiceOver in it.
        guard window?.firstResponder === self else { return }
        NSAccessibility.post(element: elements?.first { $0.target == target } ?? self, notification: .focusedUIElementChanged)
    }

    // MARK: Accessibility

    private var madeElements: [DiagramElement] {
        if elements == nil { elements = drawing?.elements(in: self) }
        return elements ?? []
    }

    // The types are written out: `Any`, which the methods return, is not
    // Sendable and cannot leave the closure.
    nonisolated override func accessibilityChildren() -> [Any]? {
        let made: [DiagramElement] = MainActor.assumeIsolated { madeElements }
        return made
    }

    nonisolated override var accessibilityFocusedUIElement: Any? {
        let selected: DiagramElement? = MainActor.assumeIsolated {
            aids.selected.flatMap { selected in madeElements.first { $0.target == selected } }
        }
        if let selected { return selected }
        return self
    }

    func frameOnScreen(of area: CGRect) -> CGRect { window?.convertToScreen(convert(area, to: nil)) ?? .zero }

    private func change(_ body: (inout DiagramAids) -> Void) {
        let before = aids
        body(&aids)
        if before.selected != aids.selected { return needsDisplay = true }
        for target in [before.pointed, aids.pointed].compactMap({ $0 }) {
            if let drawing { setNeedsDisplay(drawing.scene.area(of: target)) }
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragged = event.locationInWindow
        if event.clickCount == 1 { hasToggled = false }
        let place = convert(event.locationInWindow, from: nil)
        keyDrag = isChoosing(event) ? nil : keyStart(at: place)
        (grabbed, grabPlace, moved) = (isChoosing(event) || keyDrag != nil ? [] : grab(at: place), place, .zero)
        guard event.clickCount == 2, !hasToggled, let target = drawing?.target(at: place, zoom: zoom) else { return }
        guard case .table(let table) = target else { return write(target) }
        if DiagramPlan.isNew(table) { schema?.perform(.editTable(table)) } else { onTable(firstAction(for: table), table) }
    }

    /// Whether a click takes a table to those that are chosen.
    private func isChoosing(_ event: NSEvent) -> Bool { editor != nil && !event.modifierFlags.isDisjoint(with: [.shift, .command]) }

    override func mouseDragged(with event: NSEvent) {
        guard let last = dragged else { return }
        let place = event.locationInWindow
        if !isDragging {
            // A click can slip a little.
            guard hypot(place.x - last.x, place.y - last.y) >= 4 else { return }
            isDragging = true
            point(at: nil)
            (keyDrag == nil ? NSCursor.closedHand : .crosshair).push()
            if editor == nil, keyDrag == nil, case .table? = drawing?.target(at: grabPlace, zoom: zoom) { onDragWithoutEditor() }
        }
        dragged = place
        if keyDrag != nil {
            autoscroll(with: event)
            drawKey(to: convert(place, from: nil))
            return
        }
        if !grabbed.isEmpty {
            autoscroll(with: event)
            let here = convert(place, from: nil)
            moved = CGVector(dx: (here.x - grabPlace.x).rounded(), dy: (here.y - grabPlace.y).rounded())
            needsDisplay = true
            return
        }
        // The y of a window runs up.
        scrollView?.pan(by: CGVector(dx: place.x - last.x, dy: last.y - place.y))
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging, keyDrag != nil {
            endKeyDrag()
        } else if isDragging, !grabbed.isEmpty {
            editor?.move(grabbed, by: moved)
        } else if !isDragging, event.clickCount == 1 {
            let place = convert(event.locationInWindow, from: nil)
            if isChoosing(event) {
                if case .table(let table)? = drawing?.target(at: place, zoom: zoom) { toggleChosen(table) }
            } else {
                choose([])
                click(at: place)
            }
        }
        endDrag()
    }

    private func click(at place: CGPoint) {
        guard let drawing else { return }
        if let table = drawing.scene.columnsToggle(at: place, zoom: zoom) {
            hasToggled = true
            return onToggleColumns(table)
        }
        if let link = drawing.scene.link(at: place, zoom: zoom) {
            hasToggled = true
            return openLink(link)
        }
        if onAdd != nil, let keys = drawing.scene.openEnd(at: place, zoom: zoom) { return addParents(of: keys) }
        if isOmittedCard(at: place) {
            moreTables.popUp(positioning: nil, at: place, in: self)
            return
        }
        let target = drawing.target(at: place, zoom: zoom)
        select(target)
        if case .keys? = target, !opensPanel(target) { say(target, at: place) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        // A closed tab gets no mouse-up, and its cursor would stay.
        endDrag()
        say(nil)
    }

    private func endDrag() {
        dragged = nil
        if moved != .zero { needsDisplay = true }
        (grabbed, moved) = ([], .zero)
        if keyDrag != nil {
            keyDrag = nil
            needsDisplay = true
        }
        if isDragging { NSCursor.pop() }
        isDragging = false
    }
}

final class ActionMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(_ title: String, key: String, isEnabled: Bool, _ perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
        self.isEnabled = isEnabled
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not from a file") }

    @objc private func run() { perform() }
}

extension DiagramColor {
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}
