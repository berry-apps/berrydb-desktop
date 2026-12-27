import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// The SQL editor: an `NSTextView` with a lightweight lexical highlighter and
/// line numbers. `MongoShellTextView` shows it for other languages.
struct SQLEditorTextView: NSViewRepresentable {
    @Binding var text: String
    /// The tabs of a pane share one view. When this changes, it shows another
    /// tab, and what belongs to the last one must not reach this one.
    var documentID: UUID?
    let onCursorMove: (Int) -> Void
 /// Reports the full selection so the Run action can honor it.
    var onSelectionChange: ((NSRange) -> Void)?
    let onRunCurrent: (NSRange?) -> Void
    let onRunAll: () -> Void
 /// One-shot format trigger: when this value changes, pretty-print in
    /// place, preserving the caret/selection.
    var formatRequestID: Int = 0
    /// The engine whose rules Format reads the text by; nil while no
    /// connection is open.
    var driver: DriverID?
    /// Reports after each Format why the text was left alone, or nil.
    var onFormat: ((FormatNotice?) -> Void)?
    /// Opens a diagram of the tables in the statement at the caret. Nil
    /// without a connection that has diagrams.
    var onShowTables: (() -> Void)?
 /// One-shot ⌘/ trigger — toggles line comments on the selection.
    var commentToggleRequestID: Int = 0
    /// Opens the Go to Line box when this value changes.
    var goToLineRequestID: Int = 0
    /// The failed statement of the document.
    var errorMark: ErrorMark?
    /// The statement that runs at the caret.
    var statementAtCaret: NSRange?
    /// Moves the caret to the place of `errorMark` when this value changes.
    var goToErrorRequestID: Int = 0
 /// Completion source: (script, utf16Cursor) → popup rows, already
    /// ranked and dialect-quoted by the caller.
    var completionItems: ((String, Int) -> [CompletionItem])?
 /// One-shot: when true, this editor grabs keyboard focus so a
    /// freshly split/opened pane gets the caret. `onDidFocus` clears it.
    var pendingFocus = false
 /// Applied once, alongside `pendingFocus`, to pre-select a saved-
    /// query snippet's placeholder instead of just placing the caret.
    var pendingSelection: NSRange?
    var onDidFocus: (() -> Void)?
    /// One-shot: an edit made for the user, which one Undo takes back.
    var pendingEdit: Binding<PendingEdit?>?
    /// What one Undo brings back after `text` was replaced from outside.
    var textBefore: String?
    var highlight: @MainActor (NSTextStorage) -> Void = { SQLSyntaxHighlighter.highlight($0) }
    var showsLineNumbers = true
    var settings = EditorSettings.shared
    /// Shows a text to look at only.
    var isSample = false
    /// False for a text that can be selected and copied but not changed.
    var isEditable = true
    /// What Format makes of the text where it is not SQL; nil when it cannot
    /// read it.
    var layOut: ((String) -> String?)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NumberedEditorView {
        makeEditor(context.coordinator)
    }

    func makeEditor(_ coordinator: Coordinator) -> NumberedEditorView {
        let textView = RunnableTextView(usingTextLayoutManager: true)
        textView.setUpForCode()
        textView.delegate = coordinator
        wireCallbacks(textView)
        coordinator.textView = textView
        coordinator.wirePopup(into: textView)

        textView.string = text
        textView.isEditable = isEditable && !isSample
        textView.isSelectable = !isSample
        let editor = NumberedEditorView(textView: textView, settings: settings)
        editor.gutter.isHidden = !showsLineNumbers
        coordinator.editor = editor
        editor.show(tabID: documentID)
        coordinator.takeOver(self)
        coordinator.lastTextLength = (text as NSString).length
        coordinator.highlight(textView)
        grabFocusIfNeeded(textView)
        return editor
    }

