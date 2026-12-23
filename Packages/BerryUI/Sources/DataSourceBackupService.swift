import BerryCore
import BerryDataSourceKit
import Foundation

/// Backup/restore for document (Mongo), vector (Qdrant), and search
/// (Elasticsearch) connections — the datasource analogue
/// of `BackupService` (SQL). A backup is a *bundle* directory: a
/// `manifest.json` plus one NDJSON file per collection (one document/point
/// per line). Restore recreates each collection and re-inserts its rows.
/// Streamed so RAM stays flat.
enum DataSourceBackupService {
    /// `formatVersion` 2 holds MongoDB documents as Extended JSON, which
    /// keeps their types and the order of their fields. An app that knows
    /// only the format before it has no version check and would insert
    /// `{"$date": …}` as a document of its own, so format 2 lists its
    /// collections under another key: that app then fails to read the
    /// manifest and restores nothing. Qdrant and Elasticsearch hold plain
    /// JSON, and their bundles stay in the format every version reads.
    struct Manifest: Codable {
        var formatVersion: Int?     // absent in the first format
        var kind: String            // "document" | "vector" | "search"
        var driver: String
        var createdAt: String
        var collections: [Entry]?
        var extendedJSONCollections: [Entry]?
    }

    static let extendedJSONFormat = 2

    enum BundleError: LocalizedError, Equatable {
        case newerFormat
        case noCollectionList
        case otherEngine(backup: String, connection: String)

        var errorDescription: String? {
            switch self {
            case .newerFormat:
                return L("This backup was made by a newer version of BerryDB. Update BerryDB to restore it.")
            case .noCollectionList:
                return L("This backup cannot be restored: its manifest does not list the collections.")
            case .otherEngine(let backup, let connection):
                return L("This backup was made from \(backup) and cannot be restored into \(connection).")
            }
        }
    }

    struct Entry: Codable {
        var name: String
        var vectorSize: Int?        // vector connections only
        /// How the collection compares vectors. Bundles made before the
        /// collection was asked for it always say "Cosine".
        var distance: String?
        /// The name of the collection's file, without its extension, where
        /// it is not `safeFileComponent(name)`.
        var file: String?
    }

    struct RestoreResult: Sendable, Equatable {
        var collections: Int
        /// Documents the server accepted.
        var documents: Int
        /// Lines that were not restored: not JSON, or refused by the server.
        /// A collection whose file is missing counts as one.
        var failed = 0
        /// The first `failureListLimit` of them, each as "collection, line
        /// N: reason". Capped so a bundle that fails throughout does not
        /// hold one message per document in memory.
        var failures: [String] = []

        mutating func recordFailure(collection: String, line: Int, reason: String) {
            record(String(localized: "\(collection), line \(line): \(reason)", bundle: berryModuleBundle))
        }

        mutating func recordMissingFile(collection: String) {
            record(L("\(collection): its file is missing from the backup"))
        }

        private mutating func record(_ failure: String) {
            failed += 1
            if failures.count < DataSourceBackupService.failureListLimit { failures.append(failure) }
        }
    }

    static let failureListLimit = 20

    // MARK: - Backup

    @discardableResult
    static func backup(
        session: DataSourceSession,
        collections: [String]? = nil,
        to bundleURL: URL,
        createdAt: String,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> Int {
        // Writing into an existing bundle of the same name would, when it
        // fails half way, leave the old manifest over files in the new format.
        try await PartialFile.write(to: bundleURL) { folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await writeBundle(
                session: session, collections: collections, in: folder, createdAt: createdAt, progress: progress
            )
        }
    }

    private static func writeBundle(
        session: DataSourceSession, collections: [String]?, in bundleURL: URL, createdAt: String,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)?
    ) async throws -> Int {
        var refs = try await session.connection.listCollections()
        if let collections { let keep = Set(collections); refs = refs.filter { keep.contains($0.name) } }
        let total = refs.count

        var entries: [Entry] = []
        var usedFiles: Set<String> = []
        for ref in refs {
            progress?(entries.count, total, ref.name)
            // The name comes from the server, so only a sanitized copy names
            // the file; the manifest keeps the real name for restore's
            // database calls.
            let file = unusedFile(for: ref.name, among: &usedFiles)
            let fileURL = bundleURL.appendingPathComponent("\(file).ndjson")
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }

            var vectorSize: Int?
            try await forEachDocument(session: session, collection: ref.name) { doc in
                if session.kind == .vector, vectorSize == nil { vectorSize = vectorLength(doc) }
                try handle.write(contentsOf: Data(line(doc, kind: session.kind).utf8))
            }
            entries.append(Entry(
                name: ref.name, vectorSize: vectorSize,
                distance: session.kind == .vector ? try await distance(of: ref, on: session) : nil,
                file: file == safeFileComponent(ref.name) ? nil : file
            ))
        }

