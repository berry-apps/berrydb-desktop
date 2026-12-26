import AppKit

/// Finds and replaces text in one query editor, from when its bar opens until
/// it closes.
@MainActor
final class EditorFinder {
    let bar = FindBar()
    private weak var editor: NumberedEditorView?
    private let last: LastFind
    /// In the order of the text. Moved with every edit until the text has
    /// been searched again.
    private(set) var matches: [NSRange] = []
    private(set) var current: Int?
    /// The only part of the text that is searched, if not all of it.
    private(set) var scope: NSRange?
    /// What was selected last. Going to a match takes the selection away.
    private var selection: NSRange?
    /// Whether closing puts `selection` back: nothing but showing the first
    /// match has taken it away. Run sends a selection alone, and without it
    /// would send the whole text where one statement was meant.
    private var givesSelectionBack = false
    private var query: FindQuery
    /// Why there are no matches, when it is not that there are none.
    private var failure: String?
    var limit = FindQuery.limit
    /// How many places Replace All changed, until the next step.
    private var replaced: Int?
    private var work: Task<Void, Never>?
    /// Says that a search takes long, half a second after it began.
    private var notice: Task<Void, Never>?
    private var isSlow = false
    /// What to do once the text has been searched.
    private var next: Step?
    /// Whether what is shown is out of date.
    var isSearching: Bool { work != nil }

    /// `here` is the first match at the caret or behind it.
    enum Step { case here, forward, back }

    init(_ editor: NumberedEditorView) {
        self.editor = editor
        last = editor.lastFind
        query = last.query
        bar.finder = self
        bar.set(query, replacement: last.replacement)
        selectionChanged()
        search()
    }

    // MARK: Searching

    func queryChanged() {
        guard bar.query != query else { return }
        query = bar.query
        last.query = query
        searchAnew()
    }

    /// For something else or somewhere else, and shows the first match.
    private func searchAnew() {
        bar.showToggles()
        replaced = nil
        current = nil
        next = query.text.isEmpty ? nil : .here
        search()
    }

    /// Reads the text off the main thread, `delay` nanoseconds from now.
    private func search(delay: UInt64 = 0) {
        let query = query, scope = scope, limit = limit
        stop()
        guard !query.text.isEmpty else {
            (matches, current, failure) = ([], nil, nil)
            return show()
        }
        run(delay: delay, { text in Result { try query.matches(in: text, within: scope, limit: limit) } }) { finder, found in
            let place = finder.current.map { finder.matches[$0] }
            finder.matches = (try? found.get()) ?? []
            finder.failure = switch found {
            case .success: nil
            case .failure(let error): error is FindQuery.TookTooLong ? L("Search took too long") : L("Invalid expression")
            }
            finder.current = place.flatMap { place in
                let index = finder.index(from: place.location)
                return finder.matches.indices.contains(index) && finder.matches[index] == place ? index : nil
            }
            if let next = finder.next { finder.go(next) } else { finder.show() }
        }
    }