    func updateNSView(_ editor: NumberedEditorView, context: Context) {
        let coordinator = context.coordinator
        guard let textView = coordinator.textView as? RunnableTextView else { return }
        let isAnotherDocument = coordinator.documentID != documentID
        let isCommand = coordinator.lastFormatID != formatRequestID
            || coordinator.lastCommentToggleID != commentToggleRequestID
            || coordinator.lastGoToErrorID != goToErrorRequestID
        let text = text
        if textView.hasMarkedText(), isAnotherDocument || isCommand || textView.string != text {
            // Reaches the document that is still the coordinator's. Text set
            // there from outside counts more, so it is written again. Not
            // compared first: within an update a binding can be out of date.
            textView.endComposition()
            self.text = text
        }
        coordinator.parent = self
        // Re-wire every update: the run closures capture `session`, which is nil
        // on the first render of a tab built before its connection is live. Left
 // stale, ⌘R (which RunnableTextView claims before the menu) fires
        // against a nil session and silently no-ops on those tabs.
        wireCallbacks(textView)
        if textView.string != text {
            let selection = textView.selectedRange()
            textView.string = text
            textView.setSelectedRange(NSRange(
                location: min(selection.location, (text as NSString).length),
                length: 0
            ))
            coordinator.lastTextLength = (text as NSString).length
            coordinator.highlight(textView)
            // Its steps name places in the text that was replaced.
            coordinator.undoManager.removeAllActions()
            if let textBefore, !isAnotherDocument { textView.offerUndo(to: textBefore) }
        }
        if isAnotherDocument {
            coordinator.takeOver(self)
            editor.startOver(tabID: documentID)
        }
        editor.errorMark = errorMark
        editor.statementAtCaret = statementAtCaret
        if coordinator.lastFormatID != formatRequestID {
            coordinator.lastFormatID = formatRequestID
            coordinator.performFormat()
        }
        if coordinator.lastCommentToggleID != commentToggleRequestID {
            coordinator.lastCommentToggleID = commentToggleRequestID
            coordinator.performToggleComment()
        }
        if coordinator.lastGoToLineID != goToLineRequestID {
            coordinator.lastGoToLineID = goToLineRequestID
            // Moves the keyboard focus, which SwiftUI must not see change
            // while it updates its views.
            DispatchQueue.main.async { [weak editor] in editor?.showGoToLine() }
        }
        if coordinator.lastGoToErrorID != goToErrorRequestID {
            coordinator.lastGoToErrorID = goToErrorRequestID
            DispatchQueue.main.async { [weak editor] in editor?.goToError() }
        }
        grabFocusIfNeeded(textView)
        makePendingEdit(textView, coordinator)
    }

    /// Deferred, since it changes the text SwiftUI is showing right now.
    private func makePendingEdit(_ textView: RunnableTextView, _ coordinator: Coordinator) {
        guard let pendingEdit, pendingEdit.wrappedValue != nil else { return }
        DispatchQueue.main.async { [weak textView, weak coordinator] in
            // Another tab may be shown by now, and an update in between has
            // asked for the same edit.
            guard let textView, coordinator?.documentID == documentID, let edit = pendingEdit.wrappedValue else { return }
            pendingEdit.wrappedValue = nil
            textView.endComposition()
            let text = textView.string as NSString
            guard edit.range.upperBound <= text.length, text.substring(with: edit.range) == edit.old else { return }
            textView.replace(edit.range, with: edit.new, caret: edit.range.location + (edit.new as NSString).length)
            textView.scrollRangeToVisible(textView.selectedRange())
        }
    }

    static func dismantleNSView(_ editor: NumberedEditorView, coordinator: Coordinator) {
        coordinator.popup.hide()
        // A search that still reads the text would go on for nobody.
        editor.finder?.close()
    }

    /// Point the text view's run callbacks at the CURRENT representable, so
 /// they never keep a stale `session`/`document` from the first render.
    private func wireCallbacks(_ textView: RunnableTextView) {
        textView.onRunCurrent = { [weak textView] in
            guard let textView else { return }
            let selection = textView.selectedRange()
            onRunCurrent(selection.length > 0 ? selection : nil)
        }
        textView.onRunAll = onRunAll
    }

