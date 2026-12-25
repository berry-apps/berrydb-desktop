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
    ///
    /// Format 3 is for compressed files, of any kind, and again has a key of
    /// its own. The other fields are extra, and earlier versions pass over
    /// them. With `hasChecksums`, the file `checksumFile` lists the SHA-256 of
    /// each file, as `shasum -a 256 -c` reads it.
    struct Manifest: Codable {
        var formatVersion: Int?     // absent in the first format
        var kind: String            // "document" | "vector" | "search"
        var driver: String
        var createdAt: String
        var collections: [Entry]?
        var extendedJSONCollections: [Entry]?
        var compressedCollections: [Entry]?
        var database: String?
        /// The version of the server.
        var server: String?
        var hasChecksums: Bool?

        var entries: [Entry]? {
            switch formatVersion ?? 1 {
            case compressedFormat: compressedCollections
            case extendedJSONFormat: extendedJSONCollections
            default: collections
            }
        }

        var isExtendedJSON: Bool { formatVersion != nil && kind == DataSourceKind.document.rawValue }
        var isCompressed: Bool { formatVersion == compressedFormat }

        func file(of entry: Entry) -> String {
            safeFileComponent(entry.file ?? entry.name) + (isCompressed ? ".ndjson.gz" : ".ndjson")
        }
    }

    static let extendedJSONFormat = 2
    static let compressedFormat = 3
    static let checksumFile = "SHA256SUMS"

    enum BundleError: LocalizedError, Equatable {
        case newerFormat
        case noCollectionList
        case otherEngine(backup: String, connection: String)
        case damaged

        var errorDescription: String? {
            switch self {
            case .newerFormat:
                return L("This backup was made by a newer version of BerryDB. Update BerryDB to restore it.")
            case .noCollectionList:
                return L("This backup cannot be restored: its manifest does not list the collections.")
            case .otherEngine(let backup, let connection):
                return L("This backup was made from \(backup) and cannot be restored into \(connection).")
            case .damaged:
                return L("This backup is damaged: a file is missing or not as it was written. Nothing was restored.")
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
        var documents: Int?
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
        isCompressed: Bool = false,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> Int {
        // Writing into an existing bundle of the same name would, when it
        // fails half way, leave the old manifest over files in the new format.
        try await PartialFile.write(to: bundleURL) { folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await writeBundle(
                session: session, collections: collections, in: folder, createdAt: createdAt, isCompressed: isCompressed,
                progress: progress
            )
        }
    }

    private static func writeBundle(
        session: DataSourceSession, collections: [String]?, in bundleURL: URL, createdAt: String, isCompressed: Bool,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)?
    ) async throws -> Int {
        var refs = try await session.connection.listCollections()
        if let collections { let keep = Set(collections); refs = refs.filter { keep.contains($0.name) } }
        let total = refs.count
        let isDocument = session.kind == .document
        var manifest = Manifest(
            formatVersion: isCompressed ? compressedFormat : isDocument ? extendedJSONFormat : nil,
            kind: session.kind.rawValue, driver: session.driverDisplayName, createdAt: createdAt,
            database: refs.first?.database, server: try? await session.connection.serverVersion(), hasChecksums: true
        )

        var checksums = ""
        var entries: [Entry] = []
        var usedFiles: Set<String> = []
        for ref in refs {
            progress?(entries.count, total, ref.name)
            // The name comes from the server, so only a sanitized copy names
            // the file; the manifest keeps the real name for restore's
            // database calls.
            let file = unusedFile(for: ref.name, among: &usedFiles)
            var entry = Entry(name: ref.name, file: file == safeFileComponent(ref.name) ? nil : file)
            let fileName = manifest.file(of: entry)
            let writer = try CheckedFileWriter(bundleURL.appendingPathComponent(fileName), isCompressed: isCompressed)

            var vectorSize: Int?
            var documents = 0
            try await forEachDocument(session: session, collection: ref.name) { doc in
                if session.kind == .vector, vectorSize == nil { vectorSize = vectorLength(doc) }
                documents += 1
                try writer.write(Data(line(doc, kind: session.kind).utf8))
            }
            // The stream of a cancelled task ends early without an error.
            try Task.checkCancellation()
            checksums += checksumLine(try writer.finish(), fileName)
            entry.vectorSize = vectorSize
            entry.distance = session.kind == .vector ? try await distance(of: ref, on: session) : nil
            entry.documents = documents
            entries.append(entry)
        }

        if isCompressed {
            manifest.compressedCollections = entries
        } else if isDocument {
            manifest.extendedJSONCollections = entries
        } else {
            manifest.collections = entries
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestFile = bundleURL.appendingPathComponent("manifest.json")
        try encoder.encode(manifest).write(to: manifestFile)
        checksums += checksumLine(try CheckedFileWriter.checksum(of: manifestFile), "manifest.json")
        try Data(checksums.utf8).write(to: bundleURL.appendingPathComponent(checksumFile))
        return entries.count
    }

    private static func checksumLine(_ checksum: String, _ file: String) -> String { "\(checksum)  \(file)\n" }

    // MARK: - What a bundle says

    private static func manifest(of bundleURL: URL) throws -> Manifest {
        let data = try Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
        let version = try JSONDecoder().decode(FormatVersion.self, from: data).formatVersion ?? 1
        guard version <= compressedFormat else { throw BundleError.newerFormat }
        return try JSONDecoder().decode(Manifest.self, from: data)
    }

    /// Nil for a folder that is not a bundle this version reads.
    static func details(of bundleURL: URL) -> BackupDetails? {
        guard let manifest = try? Self.manifest(of: bundleURL), let entries = manifest.entries else { return nil }
        var details = BackupDetails()
        details.server = [manifest.driver, manifest.server].compactMap(\.self).joined(separator: " ")
        details.database = manifest.database
        details.hasData = true
        details.objects = entries.count
        let isThere = entries.allSatisfy {
            FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent(manifest.file(of: $0)).path)
        }
        details.state = !isThere ? .cutOff : manifest.hasChecksums == true ? .complete : .unknown
        return details
    }

    /// Reads every file of the bundle from start to end, a chunk at a time,
    /// and compares it with its checksum. Ends with an error when its task is
    /// cancelled. `progress` gets the part that was read, from 0 to 1.
    static func check(_ bundleURL: URL, progress: @Sendable (Double) -> Void = { _ in }) async throws -> BackupCheck.Finding {
        let manifest: Manifest
        do { manifest = try self.manifest(of: bundleURL) } catch is DecodingError { return .damaged }
        let files = (manifest.entries ?? []).map(manifest.file(of:)) + ["manifest.json"]
        let sizes = files.map { try? bundleURL.appendingPathComponent($0).resourceValues(forKeys: [.fileSizeKey]).fileSize }
        guard !sizes.contains(nil) else { return .damaged }
        guard manifest.hasChecksums == true else { return .notRecorded }
        let list = (try? String(contentsOf: bundleURL.appendingPathComponent(checksumFile), encoding: .utf8)) ?? ""
        let total = max(1, sizes.reduce(0) { $0 + ($1 ?? 0) })
        var done = 0
        for file in files {
            let found = try CheckedFileWriter.checksum(of: bundleURL.appendingPathComponent(file)) {
                done += $0
                progress(Double(done) / Double(total))
            }
            guard list.contains(checksumLine(found, file)) else { return .damaged }
        }
        return .whole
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
        let manifest = try Self.manifest(of: bundleURL)
        guard let entries = manifest.entries else { throw BundleError.noCollectionList }
        // A kind stands for one engine. Its documents mean something else in
        // another one: points without a vector, an `_id` that is not allowed.
        guard manifest.kind == session.kind.rawValue else {
            throw BundleError.otherEngine(backup: manifest.driver, connection: session.driverDisplayName)
        }
        if manifest.hasChecksums == true, try await check(bundleURL) == .damaged { throw BundleError.damaged }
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
            let fileURL = bundleURL.appendingPathComponent(manifest.file(of: entry))
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                result.recordMissingFile(collection: entry.name)
                continue
            }
            var lineNumber = 0
            let file = try ScriptFile(fileURL)
            while let data = try file.nextLine() {
                lineNumber += 1
                try Task.checkCancellation()
                let line = String(decoding: data, as: UTF8.self)
                if line.allSatisfy(\.isWhitespace) { continue }
                do {
                    try await DataSourceWriteGate.insertBundleDocument(
                        try document(line, isExtendedJSON: manifest.isExtendedJSON), into: entry.name,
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
        case .vector, .search:
            var token: String?
            repeat {
                let page: DataSourceQuery = session.kind == .vector
                    ? .qdrantScroll(collection: collection, filter: nil, pageToken: token)
                    : .esScroll(index: collection, query: .null, pageToken: token)
                token = nil
                for try await event in session.connection.query(page) {
                    switch event {
                    case .items(let docs): for doc in docs { try body(doc) }
                    case .complete(let stats):
                        if let missing = stats.missing { throw missing }
                        token = stats.nextPageToken
                    }
                }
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

    /// The versions up to 1.2.2 read a bundle with `URL.lines`, which also
    /// ends a line at these three characters, and JSON allows them unescaped
    /// inside a string.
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
