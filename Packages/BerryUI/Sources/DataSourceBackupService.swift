import BerryCore
import BerryDataSourceKit
import Foundation

/// Backup/restore for document (Mongo), vector (Qdrant), and search
/// (Elasticsearch) connections — the datasource analogue
/// of `BackupService` (SQL). A backup is a *bundle* directory: a
/// `manifest.json` plus one NDJSON file per collection (one document/point
/// per line). Restore recreates each collection and re-inserts its rows.
/// Streamed so RAM stays flat.
///
/// Qdrant note: a point's `distance` metric can't be recovered from its points,
/// so the manifest records the vector size (inferred from the first point) and
/// defaults `distance` to "Cosine" on restore.
enum DataSourceBackupService {
    struct Manifest: Codable {
        var kind: String            // "document" | "vector" | "search"
        var driver: String
        var createdAt: String
        var collections: [Entry]
    }

    struct Entry: Codable {
        var name: String
        var vectorSize: Int?        // vector connections only
        var distance: String?
    }

    struct RestoreResult: Sendable, Equatable {
        var collections: Int
        /// Documents the server accepted.
        var documents: Int
        /// Lines that were not restored: not JSON, or refused by the server.
        var failed = 0
        /// The first `failureListLimit` of them, each as "collection, line
        /// N: reason". Capped so a bundle that fails throughout does not
        /// hold one message per document in memory.
        var failures: [String] = []

        mutating func recordFailure(collection: String, line: Int, reason: String) {
            failed += 1
            guard failures.count < DataSourceBackupService.failureListLimit else { return }
            failures.append(String(localized: "\(collection), line \(line): \(reason)", bundle: berryModuleBundle))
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
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        var refs = try await session.connection.listCollections()
        if let collections { let keep = Set(collections); refs = refs.filter { keep.contains($0.name) } }
        let total = refs.count

        var entries: [Entry] = []
        for ref in refs {
            progress?(entries.count, total, ref.name)
            // The name comes from the server, so only a sanitized copy names
            // the file; the manifest keeps the real name for restore's
            // database calls.
            let fileURL = bundleURL.appendingPathComponent("\(safeFileComponent(ref.name)).ndjson")
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }

            var vectorSize: Int?
            try await forEachDocument(session: session, collection: ref.name) { doc in
                if session.kind == .vector, vectorSize == nil { vectorSize = vectorLength(doc) }
                try handle.write(contentsOf: jsonLine(doc))
            }
            entries.append(Entry(
                name: ref.name,
                vectorSize: session.kind == .vector ? vectorSize : nil,
                distance: session.kind == .vector ? "Cosine" : nil
            ))
        }

        let manifest = Manifest(
            kind: session.kind.rawValue,
            driver: session.driverDisplayName,
            createdAt: createdAt,
            collections: entries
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
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        let total = manifest.collections.count

        guard let authorization = await DataSourceWriteGate.authorizeBundle(
            named: bundleURL.lastPathComponent, on: session, presenter: presenter
        ) else { throw WriteNotApprovedError() }
        defer { authorization.finish() }

        var result = RestoreResult(collections: total, documents: 0)
        for (index, entry) in manifest.collections.enumerated() {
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
            let fileURL = bundleURL.appendingPathComponent("\(safeFileComponent(entry.name)).ndjson")
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            var lineNumber = 0
            for try await line in fileURL.lines {
                lineNumber += 1
                if line.allSatisfy(\.isWhitespace) { continue }
                guard let data = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) else {
                    result.recordFailure(
                        collection: entry.name, line: lineNumber,
                        reason: String(localized: "not a JSON document", bundle: berryModuleBundle)
                    )
                    continue
                }
                do {
                    try await DataSourceWriteGate.write(
                        .insert(collection: entry.name, document: BerryDocument(jsonObject: json)),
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

    private static func jsonLine(_ doc: BerryDocument) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: doc.jsonObject, options: [.withoutEscapingSlashes])
        data.append(0x0A) // newline
        return data
    }

    private static func vectorLength(_ doc: BerryDocument) -> Int? {
        switch doc["vector"] {
        case .vector(let floats): return floats.count
        case .array(let items): return items.count
        default: return nil
        }
    }
}
