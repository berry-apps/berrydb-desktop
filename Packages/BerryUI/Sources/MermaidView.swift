import BerryDiagram
import PDFKit
import SwiftUI

/// A ```mermaid diagram in a chat reply. The diagram is drawn once by the
/// shared `MermaidRenderer` and shown as a vector image, so a transcript
/// with many diagrams holds no web view of its own and never parses
/// mermaid.min.js again for a diagram it has already drawn.
///
/// The block is only created for a closed fence (`ChatMarkdown`), so a
/// diagram still streaming shows as code and is drawn once it is complete.
struct MermaidBlock: View {
    let source: String
    /// Opens this diagram as its own workspace tab, where it can be zoomed.
    var onOpenInTab: (String) -> Void = { _ in }
    /// Called when the drawing arrives and the block's height changes, so a
    /// transcript pinned to its bottom can follow: nothing else the
    /// transcript watches changes when a diagram finishes drawing.
    var onHeightChange: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme
    /// Bumped when a drawing arrives or "Render Again" asks for one, so the
    /// body reads the renderer's cache again.
    @State private var generation = 0

    static let placeholderHeight: CGFloat = 44

    var body: some View {
        let isDark = colorScheme == .dark
        let renderer = MermaidRenderer.shared
        let result = renderer.cachedResult(source: source, isDark: isDark)
        content(result, isDark: isDark)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            // Copy + open-in-tab (top-right), matching code/table blocks.
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 2) {
                    Button { onOpenInTab(source) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.borderless)
                    .focusEffectDisabled()
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .iconName(L("Open in Tab"))

                    CopyButton(text: source, help: L("Copy diagram source"))
                }
                .padding(6)
            }
            .task(id: MermaidRenderRequest(source: source, isDark: isDark, generation: generation, isKept: result != nil)) {
                guard renderer.cachedResult(source: source, isDark: isDark) == nil else { return }
                _ = await renderer.result(source: source, isDark: isDark)
                generation += 1
                onHeightChange()
            }
    }

    @ViewBuilder
    private func content(_ result: Result<MermaidRendering, MermaidRenderError>?, isDark: Bool) -> some View {
        switch result {
        case .success(let rendering):
            if let image = MermaidRenderer.shared.image(source: source, isDark: isDark) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(rendering.size, contentMode: .fit)
                    // A small diagram keeps its own size; a wide one shrinks
                    // to the bubble, as Mermaid's own `useMaxWidth` did.
                    .frame(maxWidth: rendering.size.width)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(L("Diagram: \(rendering.diagramType)"))
            }
        case .failure(let error):
            MermaidErrorView(error: error) {
                MermaidRenderer.shared.forget(source: source, isDark: isDark)
                generation += 1
            }
            .padding(8)
            .padding(.trailing, 48)
        case nil:
            Color.clear.frame(height: Self.placeholderHeight)
        }
    }
}

/// What a diagram view's render task depends on. `isKept` is whether the
/// renderer's bounded cache still holds the drawing when the body runs: the
/// cache is not observed, so a drawing it dropped while the view was on
/// screen changes the identity here and starts the task again, instead of
/// leaving the view on its placeholder.
private struct MermaidRenderRequest: Equatable {
    var source: String
    var isDark: Bool
    var generation: Int
    var isKept: Bool
}

/// A diagram that could not be drawn: the reason as plain text, never as
/// markup, and a button that draws it again.
struct MermaidErrorView: View {
    let error: MermaidRenderError
    let renderAgain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(error.message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Render Again"), action: renderAgain)
                .controlSize(.small)
        }
    }
}

