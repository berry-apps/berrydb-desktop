import BerryDiagram
import Foundation
import Observation
import UniformTypeIdentifiers

/// What a diagram can be saved as, in the order of the dialog.
enum DiagramFileFormat: String, CaseIterable, Sendable {
    case png, pdf, svg, mermaid, dbml

    var title: String { self == .mermaid ? "Mermaid" : rawValue.uppercased() }
    var fileExtension: String { self == .mermaid ? "mmd" : rawValue }
    /// What it is good for.
    var purpose: String {
        switch self {
        case .png, .pdf, .svg: L("Sharp at any size, with text that can be searched")
        case .mermaid: L("Text that GitHub and GitLab draw in a README")
        case .dbml: L("Text for dbdiagram.io and other DBML tools")
        }
    }
    var type: UTType { UTType(filenameExtension: fileExtension) ?? .data }
}

/// A diagram, or a part of one, ready to be saved.
struct DiagramFileContent: Sendable {
    /// "All 12 tables", for the choice between several.
    var title = ""
    let picture: DiagramPicture
    var texts: [DiagramFileFormat: WrittenDiagram] = [:]

    var formats: [DiagramFileFormat] {
        [.png, .pdf] + (picture.hasSVG ? [.svg] : []) + DiagramFileFormat.allCases.filter { texts[$0] != nil }
    }

    func data(as format: DiagramFileFormat, scale: Int) throws -> Data {
        let data = switch format {
        case .png: picture.png(scale: CGFloat(scale))
        case .pdf: picture.pdf()
        case .svg: picture.svg().map { Data($0.utf8) }
        case .mermaid, .dbml: texts[format].map { Data($0.text.utf8) }
        }
        guard let data else { throw DiagramExportError.notDrawn }
        return data
    }

    /// The file appears once it is complete. One that cannot be written
    /// leaves nothing behind, and what was there before as it was.
    static func write(_ data: Data, to url: URL) throws { try data.write(to: url, options: .atomic) }
}

enum DiagramExportError: LocalizedError {
    case notDrawn

    var errorDescription: String? { L("There was not enough memory to draw the diagram.") }
}

/// What a person chooses in the dialog. The format and the size are there
/// again the next time.
@MainActor
@Observable
final class DiagramExportOptions {
    static let scales = 1...3
    private static let formatKey = "diagram.export.format", scaleKey = "diagram.export.scale"

    /// All of the diagram first.
    let contents: [DiagramFileContent]
    let formats: [DiagramFileFormat]
    var format: DiagramFileFormat
    var scale: Int
    /// The index in `contents`.
    var part = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(_ contents: [DiagramFileContent], defaults: UserDefaults = .standard) {
        self.contents = contents
        formats = contents[0].formats
        self.defaults = defaults
        let kept = defaults.string(forKey: Self.formatKey).flatMap(DiagramFileFormat.init)
        format = kept.flatMap { formats.contains($0) ? $0 : nil } ?? formats[0]
        let scale = defaults.integer(forKey: Self.scaleKey)
        self.scale = Self.scales.contains(scale) ? scale : 2
    }

    func keep() {
        defaults.set(format.rawValue, forKey: Self.formatKey)
        if format == .png { defaults.set(scale, forKey: Self.scaleKey) }
    }

    var content: DiagramFileContent { contents[part] }

    /// Why this cannot be saved, and what can be done instead.
    var problem: String? {
        guard format == .png, !content.picture.fits(scale: CGFloat(scale)) else { return nil }
        let size = DiagramText.pixels(content.picture.pixels(scale: CGFloat(scale)))
        if content.picture.fits(scale: 1) {
            return L("\(size) are too many for one picture. Choose a smaller size, or PDF, which is sharp at any size.")
        }
        return contents.count == 1 && !content.texts.isEmpty
            ? L("\(size) are too many for one picture. Choose PDF, which is sharp at any size, or select a table first to save only the tables around it.")
            : L("\(size) are too many for one picture. Choose PDF, which is sharp at any size.")
    }

    /// What is on the diagram and will not be in the file.
    var note: String? {
        let missing = content.texts[format].map { DiagramText.notIncluded($0.losses) } ?? []
        return missing.isEmpty ? nil : missing.joined(separator: " ")
    }
}

/// Saves diagrams: those of tables, and those that the assistant drew.
@MainActor
@Observable
final class DiagramExporter {
    struct Failure: Equatable {
        let title: String
        let reason: String
    }

    typealias Dialog = @MainActor (_ options: DiagramExportOptions, _ name: String) async -> URL?

    /// Stays until a person has read it.
    var failure: Failure?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let dialog: Dialog

    init(defaults: UserDefaults = .standard, dialog: @escaping Dialog = DiagramExportPanel.choose) {
        self.defaults = defaults
        self.dialog = dialog
    }

    /// Asks for the format and the place.
    /// - Returns: the name of the file. Nil when none was written.
    func save(_ contents: [DiagramFileContent], named name: String) async -> String? {
        let options = DiagramExportOptions(contents, defaults: defaults)
        guard let url = await dialog(options, name), options.problem == nil else { return nil }
        options.keep()
        do {
            try await Self.write(options.content, as: options.format, scale: options.scale, to: url)
            return url.lastPathComponent
        } catch {
            if !(error is CancellationError) { fail(url.lastPathComponent, error) }
            return nil
        }
    }

    /// Off the main actor: a large picture takes a while.
    private nonisolated static func write(
        _ content: DiagramFileContent, as format: DiagramFileFormat, scale: Int, to url: URL
    ) async throws {
        let data = try content.data(as: format, scale: scale)
        try Task.checkCancellation()
        try DiagramFileContent.write(data, to: url)
    }

    private func fail(_ file: String, _ error: any Error) {
        failure = Failure(title: L("“\(file)” was not saved."), reason: error.localizedDescription)
    }

    /// The picture for another app to take: in the format that was saved
    /// last, unless that is a text or a PNG too large to make.
    func promise(of content: DiagramFileContent, named name: String) -> DiagramFilePromise {
        let options = DiagramExportOptions([DiagramFileContent(picture: content.picture)], defaults: defaults)
        return DiagramFilePromise(
            content, as: options.problem == nil ? options.format : .pdf, scale: options.scale, named: name
        ) { [weak self] in self?.fail($0, $1) }
    }
}
