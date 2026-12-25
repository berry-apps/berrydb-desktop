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

    /// Asks for the printer and the paper.
    static func run(_ operation: NSPrintOperation) {
        guard let window = NSApp.keyWindow else {
            operation.run()
            return
        }
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}