/// A chat-rendered diagram opened into its own tab (`WorkspaceViewModel
/// .openMermaidDiagram`, `WorkspaceTab.mermaidDiagram`): the vector drawing
/// in a `PDFView`, with native zoom, pinch and scrolling.
///
/// The tab always shows the light theme. `PDFView` paints every page on
/// white paper whatever the appearance (measured on macOS 27: a transparent
/// page of the dark theme showed white under its light text and lines), so
/// the tab presents the diagram as a document page, the way Preview shows a
/// PDF in dark mode.
struct MermaidTabView: View {
    let source: String
    let title: String
    @State var exporter = DiagramExporter()
    var pasteboard = NSPasteboard.general
    /// How long a checkmark stands in place of a button's symbol.
    var pause: @MainActor () async -> Void = { try? await Task.sleep(nanoseconds: 1_400_000_000) }
    /// The checkmark is nothing that VoiceOver reads.
    var announce: @MainActor (String) -> Void = { NSAccessibility.announce($0) }
    private let isDark = false
    @State private var zoom: Double = 1
    @State private var generation = 0
    /// For a moment, in place of the button's own symbol.
    @State private var done: Action?

    private enum Action { case copy, export }

    static let minZoom = 0.1
    static let maxZoom = 5.0
    // Multiplicative rather than additive: an additive step that felt right
    // at a 50-300% range would be a huge jump near the 10% floor and barely
    // perceptible near the 500% ceiling.
    private static let stepFactor = 1.25