    /// Move keyboard focus to this editor when a new pane/tab requested it
 /// Deferred until the view is in a window; clears the request
    /// once focus lands so it only fires once.
    private func grabFocusIfNeeded(_ textView: NSTextView) {
        guard pendingFocus else { return }
        let selection = pendingSelection
        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            window.makeFirstResponder(textView)
            if let selection, selection.location + selection.length <= (textView.string as NSString).length {
                textView.setSelectedRange(selection)
                textView.scrollRangeToVisible(selection)
            }
            onDidFocus?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        // Refreshed on every updateNSView so the completion source and callbacks
        // never go stale (e.g. suggestions captured before the schema loaded).
        fileprivate var parent: SQLEditorTextView
        weak var textView: NSTextView?
        weak var editor: NumberedEditorView?
        /// Coalesces re-highlighting: re-lexing the whole document on every
        /// keystroke stalls typing, so we debounce until the user pauses.
        private var highlightTask: Task<Void, Never>?
 /// Last-seen value of the parent's format trigger.
        var lastFormatID = 0
 /// Last-seen value of the ⌘/ trigger.
        var lastCommentToggleID = 0
        /// Last-seen value of the Go to Line trigger.
        var lastGoToLineID = 0
        /// Last-seen value of the trigger that moves the caret to the error.
        var lastGoToErrorID = 0
        /// Previous document length, to tell insertion from deletion for
 /// auto-completion.
        var lastTextLength = 0
        private(set) var documentID: UUID?
        /// Its own, because the one of the window is shared with every other
        /// editor and field.
        let undoManager = UndoManager()

        init(_ parent: SQLEditorTextView) {
            self.parent = parent
            super.init()
            // With TextKit 2 a text view reports no undo and redo as a change.
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(didUndoOrRedo), name: name, object: undoManager
                )
            }
        }

        @objc private func didUndoOrRedo(_ notification: Notification) {
            textDidChange(notification)
            // Nobody typed, so Return must not accept a suggestion.
            popup.hide()
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard let show = parent.onShowTables else { return menu }
            // The click that opened the menu is where the statement is, unless
            // it was made on what a person had selected.
            let selected = view.selectedRange()
            let isChosen = selected == (view as? RunnableTextView)?.chosenSelection
            let source = isChosen ? selected : NSRange(location: charIndex, length: 0)
            let pasting = [#selector(NSText.paste(_:)), #selector(NSTextView.pasteAsPlainText(_:))]
            let place = (menu.items.lastIndex { $0.action.map(pasting.contains) == true } ?? menu.items.count - 1) + 1
            menu.insertItem(.separator(), at: place)
            menu.insertItem(ActionMenuItem(L("Show Tables as Diagram"), key: "", isEnabled: true) { [weak view] in
                view?.setSelectedRange(source)
                show()
            }, at: place + 1)
            return menu
        }

        /// Shows the document of `view`, whose earlier requests are done.
        func takeOver(_ view: SQLEditorTextView) {
            documentID = view.documentID
            lastFormatID = view.formatRequestID
            lastCommentToggleID = view.commentToggleRequestID
            lastGoToLineID = view.goToLineRequestID
            lastGoToErrorID = view.goToErrorRequestID
            undoManager.removeAllActions()
            popup.hide()
            reportSelection()
        }

        /// Where the caret belongs after a Format of the whole text, which
        /// changes white space and letter case only: next to the character it
        /// stood before, or behind the last one when white space follows it.
        /// Run executes the statement around the caret, so one that kept its
        /// offset could run another statement.
        private static func caret(_ location: Int, movedFrom old: String, to new: String) -> Int {
            func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D }
            let head = old.utf16.prefix(location), next = old.utf16.dropFirst(location).first
            let isBeforeCode = next.map { !isSpace($0) } ?? false
            var left = head.filter { !isSpace($0) }.count + (isBeforeCode ? 1 : 0)
            if left == 0 { return 0 }
            for (offset, unit) in new.utf16.enumerated() where !isSpace(unit) {
                left -= 1
                if left == 0 { return isBeforeCode ? offset : offset + 1 }
            }
            return new.utf16.count
        }

        /// Formats in place: the selection when one exists, else the whole
        /// document. Goes through the text view so that it is one undo step
        /// and the caret or selection stays instead of jumping to the top.
        func performFormat() {
            guard let textView else { return }
            let selection = textView.selectedRange()
            let hasSelection = parent.layOut == nil && selection.length > 0
            let formatted: String
            if let layOut = parent.layOut {
                guard let text = layOut(textView.string), text != textView.string else { return }
                formatted = text
            } else {
                let outcome = SQLFormatter.format(
                    textView.string, driver: parent.driver, selection: hasSelection ? selection : nil, style: parent.settings.format
                )
                switch outcome {
                case .formatted(let text, let reason):
                    formatted = text
                    parent.onFormat?(reason.map { FormatNotice(reason: $0, othersFormatted: true) })
                case .unchanged(let reason):
                    parent.onFormat?(FormatNotice(reason: reason, othersFormatted: false))
                    return
                }
            }
            let target = hasSelection ? selection : NSRange(location: 0, length: (textView.string as NSString).length)
            let newSelection = hasSelection
                ? NSRange(location: selection.location, length: (formatted as NSString).length)
                : NSRange(location: Self.caret(selection.location, movedFrom: textView.string, to: formatted), length: 0)
            if textView.shouldChangeText(in: target, replacementString: formatted) {
                textView.replaceCharacters(in: target, with: formatted)
                textView.didChangeText()
            }
            textView.setSelectedRange(newSelection)
            textView.scrollRangeToVisible(newSelection)
            parent.text = textView.string
            highlight(textView)
        }

        /// Toggle `-- ` comments on the lines covered by the selection (⌘/,
 /// Replaces only the touched line block, so it's one undo
        /// step and the rest of the document keeps its state.
        func performToggleComment() {
            guard let textView else { return }
            let full = textView.string as NSString
            let selection = textView.selectedRange()
            let lineRange = full.lineRange(for: selection)
            let result = SQLCommentToggler.toggle(textView.string, selection: selection)
            let newBlock = (result.text as NSString).substring(with: result.selection)
            if textView.shouldChangeText(in: lineRange, replacementString: newBlock) {
                textView.replaceCharacters(in: lineRange, with: newBlock)
                textView.didChangeText()
            }
            textView.setSelectedRange(result.selection)
            parent.text = textView.string
            highlight(textView)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            let string = textView.string as NSString
            let inserted = string.length > lastTextLength
            lastTextLength = string.length
            parent.text = textView.string
            scheduleHighlight(textView)

            // Accepting a completion also changes the text — don't immediately
 // re-open the popup on that change.
            if let runnable = textView as? RunnableTextView, runnable.didAcceptCompletion {
                runnable.didAcceptCompletion = false
                popup.hide()
                return
            }
            // Refresh on insertion (typing filters live); deleting closes it.
            if inserted {
                updateCompletionPopup(force: false)
            } else {
                popup.hide()
            }
        }

        static func isWordChar(_ c: unichar) -> Bool {
            if c == unichar(UInt8(ascii: "_")) { return true }
            guard let scalar = Unicode.Scalar(c) else { return false }
            return CharacterSet.alphanumerics.contains(scalar)
        }

        func textViewDidChangeSelection(_ notification: Notification) { reportSelection() }

        private func reportSelection() {
            guard let textView else { return }
            editor?.finder?.selectionChanged()
            editor?.updateLines()
            var selection = textView.selectedRange()
            // The part an input method works on is not one the user selected.
            if textView.hasMarkedText() { selection = NSRange(location: NSMaxRange(selection), length: 0) }
            parent.onCursorMove(selection.location)
            parent.onSelectionChange?(selection)
        }

 // MARK: Completion — custom floating popup:
        // dark themed rows with icons, blue selection, yellow match highlight,
        // ↑ ↓ ↩ ⇥ ⎋ keyboard navigation routed from the text view.

        let popup = CompletionPopupController()

        deinit {
            Task { @MainActor [popup] in
                popup.hide()
            }
        }

        func wirePopup(into textView: RunnableTextView) {
            textView.completionPopup = popup
            textView.onManualComplete = { [weak self] in
                self?.updateCompletionPopup(force: true)
            }
            textView.onCompose = { [weak self, weak textView] in
                guard let self, let textView else { return }
                parent.text = textView.string
            }
            popup.onAccept = { [weak self] item in
                self?.acceptCompletion(item)
            }
        }

        /// The identifier token being typed: (start, text). Start is right after
        /// a dot for qualified names ("u.na|" → "na").
        private func currentToken(in textView: NSTextView) -> (start: Int, text: String) {
            let string = textView.string as NSString
            let cursor = min(textView.selectedRange().location, string.length)
            var start = cursor
            while start > 0, Self.isWordChar(string.character(at: start - 1)) { start -= 1 }
            return (start, string.substring(with: NSRange(location: start, length: cursor - start)))
        }

        /// Show/refresh the popup for the token at the caret. Auto mode needs 2+
        /// typed chars or a fresh qualifier dot; ⌃Space (`force`) always shows.
        func updateCompletionPopup(force: Bool) {
            guard let textView, let provider = parent.completionItems else { return }
            let (start, query) = currentToken(in: textView)
            let string = textView.string as NSString
            let afterDot = start > 0 && string.character(at: start - 1) == unichar(UInt8(ascii: "."))
            guard force || afterDot || query.count >= 2 else {
                popup.hide()
                return
            }
            let items = provider(textView.string, textView.selectedRange().location)
            guard !items.isEmpty else {
                popup.hide()
                return
            }
            let anchor = textView.firstRect(
                forCharacterRange: NSRange(location: start, length: 0), actualRange: nil
            )
            popup.show(items: items, query: query, below: anchor)
        }

        /// Replace the in-progress token with the accepted suggestion.
        private func acceptCompletion(_ item: CompletionItem) {
            guard let textView else { return }
            let (start, _) = currentToken(in: textView)
            let cursor = textView.selectedRange().location
            let range = NSRange(location: start, length: cursor - start)
            (textView as? RunnableTextView)?.didAcceptCompletion = true
            if textView.shouldChangeText(in: range, replacementString: item.insert) {
                textView.replaceCharacters(in: range, with: item.insert)
                textView.didChangeText()
            }
        }

        // MARK: Lexical highlighting (M2 slice — tree-sitter swap later)

        /// Debounced re-highlight — the latest keystroke wins, so a fast typist
        /// pays for one lex after they pause, not one per character.
        private func scheduleHighlight(_ textView: NSTextView) {
            highlightTask?.cancel()
            highlightTask = Task { [weak self, weak textView] in
                // nanoseconds, not Task.sleep(for:) — confirmed Swift
                // runtime crash risk in release builds (swiftlang/swift#86204,
 // #84793), not a style choice.
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self, let textView else { return }
                self.highlight(textView)
            }
        }

        func highlight(_ textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            parent.highlight(storage)
        }
    }
}

