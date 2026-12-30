import AppKit
import BerryCore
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
        /// The person has not said yet what becomes of the defaults in `found`.
        case asking
        case saved(name: String, unread: Int)
        case failed(String)
    }

    /// A schema with defaults that can hold a password by the names of their
    /// columns. It is written once the person has said what becomes of them.
    struct Found {
        fileprivate let side: Side
        fileprivate let place: URL
        fileprivate let schema: SchemaSnapshot
        fileprivate let masked: SchemaSnapshot
        let columns: [String]
    }

    /// The side for which the person is being told what the file holds. Only
    /// what they answer there saves it.
    private(set) var asked: Side?
    private(set) var phase: Phase = .idle
    private(set) var found: Found?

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
        guard side.writable != nil, phase != .reading, found == nil else { return }
        asked = side
    }

    func dismiss() { asked = nil }

    /// Nothing is written then.
    func dismissFound() {
        found = nil
        if phase == .asking { phase = .idle }
    }

    func save(_ side: Side) {
        guard phase != .reading, let profile = side.writable else { return }
        asked = nil
        let name = Self.fileName(of: profile, schema: side.schema)
        task = Task {
            guard let place = await choosePlace(name), !Task.isCancelled else { return }
            phase = .reading
            do {
                let schema = try await read(side)
                let (masked, columns) = try await offMainActor { schema.keepingBackSecrets() }
                try Task.checkCancellation()
                guard columns.isEmpty else {
                    phase = .asking
                    found = Found(side: side, place: place, schema: schema, masked: masked, columns: columns)
                    return
                }
                try await write(schema, to: place)
            } catch {
                fail(error, side)
            }
        }
    }

    func save(_ found: Found, masksDefaults: Bool) {
        guard phase != .reading else { return }
        self.found = nil
        phase = .reading
        task = Task {
            do {
                try await write(masksDefaults ? found.masked : found.schema, to: found.place)
            } catch {
                fail(error, found.side)
            }
        }
    }

    private func write(_ schema: SchemaSnapshot, to place: URL) async throws {
        try await offMainActor {
            let data = try SchemaFile.data(of: schema)
            // A large schema takes a while to encode.
            try Task.checkCancellation()
            try data.write(to: place, options: .atomic)
        }
        guard !Task.isCancelled else { return }
        phase = .saved(name: place.lastPathComponent, unread: schema.objects.filter { $0.unread != nil }.count)
    }

    private func fail(_ error: any Error, _ side: Side) {
        // Cancelled, another one may have begun.
        guard !Task.isCancelled else { return }
        phase = error is CancellationError ? .idle : .failed(SchemaCompareText.failure(error, side.name, side.name))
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
    ///
    /// - Parameter database: in place of the one the connection opens.
    static func fileName(
        of profile: ConnectionProfile, database: String? = nil, schema: String?, fileExtension: String = SchemaFile.fileExtension
    ) -> String {
        let file = profile.filePath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        var parts = [database ?? profile.database ?? file, schema].compactMap { $0 }.filter { !$0.isEmpty }
        // On MySQL the schema is the database.
        if parts.count == 2, parts[0] == parts[1] { parts.removeLast() }
        return safeFileName(parts.isEmpty ? "schema" : parts.joined(separator: "-"), fileExtension: fileExtension)
    }
}

/// The panels for the files of a schema and of its names.
@MainActor
enum SchemaFilePanel {
    static func choosePlace(_ name: String) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = name
        return await panel.chosenPlace()
    }

    static func chooseFile(_ message: String = L("Choose a schema file that BerryDB saved.")) async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = message
        return await panel.chosenPlace()
    }
}
