import AppKit
import PDFKit

/// Prints a diagram on one page, as its PDF shows it: on white, whatever the
/// app looks like.
@MainActor
enum DiagramPrint {
    /// The page lies or stands as the diagram does. A diagram larger than the
    /// paper is made smaller, and a small one is not blown up.
    static func operation(for pdf: Data, named name: String) -> NSPrintOperation? {
        // A copy, or the next diagram would start with the page of this one.
        guard let info = NSPrintInfo.shared.copy() as? NSPrintInfo, let document = PDFDocument(data: pdf),
              let page = document.page(at: 0) else { return nil }
        let size = page.bounds(for: .mediaBox).size
        let isWide = size.width > size.height
        info.orientation = isWide ? .landscape : .portrait
        let operation = document.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: false)
        operation?.jobTitle = name
        operation?.printPanel.options.formUnion([.showsPaperSize, .showsOrientation])
        return operation
    }

    /// The window a person works in. Read at the click: while a large diagram
    /// is made ready, they can go to another window or app.
    static var window: NSWindow? { NSApp?.keyWindow ?? NSApp?.mainWindow }

    /// Asks for the printer and the paper in a sheet, and returns once it is
    /// closed and the diagram is printed. Never without a window: the dialog
    /// would then hold all other work of the app.
    /// - Returns: false when the window is no longer on the screen.
    static func run(_ operation: NSPrintOperation, on window: NSWindow?) async -> Bool {
        guard let window, window.isVisible else { return false }
        let end = PrintEnd()
        await withCheckedContinuation { continuation in
            end.continuation = continuation
            operation.runModal(
                for: window, delegate: end, didRun: #selector(PrintEnd.printOperationDidRun(_:success:contextInfo:)), contextInfo: nil
            )
        }
        return true
    }
}

@MainActor
private final class PrintEnd: NSObject {
    var continuation: CheckedContinuation<Void, Never>?

    @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        continuation?.resume()
        continuation = nil
    }
}