/// NSTextView that turns ⌘↩ / ⇧⌘↩ into run actions and routes
/// navigation keys to the completion popup while it is open.
final class RunnableTextView: NSTextView {
    var onRunCurrent: (() -> Void)?
    var onRunAll: (() -> Void)?
    /// Set when the user accepts a completion so the editor doesn't immediately
 /// re-open the popup on the resulting text change.
    var didAcceptCompletion = false
    /// The coordinator's floating completion popup; keys route here when open.
    weak var completionPopup: CompletionPopupController?
    /// ⌃Space — show the popup regardless of the typed-length threshold.
    var onManualComplete: (() -> Void)?
    /// Runs when the text being composed changes. The delegate hears of it
    /// only at the end.
    var onCompose: (() -> Void)?
    /// Runs after every text layout, which is when lines have a place on
    /// screen. TextKit 2 lays out what is visible in `layout()`.
    var onLayout: (() -> Void)?
    var onFontChange: (() -> Void)?
    /// The place of the line that holds the caret, filled behind the text.
    var currentLineBand: NSRect? {
        didSet {
            guard currentLineBand != oldValue else { return }
            for band in [oldValue, currentLineBand].compactMap({ $0 }) { setNeedsDisplay(band) }
        }
    }
    /// The lines drawn under the place of an error, one for each row. Drawn
    /// like the band: an attribute of the text would be colored again with
    /// it and could be undone.
    var errorUnderlines: [NSRect] = [] {
        didSet {
            guard errorUnderlines != oldValue else { return }
            for line in oldValue + errorUnderlines { setNeedsDisplay(line) }
        }
    }
    /// What was found, marked behind the text for the same reason.
    var findHighlights: [FindHighlight] = [] {
        didSet {
            guard findHighlights != oldValue else { return }
            for highlight in oldValue + findHighlights { setNeedsDisplay(highlight.frame) }
        }
    }
    /// Escape, when no suggestions are open. Returns whether it did anything.
    var onEscape: (() -> Bool)?
    /// What VoiceOver reads at the place of an error.
    var errorNote: (range: NSRange, text: String)?