        let isExtendedJSON = session.kind == .document
        let manifest = Manifest(
            formatVersion: isExtendedJSON ? extendedJSONFormat : nil,
            kind: session.kind.rawValue,
            driver: session.driverDisplayName,
            createdAt: createdAt,
            collections: isExtendedJSON ? nil : entries,
            extendedJSONCollections: isExtendedJSON ? entries : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: bundleURL.appendingPathComponent("manifest.json"))
        return entries.count
    }

    // MARK: - Restore

    /// Restores every collection of the bundle after one approval for the
    /// bundle as a whole: on a production connection its name is typed
    /// first, and nothing is asked per document. Throws
    /// `WriteNotApprovedError` when that is declined. A document the server
    /// refuses does not stop the restore; it is counted and listed in the
    /// result.
    @discardableResult
    static func restore(
        session: DataSourceSession,
        from bundleURL: URL,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> RestoreResult {
        let manifestData = try Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
        let version = try JSONDecoder().decode(FormatVersion.self, from: manifestData).formatVersion ?? 1
        guard version <= extendedJSONFormat else { throw BundleError.newerFormat }
        let isExtendedJSON = version == extendedJSONFormat
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        guard let entries = isExtendedJSON ? manifest.extendedJSONCollections : manifest.collections else {
            throw BundleError.noCollectionList
        }
        // A kind stands for one engine. Its documents mean something else in
        // another one: points without a vector, an `_id` that is not allowed.
        guard manifest.kind == session.kind.rawValue else {
            throw BundleError.otherEngine(backup: manifest.driver, connection: session.driverDisplayName)
        }
        let total = entries.count

        guard let authorization = await DataSourceWriteGate.authorizeBundle(
            named: bundleURL.lastPathComponent, on: session, presenter: presenter
        ) else { throw WriteNotApprovedError() }
        defer { authorization.finish() }

        var result = RestoreResult(collections: total, documents: 0)
        for (index, entry) in entries.enumerated() {
            progress?(index, total, entry.name)
            let ref = CollectionRef(name: entry.name)
            var options = BerryDocument.object([])
            if session.kind == .vector, let size = entry.vectorSize {
                options = .object([
                    ("vectorSize", .int(Int64(size))),
                    ("distance", .string(entry.distance ?? "Cosine")),
                ])
            }
            // Creating is expected to fail when the collection is already
            // there, which a restore into an existing database always
            // meets, so its error is not reported. Qdrant has no collection
            // until one is created; when that fails for another reason,
            // every insert below fails and is reported.
            try? await DataSourceWriteGate.createCollection(
                ref, options: options, on: session, authorization: authorization
            )

            // Stream the NDJSON line by line so a large collection never loads
            // wholesale into RAM (the backup side already writes incrementally).
            let fileURL = bundleURL.appendingPathComponent("\(safeFileComponent(entry.file ?? entry.name)).ndjson")
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                result.recordMissingFile(collection: entry.name)
                continue
            }
            var lineNumber = 0
            for try await line in fileURL.lines {
                lineNumber += 1
                if line.allSatisfy(\.isWhitespace) { continue }
                do {
                    try await DataSourceWriteGate.insertBundleDocument(
                        try document(line, isExtendedJSON: isExtendedJSON), into: entry.name,
                        on: session, authorization: authorization
                    )
                    result.documents += 1
                } catch {
                    result.recordFailure(collection: entry.name, line: lineNumber, reason: error.localizedDescription)
                }
            }
        }
        return result
    }

    /// What a restore did, in one line, and in a second one how many
    /// documents were not restored when some were not.
    static func headline(of result: RestoreResult) -> String {
        let restored = String(
            localized: "Restored \(result.documents) document(s) across \(result.collections) collection(s).",
            bundle: berryModuleBundle
        )
        guard result.failed > 0 else { return restored }
        let failed = String(localized: "\(result.failed) document(s) could not be restored.", bundle: berryModuleBundle)
        return restored + "\n" + failed
    }

    /// The headline followed by the failures the result kept, one a line.
    static func summary(of result: RestoreResult) -> String {
        ([headline(of: result)] + result.failures).joined(separator: "\n")
    }

    // MARK: - Helpers

    /// A file name for `collection` that no name in `used` stands for on a
    /// volume that ignores case, as the startup volume of a Mac does by
    /// default: `Users` and `users` are two collections but one file there.
    private static func unusedFile(for collection: String, among used: inout Set<String>) -> String {
        let name = safeFileComponent(collection)
        var file = name
        var number = 2
        while !used.insert(file.folding(options: .caseInsensitive, locale: nil)).inserted {
            file = "\(name)-\(number)"
            number += 1
        }
        return file
    }

    /// Stream every document/point in a collection to `body`. Mongo streams a
    /// single `find({})`; Qdrant pages through `scroll`; Elasticsearch pages
    /// through PIT + `search_after` (`.esScroll`) — until exhausted.
    private static func forEachDocument(
        session: DataSourceSession, collection: String, _ body: (BerryDocument) throws -> Void
    ) async throws {
        switch session.kind {
        case .document:
            for try await event in session.connection.query(
                .mongoFind(collection: collection, filter: .object([]), projection: nil, limit: nil)
            ) {
                if case .items(let docs) = event { for doc in docs { try body(doc) } }
            }
        case .vector:
            var token: String?
            repeat {
                var next: String?
                for try await event in session.connection.query(
                    .qdrantScroll(collection: collection, filter: nil, pageToken: token)
                ) {
                    switch event {
                    case .items(let docs): for doc in docs { try body(doc) }
                    case .complete(let stats): next = stats.nextPageToken
                    }
                }
                token = next
            } while token != nil
        case .search:
            var token: String?
            repeat {
                var next: String?
                for try await event in session.connection.query(
                    .esScroll(index: collection, query: .null, pageToken: token)
                ) {
                    switch event {
                    case .items(let docs): for doc in docs { try body(doc) }
                    case .complete(let stats): next = stats.nextPageToken
                    }
                }
                token = next
            } while token != nil
        }
    }

    private struct FormatVersion: Decodable {
        var formatVersion: Int?
    }

    private struct NotADocument: LocalizedError {
        var errorDescription: String? { String(localized: "not a JSON document", bundle: berryModuleBundle) }
    }

    private static func line(_ doc: BerryDocument, kind: DataSourceKind) throws -> String {
        if kind == .document { return ExtendedJSON.text(doc) + "\n" }
        let data = try JSONSerialization.data(withJSONObject: doc.jsonObject, options: [.withoutEscapingSlashes])
        return escapingLineSeparators(String(decoding: data, as: UTF8.self)) + "\n"
    }

    /// `URL.lines`, which a restore reads with, also ends a line at these
    /// three characters, and JSON allows them unescaped inside a string.
    private static func escapingLineSeparators(_ json: String) -> String {
        guard json.unicodeScalars.contains(where: { "\u{85}\u{2028}\u{2029}".unicodeScalars.contains($0) }) else {
            return json
        }
        return json.replacingOccurrences(of: "\u{85}", with: "\\u0085")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func document(_ line: String, isExtendedJSON: Bool) throws -> BerryDocument {
        guard isExtendedJSON else {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { throw NotADocument() }
            return BerryDocument(jsonObject: json)
        }
        do {
            let document = try ExtendedJSON.parse(line)
            guard case .object = document else { throw NotADocument() }
            return document
        } catch ExtendedJSONError.syntax {
            throw NotADocument()
        }
    }

    /// Nil when the server does not say, as for a collection of named
    /// vectors.
    private static func distance(of ref: CollectionRef, on session: DataSourceSession) async throws -> String? {
        try await session.connection.introspector.inferredSchema(of: ref, sampleSize: 1)["_vector.distance"]
    }

    private static func vectorLength(_ doc: BerryDocument) -> Int? {
        switch doc["vector"] {
        case .vector(let floats): return floats.count
        case .array(let items): return items.count
        default: return nil
        }
    }
}
