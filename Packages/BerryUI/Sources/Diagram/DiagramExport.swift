import AppKit
import BerryCore
import BerryDiagram
import BerryDriverKit
import Observation
import UniformTypeIdentifiers

/// What a diagram can be saved as, in the order of the dialog.
enum DiagramFileFormat: String, CaseIterable, Sendable {
    case png, pdf, svg, mermaid, dbml, sql

    var title: String { self == .mermaid ? "Mermaid" : rawValue.uppercased() }
    var fileExtension: String { self == .mermaid ? "mmd" : rawValue }
    /// What it is good for.
    var purpose: String {
        switch self {
        case .png, .pdf, .svg: L("Sharp at any size, with text that can be searched")
        case .mermaid: L("Text that GitHub and GitLab draw in a README")
        case .dbml: L("Text for dbdiagram.io and other DBML tools")
        case .sql: L("Statements that make the tables, read from the server")
        }
    }
    var type: UTType { UTType(filenameExtension: fileExtension) ?? .data }

    /// The name of a file for `name`. It leaves room for the longest
    /// extension, since the format can still change in the dialog.
    func fileName(_ name: String) -> String {
        let longest = Self.allCases.map(\.fileExtension).max { $0.utf8.count < $1.utf8.count } ?? fileExtension
        return String(safeFileName(name, fileExtension: longest).dropLast(longest.count)) + fileExtension
    }
}

/// A diagram, or a part of one, ready to be saved.
struct DiagramFileContent: Sendable {
    /// "All 12 tables", for the choice between several.
    var title = ""
    let picture: DiagramPicture
    var texts: [DiagramFileFormat: WrittenDiagram] = [:]
    /// A diagram does not hold all that makes a table: no default, no check
    /// and no index. So the server is asked for the statements.
    var statements: (@Sendable () async throws -> BackupService.Structure)?
    /// The tables that keys lead to and that `statements` do not make.
    var missingParents: [TableRef] = []
    /// The same without the likely relationships. One at most, and none when
    /// this has none.
    var declared: [DiagramFileContent] = []
    /// Whether it has lines that no foreign key declares, likely or confirmed.
    var hasUndeclared = false

    var formats: [DiagramFileFormat] {
        DiagramFileFormat.allCases.filter { format in
            switch format {
            case .png, .pdf: true
            case .svg: picture.hasSVG
            case .mermaid, .dbml: texts[format] != nil
            case .sql: statements != nil
            }
        }
    }

    func data(as format: DiagramFileFormat, scale: Int) throws -> Data {
        let data = switch format {
        case .png: picture.png(scale: CGFloat(scale))
        case .pdf: picture.pdf()
        case .svg: picture.svg().map { Data($0.utf8) }
        case .mermaid, .dbml, .sql: texts[format].map { Data($0.text.utf8) }
        }
        guard let data else { throw DiagramExportError.notDrawn }
        return data
    }

    /// Whether the dialog said so.
    func isKnownMissing(_ item: SchemaDump.LeftOut) -> Bool {
        guard case .needs = item.reason else { return false }
        return missingParents.contains { [$0.name, "\($0.database ?? "").\($0.name)"].contains(item.name) }
    }

    /// The file appears once it is complete. One that cannot be written
    /// leaves nothing behind, and what was there before as it was.
    static func write(_ data: Data, to url: URL) throws { try data.write(to: url, options: .atomic) }
}

enum DiagramExportError: LocalizedError {
    case notDrawn
    /// With what can be done instead.
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .notDrawn: L("There was not enough memory to draw the diagram.")
        case .refused(let problem): problem
        }
    }
}

extension DiagramPicture {
    /// For the pasteboard: apps take the one they can show.
    func copy() -> DiagramTabState.Picture { (png(), pdf()) }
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
    var includesLikely = true
    @ObservationIgnored private let defaults: UserDefaults

    init(_ contents: [DiagramFileContent], defaults: UserDefaults = .standard) {
        let formats = contents[0].formats
        self.contents = contents
        self.formats = formats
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

    var content: DiagramFileContent { includesLikely ? contents[part] : contents[part].declared.first ?? contents[part] }
    /// The statements never have a likely relationship.
    var canIncludeLikely: Bool { format != .sql && !contents[part].declared.isEmpty }

    /// Why this cannot be saved, and what can be done instead.
    var problem: String? {
        guard format == .png, !content.picture.fits(scale: CGFloat(scale)) else { return nil }
        let size = DiagramText.pixels(content.picture.pixels(scale: CGFloat(scale)))
        if content.picture.fits(scale: 1) {
            return L("\(size) are too many for one picture. Choose a smaller size, or PDF, which is sharp at any size.")
        }
        if contents.count > 1, part == 0 {
            return L("\(size) are too many for one picture. Choose PDF, which is sharp at any size, or only the selected tables.")
        }
        return contents.count == 1 && !content.texts.isEmpty
            ? L("\(size) are too many for one picture. Choose PDF, which is sharp at any size, or select a table first to save only the tables around it.")
            : L("\(size) are too many for one picture. Choose PDF, which is sharp at any size.")
    }

    /// What is on the diagram and will not be in the file.
    var note: String? {
        if format == .sql {
            return [
                L("With columns, keys, checks and indexes. Without triggers and rows."),
                content.hasUndeclared ? L("Relationships that no foreign key declares are left out.") : nil,
                DiagramText.incomplete(without: content.missingParents),
            ].compactMap(\.self).joined(separator: " ")
        }
        let undeclared: String? = if content.hasUndeclared {
            switch format {
            case .dbml: L("Relationships that no foreign key declares are in comments, because DBML has only foreign keys.")
            case .mermaid: L("Relationships that no foreign key declares are dotted and labelled.")
            default: L("Relationships that no foreign key declares are dashed, and a line below the diagram says so.")
            }
        } else { nil }
        let missing = [undeclared].compactMap(\.self) + (content.texts[format].map { DiagramText.notIncluded($0.losses, ofFile: true) } ?? [])
        return missing.isEmpty ? nil : missing.joined(separator: " ")
    }
}

/// Saves and prints diagrams: those of tables, and those that the assistant drew.
@MainActor
@Observable
final class DiagramExporter {
    struct Notice: Equatable {
        let title: String
        let detail: String
    }

