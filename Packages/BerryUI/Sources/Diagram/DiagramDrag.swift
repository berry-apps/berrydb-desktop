import AppKit
import BerryDiagram
import SwiftUI

/// A picture on its way to another app. The Finder and mail programs take the
/// file, which is written where they say; an app that shows pictures takes
/// the data.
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
        fileName = "\(safeFileComponent(name)).\(format.fileExtension)"
        super.init()
        fileType = format.type.identifier
        delegate = self
    }

    // MARK: The file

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

    // MARK: The data

    private static let pictures: [NSPasteboard.PasteboardType] = [.pdf, .png]

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + Self.pictures
    }

    /// Drawn only when an app asks for it.
    override func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        Self.pictures.contains(type) ? .promised : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .pdf: content.picture.pdf()
        case .png: content.picture.png()
        default: super.pasteboardPropertyList(forType: type)
        }
    }
}

/// Saves the diagram when it is clicked, and can be dragged to another app.
struct DiagramExportButton: View {
    let showsLabel: Bool
    let onExport: () -> Void
    let promise: () -> DiagramFilePromise?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: onExport) { Label(L("Export…"), systemImage: "square.and.arrow.up") }
            .buttonStyle(IconButtonStyle(showsLabel: showsLabel))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsLabel))
            .overlay { if isEnabled { DiagramDragArea(onClick: onExport, promise: promise) } }
            .help(L("Save as a picture or as text. Drag this button to the Finder or into a document to take the picture along."))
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
    /// The longest side of the picture under the pointer.
    private static let previewSide: CGFloat = 180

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
        let image = promise.preview(longestSide: Self.previewSide)
        let place = convert(start.locationInWindow, from: nil)
        let size = image?.size ?? CGSize(width: 32, height: 32)
        item.setDraggingFrame(CGRect(x: place.x - 12, y: place.y - size.height + 12, width: size.width, height: size.height), contents: image)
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

extension DiagramFilePromise {
    @MainActor
    func preview(longestSide: CGFloat) -> NSImage? {
        let size = content.picture.size
        let scale = min(1, longestSide / max(size.width, size.height))
        // Twice the pixels, for a sharp screen.
        guard let image = content.picture.image(scale: scale * 2) else { return nil }
        return NSImage(cgImage: image, size: CGSize(width: size.width * scale, height: size.height * scale))
    }
}