    var body: some View {
        let result = MermaidRenderer.shared.cachedResult(source: source, isDark: isDark)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Spacer()
                Button { zoom = max(Self.minZoom, zoom / Self.stepFactor) } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(IconButtonStyle())
                .disabled(zoom <= Self.minZoom)
                .iconName(L("Zoom Out"))

                Text(verbatim: "\(Int((zoom * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .frame(minWidth: 36)

                Button { zoom = min(Self.maxZoom, zoom * Self.stepFactor) } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(IconButtonStyle())
                .disabled(zoom >= Self.maxZoom)
                .iconName(L("Zoom In"))

                Divider().frame(height: 14).padding(.horizontal, 2)

                Button { zoom = 1 } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(IconButtonStyle())
                .disabled(zoom == 1)
                .iconName(L("Reset Zoom"))

                Divider().frame(height: 14).padding(.horizontal, 2)

                CopyButton(text: source, help: L("Copy diagram source"))
                Button(action: copyPicture) { Image(systemName: done == .copy ? "checkmark" : "photo.on.rectangle") }
                    .buttonStyle(IconButtonStyle())
                    .iconName(L("Copy as Picture"))
                    .disabled(rendering == nil)
                DiagramExportButton(showsLabel: false, isDone: done == .export, onExport: export) {
                    rendering.map { exporter.promise(of: DiagramFileContent(picture: $0.picture), named: title) }
                }
                .disabled(rendering == nil || exporter.isBusy)
                DiagramPrintButton(showsLabel: false) {
                    guard let picture = rendering?.picture else { return }
                    let window = DiagramPrint.window
                    Task { await exporter.print(picture, named: title, on: window) }
                }
                .disabled(rendering == nil || exporter.isBusy)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            Group {
                switch result {
                case .success(let rendering):
                    MermaidPDFView(pdf: rendering.pdf, zoom: $zoom)
                case .failure(let error):
                    MermaidErrorView(error: error) {
                        MermaidRenderer.shared.forget(source: source, isDark: isDark)
                        generation += 1
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case nil:
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .exportNotice(of: exporter)
        .task(id: MermaidRenderRequest(source: source, isDark: isDark, generation: generation, isKept: result != nil)) {
            guard MermaidRenderer.shared.cachedResult(source: source, isDark: isDark) == nil else { return }
            _ = await MermaidRenderer.shared.result(source: source, isDark: isDark)
            generation += 1
        }
    }

    private var rendering: MermaidRendering? { try? MermaidRenderer.shared.cachedResult(source: source, isDark: isDark)?.get() }

    private func export() {
        guard let picture = rendering?.picture else { return }
        Task {
            guard let file = await exporter.save([DiagramFileContent(picture: picture)], named: title) else { return }
            announce(DiagramText.saved(file))
            await confirm(.export)
        }
    }

    private func copyPicture() {
        guard let picture = rendering?.picture else { return }
        Task {
            DiagramExporter.put(await Self.copy(picture), on: pasteboard)
            await confirm(.copy)
        }
    }

    private func confirm(_ action: Action) async {
        done = action
        await pause()
        if done == action { done = nil }
    }

    /// Off the main actor: a large picture takes a while.
    private nonisolated static func copy(_ picture: DiagramPicture) async -> DiagramTabState.Picture { picture.copy() }
}

/// Shows one diagram PDF. The zoom is the view's own `scaleFactor`, kept in
/// step with the tab's buttons in both directions: a pinch or a scroll-wheel
/// zoom posts `PDFViewScaleChanged`, which updates the binding.
struct MermaidPDFView: NSViewRepresentable {
    let pdf: Data
    @Binding var zoom: Double

    func makeCoordinator() -> Coordinator { Coordinator(zoom: $zoom) }

    func makeNSView(context: Context) -> PDFView {
        let view = FittingPDFView()
        view.autoScales = false
        view.displayMode = .singlePage
        view.displaysPageBreaks = false
        view.pageShadowsEnabled = false
        view.backgroundColor = .clear
        view.minScaleFactor = MermaidTabView.minZoom
        view.maxScaleFactor = MermaidTabView.maxZoom
        view.delegate = context.coordinator
        view.document = Self.document(pdf)
        context.coordinator.pdf = pdf
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        context.coordinator.zoom = $zoom
        if context.coordinator.pdf != pdf {
            context.coordinator.pdf = pdf
            view.document = Self.document(pdf)
            (view as? FittingPDFView)?.fitted = false
            view.needsLayout = true
            return
        }
        guard (view as? FittingPDFView)?.fitted != false else { return }
        if abs(view.scaleFactor - zoom) > 0.0001 {
            view.scaleFactor = zoom
        }
    }

    /// The document without its link annotations. A label link or a
    /// `click … href` becomes a link in the PDF, and its URL comes from the
    /// diagram source, which came from model output; it is not opened.
    static func document(_ pdf: Data) -> PDFDocument? {
        guard let document = PDFDocument(data: pdf) else { return nil }
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations where annotation.type == "Link" {
                page.removeAnnotation(annotation)
            }
        }
        return document
    }

    /// Sets the first zoom once the view has a size, which `updateNSView`
    /// may never see: SwiftUI sizes the view after its last update. A
    /// diagram larger than the pane starts zoomed out to fit it; a smaller
    /// one keeps its own size instead of being enlarged. Setting the scale
    /// posts `PDFViewScaleChanged`, which carries it to the tab's label.
    final class FittingPDFView: PDFView {
        var fitted = false

        override func layout() {
            super.layout()
            guard !fitted, document != nil, bounds.width > 0, bounds.height > 0 else { return }
            fitted = true
            scaleFactor = min(1, max(CGFloat(MermaidTabView.minZoom), scaleFactorForSizeToFit))
        }
    }

    @MainActor
    final class Coordinator: NSObject, PDFViewDelegate {
        var zoom: Binding<Double>
        var pdf: Data?

        init(zoom: Binding<Double>) { self.zoom = zoom }

        /// A selector observer, which Foundation removes when the
        /// coordinator is released.
        func observe(_ view: PDFView) {
            NotificationCenter.default.addObserver(
                self, selector: #selector(scaleChanged(_:)), name: .PDFViewScaleChanged, object: view
            )
        }

        @objc private func scaleChanged(_ notification: Notification) {
            guard let view = notification.object as? PDFView else { return }
            let scale = Double(view.scaleFactor)
            if abs(scale - zoom.wrappedValue) > 0.0001 { zoom.wrappedValue = scale }
        }

        /// A second guard after `document(_:)`: a link that survived is not
        /// followed either.
        nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
    }
}