    typealias Dialog = @MainActor (_ options: DiagramExportOptions, _ name: String) async -> URL?

    /// Stays until a person has read it.
    var notice: Notice?
    /// The name of the file that is being made.
    private(set) var file: String?
    /// Whether a diagram is being saved or printed, its dialog included.
    private(set) var isBusy = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let dialog: Dialog
    typealias RunPrint = @MainActor (_ operation: NSPrintOperation, _ window: NSWindow?) async -> Bool
    @ObservationIgnored private let runPrint: RunPrint

    init(
        defaults: UserDefaults = .standard, dialog: @escaping Dialog = DiagramExportPanel.choose,
        runPrint: @escaping RunPrint = DiagramPrint.run
    ) {
        self.defaults = defaults
        self.dialog = dialog
        self.runPrint = runPrint
    }

    /// - Parameter window: the one of the click, which gets the dialog.
    func print(_ picture: DiagramPicture, named name: String, on window: NSWindow?) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        var problem: String?
        if let pdf = await Self.pdf(of: picture), let operation = DiagramPrint.operation(for: pdf, named: name) {
            guard !Task.isCancelled else { return }
            if await !runPrint(operation, window) { problem = L("Its window was not on the screen.") }
        } else {
            problem = DiagramExportError.notDrawn.localizedDescription
        }
        guard let problem else { return }
        notice = Notice(title: L("“\(name)” was not printed."), detail: problem)
    }

    /// Off the main actor: a large picture takes a while.
    private nonisolated static func pdf(of picture: DiagramPicture) async -> Data? { picture.pdf() }

    /// Asks for the format and the place.
    /// - Returns: the name of the file. Nil when none was written, or when
    ///   `notice` says more about it.
    func save(_ contents: [DiagramFileContent], named name: String) async -> String? {
        isBusy = true
        defer { isBusy = false }
        let options = DiagramExportOptions(contents, defaults: defaults)
        guard let url = await dialog(options, name), options.problem == nil else { return nil }
        options.keep()
        file = url.lastPathComponent
        defer { file = nil }
        do {
            let missing = try await Self.write(options.content, as: options.format, scale: options.scale, to: url)
            let unexpected = missing.filter { !options.content.isKnownMissing($0) }
            guard !unexpected.isEmpty else { return url.lastPathComponent }
            notice = Notice(
                title: L("“\(url.lastPathComponent)” is saved, but it is not complete."), detail: Self.list(unexpected, of: missing.count)
            )
            return nil
        } catch {
            if !(error is CancellationError) { fail(url.lastPathComponent, error) }
            return nil
        }
    }

    private static func list(_ missing: [SchemaDump.LeftOut], of count: Int) -> String {
        // An alert does not scroll.
        let shown = missing.prefix(6).map { "\($0.kind) \($0.name): \(leftOutReason($0))" }
        let more = missing.count > shown.count ? [L("The file names all \(count).")] : []
        return (shown + more).joined(separator: "\n")
    }

    /// Off the main actor: a large picture takes a while.
    private nonisolated static func write(
        _ content: DiagramFileContent, as format: DiagramFileFormat, scale: Int, to url: URL
    ) async throws -> [SchemaDump.LeftOut] {
        let made = try await format == .sql ? content.statements?() : nil
        let data = try made.map { Data($0.sql.utf8) } ?? content.data(as: format, scale: scale)
        try Task.checkCancellation()
        try DiagramFileContent.write(data, to: url)
        return made?.leftOut ?? []
    }

    private func fail(_ file: String, _ error: any Error) {
        notice = Notice(title: L("“\(file)” was not saved."), detail: error.localizedDescription)
    }

    /// What was on the pasteboard stays when there is nothing to put there.
    static func put(_ picture: DiagramTabState.Picture, on pasteboard: NSPasteboard) {
        if picture.png != nil || picture.pdf != nil { pasteboard.clearContents() }
        if let png = picture.png { pasteboard.setData(png, forType: .png) }
        if let pdf = picture.pdf { pasteboard.setData(pdf, forType: .pdf) }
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
