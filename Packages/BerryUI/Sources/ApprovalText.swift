import AppKit
import SwiftUI

/// The text a card asks about: a statement, the arguments of a tool or a
/// report. The box is low, so what does not fit is reached by scrolling both
/// ways, and the caption says how much there is.
struct ApprovalText: View {
    let text: String
    /// What else is known about the text, such as how many statements it has.
    var details: [String] = []
    /// Called with true once the last line and the end of the longest one have
    /// been in view, and with false before that when there is more than fits.
    var onReview: (Bool) -> Void = { _ in }

    static func caption(for text: String, details: [String]) -> String? {
        let lines = ObjectTabState.lines(in: text)
        let parts = (lines > 1 ? [ObjectText.lines(lines)] : []) + details
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if let caption = Self.caption(for: text, details: details) {
                Text(verbatim: caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ReviewedText(text: text, onReview: onReview)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

/// A text view and not a selectable `Text`: SwiftUI has no scroll bar that
/// stays in view where the system hides them, and does not say how far a
/// person has scrolled.
struct ReviewedText: NSViewRepresentable {
    static let mostLines = 8

    let text: String
    var onReview: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> ReviewBox { ReviewBox() }

    func updateNSView(_ box: ReviewBox, context: Context) {
        box.onReview = onReview
        box.show(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView box: ReviewBox, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: box.height(atWidth: width))
    }
}

final class ReviewBox: NSScrollView {
    /// Read-only, so Tab has no text to go into and moves the keyboard on.
    private final class ReadOnlyText: NSTextView {
        override func keyDown(with event: NSEvent) {
            guard event.charactersIgnoringModifiers == "\t" || event.charactersIgnoringModifiers == "\u{19}" else {
                return super.keyDown(with: event)
            }
            if event.modifierFlags.contains(.shift) {
                window?.selectKeyView(preceding: self)
            } else {
                window?.selectKeyView(following: self)
            }
        }
    }

    private static let font = NSFont.monospacedSystemFont(
        ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular
    )
    private static let inset = NSSize(width: 3, height: 8)

    let textView: NSTextView
    var onReview: (Bool) -> Void = { _ in }
    private(set) var isSeen = false
    private var reported: Bool?
    /// How far to the right and down the text has been in view.
    private var reached = CGSize.zero

    init() {
        // TextKit 1, whose layout manager gives the size of the whole text.
        textView = ReadOnlyText(usingTextLayoutManager: false)
        super.init(frame: .zero)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = Self.font
        textView.textColor = .labelColor
        textView.textContainerInset = Self.inset
        // Lines are not wrapped, as in the editor.
        let unlimited = CGFloat.greatestFiniteMagnitude
        textView.maxSize = NSSize(width: unlimited, height: unlimited)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.size = NSSize(width: unlimited, height: unlimited)
        documentView = textView
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = true
        // The bars show only where there is more, and stay there.
        autohidesScrollers = true
        scrollerStyle = .legacy
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ text: String) {
        guard textView.string != text else { return }
        textView.string = text
        if let container = textView.textContainer { textView.layoutManager?.ensureLayout(for: container) }
        textView.sizeToFit()
        (isSeen, reached, reported) = (false, .zero, nil)
        needsLayout = true
    }

    private var lineHeight: CGFloat { textView.layoutManager?.defaultLineHeight(for: Self.font) ?? 15 }

    /// All lines of a short text, and `mostLines` of a longer one.
    func height(atWidth width: CGFloat) -> CGFloat {
        let most = lineHeight * CGFloat(ReviewedText.mostLines) + 2 * Self.inset.height
        let height = max(min(textView.frame.height, most), lineHeight + 2 * Self.inset.height)
        let bar = textView.frame.width > width ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return (height + bar).rounded(.up)
    }

    override func layout() {
        super.layout()
        noteWhatIsInView()
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        noteWhatIsInView()
    }

    private func noteWhatIsInView() {
        guard !isSeen, !textView.string.isEmpty else { return }
        let shown = documentVisibleRect
        guard shown.width > 1, shown.height > 1 else { return }
        reached.width = max(reached.width, shown.maxX)
        reached.height = max(reached.height, shown.maxY)
        isSeen = reached.width >= textView.frame.width - 1 && reached.height >= textView.frame.height - 1
        // SwiftUI may be in the middle of an update of its views, and a first
        // layout can be smaller than the last, so the report comes afterwards.
        DispatchQueue.main.async { [weak self] in self?.report() }
    }

    private func report() {
        guard reported != isSeen else { return }
        reported = isSeen
        onReview(isSeen)
    }
}