    /// Hands the text as it is now to `read` on another thread, and what
    /// comes of it to `finish`, unless the text or the query has changed
    /// since: that starts another search, which cancels this one.
    private func run<Value: Sendable>(
        delay: UInt64 = 0, _ read: @escaping @Sendable (String) -> Value, _ finish: @escaping @MainActor (EditorFinder, Value) -> Void
    ) {
        work = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled, let text = self?.editor?.textView.string else { return }
            let reading = Task.detached(priority: .userInitiated) { read(text) }
            self?.notice = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                self.isSlow = true
                self.show()
            }
            let value = await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
            guard !Task.isCancelled, let self else { return }
            work = nil
            stop()
            finish(self, value)
        }
    }

    private func stop() {
        work?.cancel()
        notice?.cancel()
        (work, notice, isSlow) = (nil, nil, false)
    }

    /// Takes over an edit as `NSTextStorage` reports it. A pause in the
    /// typing starts the search: one for each key would never end in a long
    /// text.
    func textChanged(in edited: NSRange, changeInLength delta: Int) {
        let oldEnd = edited.upperBound - delta
        func moved(_ range: NSRange) -> NSRange {
            let start = range.location >= oldEnd ? range.location + delta : min(range.location, edited.location)
            let end = range.upperBound >= oldEnd ? range.upperBound + delta : min(range.upperBound, edited.location)
            return NSRange(location: start, length: max(0, end - start))
        }
        let first = matches.partitioningIndex { $0.upperBound > edited.location }
        let last = max(first, matches.partitioningIndex { $0.location >= oldEnd })
        current = current.flatMap { $0 < first ? $0 : $0 >= last ? $0 - (last - first) : nil }
        matches.removeSubrange(first..<last)
        // Through a pointer: with 70,000 matches behind the caret, going
        // through the array cost 10 ms for each key in a build for debugging.
        matches.withUnsafeMutableBufferPointer { all in
            guard var match = all.baseAddress else { return }
            let end = match + all.count
            match += first
            while match < end {
                match.pointee.location += delta
                match += 1
            }
        }
        scope = scope.map(moved)
        selection = selection.map(moved)
        (next, replaced, givesSelectionBack) = (nil, nil, false)
        search(delay: 150_000_000)
    }

    /// The editor shows the text of another tab, where nothing is selected
    /// that the search could be kept to.
    func startOver() {
        (matches, current, scope, selection, replaced, next) = ([], nil, nil, nil, nil, nil)
        bar.inSelection.state = .off
        bar.showToggles()
        selectionChanged()
        search()
    }

    /// Ends the search too: nobody is left to show its matches to.
    func close() {
        stop()
        bar.removeFromSuperview()
        if givesSelectionBack, let selection { editor?.textView.setSelectedRange(selection) }
    }

    // MARK: The part that is searched

    func selectionChanged() {
        guard let selected = editor?.textView.selectedRange() else { return }
        if selected.length > 0 { selection = selected }
        givesSelectionBack = selected.length > 0
        bar.offersSelection = scope != nil || selection.map { $0.length > 0 } == true
    }

    /// For a caret that the finder puts, and not the user: what it takes
    /// away stays the selection to give back.
    private func keepingSelection(_ move: () -> Void) {
        let givesBack = givesSelectionBack
        move()
        givesSelectionBack = givesBack
    }

    func searchSelection(_ isOn: Bool) {
        scope = isOn ? selection : nil
        // From here on the scope is marked, not selected.
        if let scope { keepingSelection { editor?.textView.setSelectedRange(NSRange(location: scope.location, length: 0)) } }
        searchAnew()
    }

    // MARK: Going from match to match

    /// The first match that starts at `location` or behind it.
    private func index(from location: Int) -> Int { matches.partitioningIndex { $0.location >= location } }

    /// Goes to a match and around at the ends of the text. A step forward
    /// leaves a match that starts at the caret: that is where the caret was
    /// put for the current match, also by a bar that has been closed since.
    func go(_ step: Step) {
        guard !isSearching else { return next = step }
        next = nil
        replaced = nil
        if step != .here { givesSelectionBack = false }
        guard let editor, !matches.isEmpty else { return show(announcing: true) }
        editor.textView.endComposition()
        let caret = editor.textView.selectedRange().location, here = index(from: caret)
        let isThere = here < matches.count && matches[here].location == caret
        let wanted = switch step {
        case .here: here
        case .forward: isThere ? here + 1 : here
        case .back: here - 1
        }
        let index = (wanted + matches.count) % matches.count
        current = index
        // Not selected: Run sends only the selection when there is one.
        keepingSelection { editor.putCaret(at: matches[index].location, showing: matches[index].length) }
        show(announcing: true)
    }

    // MARK: Replacing

    func replacementChanged() { last.replacement = bar.replacement }

    /// Replaces the current match and goes to the next one.
    func replace() {
        // An input method that still composes a word would go on with it at
        // a place that has moved.
        editor?.textView.endComposition()
        givesSelectionBack = false
        guard let editor, let current else { return go(.here) }
        let place = matches[current]
        guard let new = try? query.replacement(at: place, in: editor.textView.string, with: bar.replacement) else {
            next = .here
            return search()
        }
        editor.textView.replace(place, with: new, caret: place.location + (new as NSString).length)
        // The matches behind it have moved with the edit, so there is no need
        // to wait for the search that the edit has started.
        if !matches.isEmpty {
            let index = self.index(from: place.location + (new as NSString).length) % matches.count
            self.current = index
            editor.putCaret(at: matches[index].location, showing: matches[index].length)
        }
        show(announcing: true)
    }

    /// Puts the text together off the main thread and into the editor in one
    /// piece, which makes it one step of undo however many places there are.
    func replaceAll() {
        guard let editor, !query.text.isEmpty else { return }
        editor.textView.endComposition()
        let query = query, scope = scope, replacement = bar.replacement, limit = limit
        stop()
        givesSelectionBack = false
        run({ text in Result { try query.replacingAll(in: text, within: scope, with: replacement, limit: limit) } }) { finder, result in
            guard case .success(let new?) = result else { return finder.search() }
            finder.editor?.textView.replace(new.range, with: new.text, caret: new.range.location)
            finder.current = nil
            finder.replaced = new.count
            finder.show(announcing: true)
        }
    }

    // MARK: Showing

    private var status: String {
        if query.text.isEmpty { return "" }
        if isSlow { return L("Searching…") }
        if let failure { return failure }
        if let replaced { return replaced == 1 ? L("1 replaced") : L("\(replaced) replaced") }
        if matches.isEmpty { return isSearching ? "" : L("No matches") }
        if let current { return L("\((current + 1).formatted()) of \(matches.count.formatted())") }
        return matches.count == 1 ? L("1 match") : L("\(matches.count.formatted()) matches")
    }

    private func show(announcing: Bool = false) {
        let isNews = bar.show(status, isInvalid: failure != nil && !isSlow, canStep: !matches.isEmpty)
        editor?.updateLines()
        // The keyboard stays in the bar, so VoiceOver says nothing by itself.
        if announcing || isNews && matches.isEmpty, !status.isEmpty { NSAccessibility.announce(status) }
    }

    /// The matches that can be on screen are drawn between `first` and
    /// `last`, places in the text.
    func highlights(from first: Int, to last: Int) -> [(place: NSRange, kind: FindHighlight.Kind)] {
        let start = matches.partitioningIndex { $0.upperBound >= first }, end = max(start, index(from: last))
        var found: [(place: NSRange, kind: FindHighlight.Kind)] = scope.map { [($0, .scope)] } ?? []
        for index in start..<end { found.append((matches[index], index == current ? .current : .match)) }
        return found
    }
}

/// A place in the text that is marked behind it, one for each row.
struct FindHighlight: Equatable {
    enum Kind { case scope, match, current }
    let frame: NSRect
    let kind: Kind

    /// The current match has an outline too: the color alone would not tell
    /// it from the others for everybody.
    func draw() {
        if kind == .scope {
            EditorColors.findScope.setFill()
            return frame.fill(using: .sourceOver)
        }
        let isStrong = kind == .current
        let shape = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 1), xRadius: 2, yRadius: 2)
        (isStrong ? EditorColors.currentMatch : EditorColors.match).setFill()
        shape.fill()
        guard isStrong else { return }
        NSColor.labelColor.setStroke()
        shape.lineWidth = 1
        shape.stroke()
    }
}