    /// What every query editor needs, whatever its language.
    func setUpForCode() {
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        // Shown as composed text, which Run would send although nobody typed it.
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        textContainerInset = NSSize(width: 6, height: 8)
        autoresizingMask = [.width]
        // No drops: a workspace tab dragged over the editor would be inserted
        // as text. The drop handling of the pane moves and splits tabs.
        unregisterDraggedTypes()
    }

    /// Changes attributes only, which the undo steps do not hold.
    func set(_ style: EditorStyle) {
        let paragraph = style.paragraphStyle
        font = style.font
        defaultParagraphStyle = paragraph
        typingAttributes[.paragraphStyle] = paragraph
        textStorage?.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: textStorage?.length ?? 0))
    }

    override var font: NSFont? {
        didSet { if font != oldValue { onFontChange?() } }
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if let currentLineBand, currentLineBand.intersects(rect) {
            EditorColors.currentLine.setFill()
            currentLineBand.intersection(rect).fill(using: .sourceOver)
        }
        for highlight in findHighlights where highlight.frame.intersects(rect) { highlight.draw() }
        NSColor.systemRed.setFill()
        for line in errorUnderlines where line.intersects(rect) { line.fill() }
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        let text = super.accessibilityAttributedString(for: range)
        guard let errorNote, let text, case let place = NSIntersectionRange(errorNote.range, range), place.length > 0,
              place.upperBound - range.location <= text.length else { return text }
        let marked = NSMutableAttributedString(attributedString: text)
        marked.addAttribute(
            .accessibilityAnnotationTextAttribute, value: [[NSAccessibility.AnnotationAttributeKey.label: errorNote.text]],
            range: NSRange(location: place.location - range.location, length: place.length)
        )
        return marked
    }

    override func resignFirstResponder() -> Bool {
        endComposition()
        completionPopup?.hide()
        return super.resignFirstResponder()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onCompose?()
    }

    /// Accepts the text an input method is still composing as if it had been
    /// typed. The input method has to be told, or it would go on with the word,
    /// but only afterwards: it may answer by clearing what is still composed.
    func endComposition() {
        guard hasMarkedText() else { return }
        let end = NSMaxRange(markedRange())
        unmarkText()
        // What the input method had selected is not a selection to run.
        setSelectedRange(NSRange(location: end, length: 0))
        inputContext?.discardMarkedText()
        // Not every system is known to report this end as a change by itself.
        didChangeText()
        // Typed text opens the suggestions, but here the typing is over.
        completionPopup?.hide()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            endComposition()
            completionPopup?.hide()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// What a person had selected before a right click. AppKit selects the
    /// word under the click before it asks the delegate for the menu, and it
    /// stays selected when the menu closes.
    private(set) var chosenSelection: NSRange?
    private var wordOfMenu: NSRange?

    override func menu(for event: NSEvent) -> NSMenu? {
        let before = selectedRange()
        chosenSelection = before.length > 0 && before != wordOfMenu ? before : nil
        let menu = super.menu(for: event)
        if selectedRange() != before { wordOfMenu = selectedRange() }
        return menu
    }

    override func mouseDown(with event: NSEvent) {
        wordOfMenu = nil
        // Clicking back into the text dismisses the suggestions.
        completionPopup?.hide()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
 // Keyboard-first popup interaction: arrows navigate,
        // ↩/⇥ accept, ⎋ dismisses; everything else keeps typing (live filter).
        if let popup = completionPopup, popup.isVisible {
            switch event.keyCode {
            case 125: popup.moveSelection(by: 1); return    // ↓
            case 126: popup.moveSelection(by: -1); return   // ↑
            case 36, 48:                                    // ↩ / ⇥
                if popup.acceptSelected() { return }
            case 53: popup.hide(); return                   // ⎋
            default: break
            }
        }
        if event.keyCode == 53, !hasMarkedText(), onEscape?() == true { return }
        super.keyDown(with: event)
    }

    /// Replaces a part of the text as one step of undo and leaves a caret,
    /// also after undo and redo. The step is not the one `shouldChangeText`
    /// records: once the text view has fallen back to TextKit 1, the undo of
    /// that step selects what it puts back (seen on macOS 27.3, where with
    /// TextKit 2 it leaves a caret behind that text). Run sends a selection
    /// in place of the whole text, and after `DELETE FROM t` was replaced
    /// that would be the statement without the `WHERE` behind it.
    func replace(_ range: NSRange, with new: String, caret: Int) {
        guard isEditable else { return }
        breakUndoCoalescing()
        let old = (string as NSString).substring(with: range), before = selectedRange().location
        let put = NSRange(location: range.location, length: (new as NSString).length)
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated { view.replace(put, with: old, caret: before) }
        }
        undoManager?.setActionName(L("Replace"))
        // Nobody typed, so no suggestions.
        didAcceptCompletion = true
        replaceCharacters(in: range, with: new)
        didChangeText()
        setSelectedRange(NSRange(location: caret, length: 0))
    }

    /// One step of undo from the whole text to `earlier`, which it took the
    /// place of. There must be no other steps.
    func offerUndo(to earlier: String) {
        let shown = NSRange(location: 0, length: (string as NSString).length)
        let end = (earlier as NSString).length
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated { view.replace(shown, with: earlier, caret: end) }
        }
        undoManager?.setActionName(L("Replace"))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // performKeyEquivalent reaches every text view in the window, not just
        // the focused one. In a split each pane has its own editor, so only the
        // one the user is typing in may claim the run shortcuts — otherwise ⌘R
        // could fire the wrong pane. When no editor is focused the event falls
        // through to the Query menu (⌘R runs the focused pane there).
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let isReturn = event.keyCode == 36   // kVK_Return
        if isReturn, event.modifierFlags.contains(.command) {
            endComposition()
            if event.modifierFlags.contains(.shift) {
                onRunAll?()
            } else {
                onRunCurrent?()
            }
            return true
        }
 // ⌘R → run the current statement, same action as ⌘↩.
        if event.keyCode == 15, // kVK_ANSI_R
           event.modifierFlags.contains(.command),
           !event.modifierFlags.contains(.shift) {
            endComposition()
            onRunCurrent?()
            return true
        }
 // ⌃Space → completion popup.
        if event.keyCode == 49, event.modifierFlags.contains(.control) {   // kVK_Space
            onManualComplete?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

extension Sequence where Element: Hashable {
    /// Order-preserving dedupe.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
