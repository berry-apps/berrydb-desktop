import AppKit
import BerryDiagram
import SwiftUI

/// The save panel with the choices for a diagram below it.
@MainActor
final class DiagramExportPanel: NSObject, NSOpenSavePanelDelegate {
    private let options: DiagramExportOptions

    init(_ options: DiagramExportOptions) { self.options = options }

    /// - Returns: nil when the person cancels.
    static func choose(_ options: DiagramExportOptions, named name: String) async -> URL? {
        let panel = NSSavePanel()
        let delegate = DiagramExportPanel(options)
        panel.delegate = delegate
        panel.prompt = L("Export")
        panel.nameFieldStringValue = options.format.fileName(name)
        panel.allowedContentTypes = [options.format.type]
        let accessory = NSHostingView(rootView: DiagramExportChoices(options: options) { [weak panel] in
            // The panel does not change the name with the types.
            guard let panel else { return }
            panel.allowedContentTypes = [$0.type]
            panel.nameFieldStringValue = Self.name(panel.nameFieldStringValue, as: $0)
        })
        accessory.frame.size = accessory.fittingSize
        panel.accessoryView = accessory
        let answer = if let window = NSApp.keyWindow { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return withExtendedLifetime(delegate) { answer == .OK ? panel.url : nil }
    }

    /// Keeps the panel open, and says why.
    func panel(_ sender: Any, validate url: URL) throws {
        if let problem = options.problem { throw DiagramExportError.refused(problem) }
    }

    /// The name with the extension of `format` in place of another one's.
    static func name(_ typed: String, as format: DiagramFileFormat) -> String {
        let name = typed as NSString
        let hasExtension = DiagramFileFormat.allCases.contains { $0.fileExtension == name.pathExtension.lowercased() }
        return "\(hasExtension ? name.deletingPathExtension : typed).\(format.fileExtension)"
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
            if options.contents.contains(where: { !$0.declared.isEmpty }) {
                Toggle(L("Include likely relationships"), isOn: $options.includesLikely).disabled(!options.canIncludeLikely)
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
        // Four lines are whole at 68 points; at 64 the tails of the letters
        // of the fourth were cut off.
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
        .frame(height: 68)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }
}
