import AppKit
import BerryDiagram
import SwiftUI

/// The save panel with the choices for a diagram below it.
@MainActor
final class DiagramExportPanel: NSObject, NSOpenSavePanelDelegate {
    private let options: DiagramExportOptions

    private init(_ options: DiagramExportOptions) { self.options = options }

    /// - Returns: nil when the person cancels.
    static func choose(_ options: DiagramExportOptions, named name: String) async -> URL? {
        let panel = NSSavePanel()
        let delegate = DiagramExportPanel(options)
        panel.delegate = delegate
        panel.prompt = L("Export")
        // The name of a table comes from the server.
        panel.nameFieldStringValue = "\(safeFileComponent(name)).\(options.format.fileExtension)"
        panel.allowedContentTypes = [options.format.type]
        let accessory = NSHostingView(rootView: DiagramExportChoices(options: options) { [weak panel] in
            // The panel changes the extension of the name with it.
            panel?.allowedContentTypes = [$0.type]
        })
        accessory.frame.size = accessory.fittingSize
        panel.accessoryView = accessory
        let answer = if let window = NSApp.keyWindow { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return withExtendedLifetime(delegate) { answer == .OK ? panel.url : nil }
    }

    /// Keeps the panel open, and says why.
    func panel(_ sender: Any, validate url: URL) throws {
        guard let problem = options.problem else { return }
        throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError + 1, userInfo: [NSLocalizedDescriptionKey: problem])
    }
}

struct DiagramExportChoices: View {
    static let width: CGFloat = 480

    @Bindable var options: DiagramExportOptions
    let onFormat: (DiagramFileFormat) -> Void

    var body: some View {
        Form {
            Picker(L("Format:"), selection: $options.format) {
                ForEach(options.formats, id: \.self) { Text(verbatim: $0.title).tag($0) }
            }
            if options.contents.count > 1 {
                Picker(L("Tables:"), selection: $options.part) {
                    ForEach(options.contents.indices, id: \.self) { Text(verbatim: options.contents[$0].title).tag($0) }
                }
            }
            // Something is always in this row, or the panel would have to
            // change its size.
            if options.format == .png {
                Picker(L("Size:"), selection: $options.scale) {
                    ForEach(DiagramExportOptions.scales, id: \.self) { scale in
                        Text(verbatim: "\(scale)x  ·  " + DiagramText.pixels(options.content.picture.pixels(scale: CGFloat(scale)))).tag(scale)
                    }
                }
            } else {
                LabeledContent("") { Text(verbatim: options.format.purpose).font(.callout).foregroundStyle(.secondary) }
                    .frame(minHeight: 22)
            }
        }
        // At the edge, or the rows move sideways with each choice.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .safeAreaInset(edge: .bottom, spacing: 8) { note }
        .frame(width: Self.width)
        .onChange(of: options.format) { onFormat(options.format) }
    }

    private var note: some View {
        // The panel keeps its size, so a long list of what is left out scrolls.
        ScrollView {
            Group {
                if let problem = options.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.primary, .orange)
                } else if let note = options.note {
                    Label(note, systemImage: "info.circle").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 64)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }
}
