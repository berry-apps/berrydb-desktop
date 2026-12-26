import AppKit
import BerryDiagram
import SwiftUI

/// A picture on its way to another app, as a file that is made once the app
/// says where it goes. The data itself is not offered: AppKit asks for it on
/// the main thread, and a large diagram takes seconds to draw.
final class DiagramFilePromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    let fileName: String
    private let content: DiagramFileContent
    private let format: DiagramFileFormat
    private let scale: Int
    private let onFailure: @MainActor @Sendable (_ file: String, _ error: any Error) -> Void

    init(
        _ content: DiagramFileContent, as format: DiagramFileFormat, scale: Int, named name: String,
        onFailure: @escaping @MainActor @Sendable (_ file: String, _ error: any Error) -> Void
    ) {
        self.content = content
        self.format = format
        self.scale = scale
        self.onFailure = onFailure
        fileName = format.fileName(name)
        super.init()
        fileType = format.type.identifier
        delegate = self
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { fileName }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping ((any Error)?) -> Void
    ) {
        do {
            try DiagramFileContent.write(content.data(as: format, scale: scale), to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
            let (onFailure, file) = (onFailure, url.lastPathComponent)
            DispatchQueue.main.async { onFailure(file, error) }
        }
    }

    /// What is under the pointer. Not the diagram, which would be drawn first.
    var icon: NSImage { NSWorkspace.shared.icon(for: format.type) }
}

/// Saves the diagram when it is clicked, and can be dragged to another app.
struct DiagramExportButton: View {
    let showsLabel: Bool
    /// For a moment after a save, where no text says so.
    var isDone = false
    let onExport: () -> Void
    let promise: () -> DiagramFilePromise?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: onExport) { Label(L("Export…"), systemImage: isDone ? "checkmark" : "square.and.arrow.up") }
            .buttonStyle(IconButtonStyle(showsLabel: showsLabel))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabel))
            .overlay { if isEnabled { DiagramDragArea(onClick: onExport, promise: promise) } }
            .help(L("Save as a picture or as text. Drag this button to the Finder or into an email to take the picture along."))
    }
}

struct DiagramPrintButton: View {
    let showsLabel: Bool
    let onPrint: () -> Void

    var body: some View {
        Button(action: onPrint) { Label(L("Print…"), systemImage: "printer") }
            .buttonStyle(IconButtonStyle(showsLabel: showsLabel))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabel))
            .help(L("Print the whole diagram on one page"))
    }
}

extension View {
    /// Says why a diagram was not saved, or what the file lacks.
    func exportNotice(of exporter: DiagramExporter) -> some View {
        alert(
            exporter.notice?.title ?? "", isPresented: Binding(get: { exporter.notice != nil }, set: { if !$0 { exporter.notice = nil } }),
            presenting: exporter.notice, actions: { _ in Button(L("OK")) {} }, message: { Text(verbatim: $0.detail) }
        )
    }
}

/// Lies over a button: a click is one of the button, and a drag takes the
/// picture along.
struct DiagramDragArea: NSViewRepresentable {
    let onClick: () -> Void
    /// Nil while there is nothing to take.
    let promise: () -> DiagramFilePromise?

    func makeNSView(context: Context) -> DiagramDragView { DiagramDragView() }

    func updateNSView(_ view: DiagramDragView, context: Context) {
        view.onClick = onClick
        view.promise = promise
    }
}

final class DiagramDragView: NSView, NSDraggingSource {
    private static let iconSize = CGSize(width: 64, height: 64)

    var onClick: () -> Void = {}
    var promise: () -> DiagramFilePromise? = { nil }
    private var pressed: NSEvent?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { pressed = event }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressed else { return }
        // A click can slip a little.
        guard hypot(event.locationInWindow.x - start.locationInWindow.x, event.locationInWindow.y - start.locationInWindow.y) >= 4 else { return }
        pressed = nil
        guard let promise = self.promise() else { return }
        let item = NSDraggingItem(pasteboardWriter: promise)
        let place = convert(start.locationInWindow, from: nil)
        let corner = CGPoint(x: place.x - Self.iconSize.width / 2, y: place.y - Self.iconSize.height / 2)
        item.setDraggingFrame(CGRect(origin: corner, size: Self.iconSize), contents: promise.icon)
        beginDraggingSession(with: [item], event: start, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if pressed != nil, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
        pressed = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Not into this app: an editor would take the name of the file.
        context == .outsideApplication ? .copy : []
    }
}
