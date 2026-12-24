import AppKit
import BerryDiagram
import SwiftUI

/// A diagram that can be scrolled and zoomed.
struct DiagramCanvas: NSViewRepresentable {
    let state: DiagramTabState
    let controls: DiagramZoomControls
    let onOpen: (DiagramNodeID) -> Void

    func makeNSView(context: Context) -> DiagramScrollView {
        let view = DiagramScrollView()
        controls.view = view
        // The view is made when its tab is opened or chosen.
        view.canvas.takeFocus()
        return view
    }

    func updateNSView(_ view: DiagramScrollView, context: Context) {
        let state = state
        view.canvas.onOpen = onOpen
        view.canvas.onCopy = state.canCopy ? { state.copy(as: $0) } : nil
        view.canvas.setAccessibilityLabel(state.summary)
        view.onViewport = { [controls] viewport, zoom in
            state.viewport = viewport
            // Not for each step of a scroll: the buttons are drawn again.
            if controls.zoom != zoom { controls.zoom = zoom }
        }
        if let drawing = state.drawing { view.show(drawing, restoring: state.viewport) }
        if state.wantsFocus {
            view.canvas.takeFocus()
            DispatchQueue.main.async { state.wantsFocus = false }
        }
    }
}

/// Connects the zoom buttons with the canvas they belong to.
@MainActor
@Observable
final class DiagramZoomControls {
    fileprivate(set) var zoom: CGFloat = 1
    @ObservationIgnored fileprivate(set) weak var view: DiagramScrollView?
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
    private var isPlacing = false

    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView()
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
    /// a person looked at when the tab was last open.
    func show(_ drawing: DiagramDrawing, restoring viewport: DiagramViewport?) {
        guard canvas.drawing?.id != drawing.id else { return }
        let isReturning = canvas.drawing == nil && viewport != nil
        canvas.drawing = drawing
        if let viewport {
            aim = .chosen(viewport)
        } else if case .chosen = aim {
            aim = .opening
        }
        takeAim()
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
    }

    private func takeAim() {
        guard let drawing = canvas.drawing, bounds.width > 0, bounds.height > 0 else { return }
        switch aim {
        case .opening: place(.opening(drawing, in: bounds.size))
        case .all: place(.fitting(drawing.scene.size, in: bounds.size))
        case .chosen(let viewport): place(viewport)
        }
    }

    private var viewport: DiagramViewport {
        let visible = contentView.bounds
        return DiagramViewport(zoom: magnification, center: CGPoint(x: visible.midX, y: visible.midY))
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

/// Keeps a diagram that is smaller than the window in its middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var result = super.constrainBoundsRect(proposed)
        guard let document = documentView?.frame else { return result }
        if result.width >= document.width { result.origin.x = document.midX - result.width / 2 }
        if result.height >= document.height { result.origin.y = document.midY - result.height / 2 }
        return result
    }
}

/// Draws the diagram. Its coordinates are those of the scene; the margin
/// around it has negative ones, so a change of the margin moves nothing.
final class DiagramCanvasView: NSView, NSUserInterfaceValidations {
    fileprivate(set) var drawing: DiagramDrawing? { didSet { needsDisplay = true } }
    var onOpen: (DiagramNodeID) -> Void = { _ in }
    /// Nil while there is no finished diagram to copy.
    var onCopy: ((DiagramCopyFormat) -> Void)?

    private var wantsFocus = false
    /// Where the pointer was at the last event of a drag, in the window.
    private var dragged: CGPoint?
    private var isDragging = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    init() {
        super.init(frame: .zero)
        focusRingType = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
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
        DiagramDrawing.painter.draw(drawing.scene, in: context, palette: palette, zoom: scrollView?.magnification ?? 1)
    }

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

    private enum ZoomCommand { case zoomIn, zoomOut, actualSize, fit }

    private static func zoomCommand(of event: NSEvent) -> ZoomCommand? {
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
        // Space moves the canvas together with the mouse in drawing programs.
        // A drag does so here with and without it, so it only must not beep.
        if event.charactersIgnoringModifiers != " " { super.keyDown(with: event) }
    }

    @objc func copy(_ sender: Any?) { onCopy?(.picture) }

    @objc private func copyAs(_ item: NSMenuItem) {
        if let format = item.representedObject as? DiagramCopyFormat { onCopy?(format) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for format in DiagramCopyFormat.allCases {
            let item = menu.addItem(withTitle: format.title, action: #selector(copyAs), keyEquivalent: format == .picture ? "c" : "")
            item.target = self
            item.representedObject = format
        }
        return menu
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        [#selector(copy(_:)), #selector(copyAs)].contains(item.action) && onCopy != nil
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragged = event.locationInWindow
        if event.clickCount == 2, let table = drawing?.table(at: convert(event.locationInWindow, from: nil)) { onOpen(table) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let last = dragged else { return }
        if !isDragging {
            isDragging = true
            NSCursor.closedHand.push()
        }
        let place = event.locationInWindow
        dragged = place
        // The y of a window runs up.
        scrollView?.pan(by: CGVector(dx: place.x - last.x, dy: last.y - place.y))
    }

    override func mouseUp(with event: NSEvent) { endDrag() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // A closed tab gets no mouse-up, and its cursor would stay.
        if newWindow == nil { endDrag() }
    }

    private func endDrag() {
        dragged = nil
        if isDragging { NSCursor.pop() }
        isDragging = false
    }
}

extension DiagramColor {
    fileprivate var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}
