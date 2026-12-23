import AppKit
import SwiftUI

/// The licenses of the third-party software in the app, in a window of its
/// own: the Help menu opens it also when no workspace window is in front, and
/// a long license can stay open beside the work.
public struct AcknowledgementsView: View {
    /// The `id` of the window's scene, for `openWindow(id:)`.
    public static let windowID = "acknowledgements"

    @StateObject private var model: AcknowledgementsViewModel
    @FocusState private var searchFocused: Bool

    public init() {
        self.init(model: AcknowledgementsViewModel())
    }

    init(model: @autoclosure @escaping () -> AcknowledgementsViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    public var body: some View {
        content
            .navigationTitle(L("Acknowledgements"))
            .frame(minWidth: 640, idealWidth: 900, minHeight: 360, idealHeight: 600)
            .task { await model.load() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            ProgressView(L("Loading…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .available:
            NavigationSplitView {
                sidebar
                    .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 400)
            } detail: {
                detail
            }
        case .unavailable:
            ContentUnavailableView {
                Label(L("Acknowledgements Not Available"), systemImage: "doc.text")
            } description: {
                Text(L("This copy of BerryDB carries no list of the third-party software in it. The list is also published with the source code."))
            } actions: {
                Link(L("View on GitHub"), destination: BerryLinks.thirdPartyNotices)
            }
        }
    }

    // MARK: - List

    private var sidebar: some View {
        List(model.matches, selection: $model.selection) { item in
            AcknowledgementRow(item: item)
        }
        .overlay {
            if model.matches.isEmpty {
                ContentUnavailableView(L("No matches"), systemImage: "magnifyingglass")
            }
        }
        .searchable(text: $model.search, placement: .sidebar, prompt: L("Search by name or license"))
        .searchFocused($searchFocused)
        .background {
            Button(L("Search")) { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let item = model.selectedItem {
            AcknowledgementDetail(item: item, texts: model.texts)
                // A new identity per component, so each opens at its top.
                .id(item.id)
                .task(id: item.id) { await model.loadTexts() }
        } else {
            ContentUnavailableView(L("Select a component"), systemImage: "doc.text")
        }
    }
}

private struct AcknowledgementRow: View {
    let item: AcknowledgementsViewModel.Item

    private var summary: String {
        [item.component.version, item.component.spdx, item.parentName.map { L("in \($0)") }]
            .compactMap(\.self)
            .joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.component.name)
                .lineLimit(1)
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .help("\(item.component.name)\n\(summary)")
        .accessibilityElement(children: .combine)
    }
}

private struct AcknowledgementDetail: View {
    let item: AcknowledgementsViewModel.Item
    let texts: [AcknowledgementsViewModel.LoadedText]?

    /// Where the scroll view stands, for the keys that move it.
    private struct Extent: Equatable {
        var offset: CGFloat = 0
        var page: CGFloat = 0
        var end: CGFloat = 0
    }

    @State private var position = ScrollPosition(edge: .top)
    @State private var extent = Extent()

    private var component: AcknowledgementsIndex.Component { item.component }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BerryTheme.Space.lg) {
                Text(component.name)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                facts
                Divider()
                // No spinner until they are read: that takes a few
                // milliseconds, and it would flash at every row.
                if let texts {
                    ForEach(texts.indices, id: \.self) { text(texts[$0]) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(BerryTheme.Space.xl)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: Extent.self) { geometry in
            let page = geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
            return Extent(
                offset: geometry.contentOffset.y + geometry.contentInsets.top,
                page: page,
                end: max(0, geometry.contentSize.height - page))
        } action: { _, new in
            extent = new
        }
        // Focusable so that a license can be read without a pointer. Like
        // other scrolling text, it draws no focus ring.
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(
            keys: [.upArrow, .downArrow, .pageUp, .pageDown, .home, .end, .space], phases: [.down, .repeat]
        ) { scroll($0) }
    }

    private func scroll(_ press: KeyPress) -> KeyPress.Result {
        let line: CGFloat = 40
        // A page keeps some lines of the one before in view.
        let page = max(line, extent.page - line)
        let target: CGFloat
        switch press.key {
        case .upArrow: target = extent.offset - line
        case .downArrow: target = extent.offset + line
        case .pageUp: target = extent.offset - page
        case .pageDown: target = extent.offset + page
        case .space: target = extent.offset + (press.modifiers.contains(.shift) ? -page : page)
        case .home: target = 0
        case .end: target = extent.end
        default: return .ignored
        }
        position.scrollTo(y: min(max(0, target), extent.end))
        return .handled
    }

    private var facts: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: BerryTheme.Space.md, verticalSpacing: BerryTheme.Space.xs) {
            if let version = component.version ?? component.revision {
                fact(L("Version"), version)
            }
            fact(L("License"), component.spdx)
            if let parentName = item.parentName {
                fact(L("Contained in"), parentName)
            }
            fact(L("Project"), component.url)
            if let upstream = component.upstream {
                fact(L("Forked from"), upstream)
            }
            if let sourceOffer = component.sourceOffer {
                fact(L("Source code"), sourceOffer)
            }
            if let copyright = component.copyright, !copyright.isEmpty {
                fact(L("Copyright"), copyright.joined(separator: "\n"))
            }
        }
        .font(.callout)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            if let url = webAddress(value) {
                Link(value, destination: url)
                    .multilineTextAlignment(.leading)
            } else {
                Text(value)
                    .textSelection(.enabled)
            }
        }
    }

    private func webAddress(_ value: String) -> URL? {
        guard value.hasPrefix("https://") else { return nil }
        return URL(string: value)
    }

    @ViewBuilder
    private func text(_ text: AcknowledgementsViewModel.LoadedText) -> some View {
        Text(text.role == "notice" ? L("Notice") : L("License"))
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
        if let content = text.content {
            LicenseTextView(text: content)
                .accessibilityLabel(text.role == "notice" ? L("Notice") : L("License"))
        } else {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Text(L("This text could not be read from the app."))
                    .foregroundStyle(.secondary)
                Link(L("View on GitHub"), destination: BerryLinks.thirdPartyNotices)
            }
        }
    }
}

/// A license text, shown as it is and laid out at its full height, so that it
/// scrolls with what is above it.
///
/// An `NSTextView` and not a selectable `Text`: moving through the list one
/// row at a time, the longest pause of the main thread was over 240 ms with
/// `Text` and under 90 ms with this view (every component of the direct
/// download, optimized build, macOS 27.3). Accessibility gets a text area
/// with lines, not one long label.
struct LicenseTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSTextView {
        // TextKit 1, whose layout manager gives the height of the whole text.
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.font = .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .regular)
        view.textColor = .labelColor
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        if view.string != text { view.string = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite,
              let container = nsView.textContainer, let layout = nsView.layoutManager
        else { return nil }
        container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: layout.usedRect(for: container).height.rounded(.up))
    }
}
