import AppKit
import BerryGraph
import BerryStore
import Foundation
import UniformTypeIdentifiers

/// Saves the present schema of one side as a file. It reads the schema once
/// more, so the file has what the server has now and not what a comparison
/// found some time ago.
@MainActor @Observable
final class SchemaFileSaver {
    typealias Side = SchemaCompareModel.Side

    enum Phase: Equatable {
        case idle, reading
        case saved(name: String, unread: Int)
        case failed(String)
    }

    /// The side for which the person is being told what the file holds. Only
    /// what they answer there saves it.
    private(set) var asked: Side?
    private(set) var phase: Phase = .idle

    @ObservationIgnored private let read: @MainActor (Side) async throws -> SchemaSnapshot
    @ObservationIgnored private let choosePlace: @MainActor (String) async -> URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(
        read: @escaping @MainActor (Side) async throws -> SchemaSnapshot = { _ in throw CancellationError() },
        choosePlace: @escaping @MainActor (String) async -> URL? = SchemaFilePanel.choosePlace
    ) {
        self.read = read
        self.choosePlace = choosePlace
    }

    func ask(_ side: Side) {
        guard side.writable != nil, phase != .reading else { return }
        asked = side
    }

    func dismiss() { asked = nil }

    func save(_ side: Side) {
        guard phase != .reading, let profile = side.writable else { return }
        asked = nil
        let name = Self.fileName(of: profile, schema: side.schema)
        task = Task {
            guard let place = await choosePlace(name), !Task.isCancelled else { return }
            phase = .reading
            do {
                let snapshot = try await read(side)
                try Task.checkCancellation()
                try await offMainActor {
                    let data = try SchemaFile.data(of: snapshot)
                    // A large schema takes a while to encode.
                    try Task.checkCancellation()
                    try data.write(to: place, options: .atomic)
                }
                guard !Task.isCancelled else { return }
                phase = .saved(name: place.lastPathComponent, unread: snapshot.objects.filter { $0.unread != nil }.count)
            } catch {
                // Cancelled, another one may have begun.
                guard !Task.isCancelled else { return }
                phase = error is CancellationError ? .idle : .failed(SchemaCompareText.failure(error, side.name, side.name))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if phase == .reading { phase = .idle }
    }

    func clear() {
        if phase != .reading { phase = .idle }
    }

    /// After the database and the schema. A connection is often called like
    /// its host, which the file does not name.
    static func fileName(of profile: ConnectionProfile, schema: String?) -> String {
        let file = profile.filePath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        var parts = [profile.database ?? file, schema].compactMap { $0 }.filter { !$0.isEmpty }
        // On MySQL the schema is the database.
        if parts.count == 2, parts[0] == parts[1] { parts.removeLast() }
        return fileName(parts.isEmpty ? "schema" : parts.joined(separator: "-"))
    }

    static func fileName(_ name: String) -> String {
        let safe = name.map { (character: Character) -> Character in "/:\\".contains(character) ? "-" : character }
        return "\(String(safe)).\(SchemaFile.fileExtension)"
    }
}

/// The panels for schema files.
@MainActor
enum SchemaFilePanel {
    static func choosePlace(_ name: String) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = name
        let answer = if let window = NSApp.keyWindow { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return answer == .OK ? panel.url : nil
    }

    static func chooseFile() async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = L("Choose a schema file that BerryDB saved.")
        let answer = if let window = NSApp.keyWindow { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return answer == .OK ? panel.url : nil
    }
}
