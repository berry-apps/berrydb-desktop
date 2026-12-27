import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// Backup/restore for document (Mongo), vector (Qdrant), and search
/// (Elasticsearch) connections — the datasource analogue
/// of `BackupService` (SQL). A backup is a *bundle* directory: a
/// `manifest.json` plus one NDJSON file per collection (one document/point
/// per line). Restore recreates each collection with its indexes and settings
/// and re-inserts its rows. Streamed so RAM stays flat.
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
        /// What this user could not read.
        var missing: [Missing]?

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
        case noVectorSize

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
            case .noVectorSize:
                return L("The backup does not say how long the vectors of this collection are.")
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
        /// The settings and the indexes as `DataSourceConnection.definition`
        /// gives them, in Extended JSON: a JSON object would lose the order
        /// of the fields of a compound index. Absent in bundles made before
        /// they were asked for.
        var definition: String?
    }

    struct Missing: Codable {
        var name: String
        /// Nil when nothing of the collection is in the bundle.
        var part: Part?
        var reason: String
        /// What it is, for `other`.
        var detail: String?

        enum Part: String, Codable { case structure, documents, other }

        var item: BackupDetails.Missing {
            let title = switch part {
            case .structure: L("Indexes and settings of \(name)")
            case .documents: L("Documents of \(name)")
            case .other: "\(name), \(detail ?? "")"
            case nil: name
            }
            return BackupDetails.Missing(name: title, reason: reason)
        }
    }

    /// What a restore does with a collection that is already there.
    enum Existing: String, CaseIterable, Sendable {
        case skip, add, replace
    }

    struct RestoreResult: Sendable, Equatable {
        /// Collections that were created or added to.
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
        var skipped = 0
        /// Settings and indexes the server did not accept, and the first
        /// `failureListLimit` of them as "collection, setting: reason".
        var refusedCount = 0
        var refused: [String] = []
        /// Collections that were dropped and are not, or only in part, there
        /// again.
        var lost: [String] = []
        /// Why the restore ended before the last collection.
        var stopped: String?

        var isClean: Bool { failed == 0 && refusedCount == 0 && lost.isEmpty && stopped == nil }

        mutating func record(_ settings: [RefusedSetting], of collection: String) {
            refusedCount += settings.count
            refused += settings.prefix(DataSourceBackupService.failureListLimit - refused.count).map {
                "\(collection), \($0.name): \($0.reason)"
            }
        }

        mutating func recordFailure(collection: String, reason: String) {
            record("\(collection): \(reason)")
        }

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
        makingRoom: (@Sendable (URL) throws -> URL)? = nil,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> Int {
        // Writing into an existing bundle of the same name would, when it
        // fails half way, leave the old manifest over files in the new format.
        try await PartialFile.write(to: bundleURL, makingRoom: makingRoom) { folder in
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
        var refs = try await session.live.sending(isWrite: false) { try await $0.listCollections() }
        var missing: [Missing] = []
        if let collections {
            let there = Set(refs.map(\.name)), chosen = Set(collections)
            missing = collections.filter { !there.contains($0) }.map {
                Missing(name: $0, reason: L("It was no longer there when the backup started."))
            }
            refs = refs.filter { chosen.contains($0.name) }
        }
        let server = try? await session.live.sending(isWrite: false) { try await $0.serverVersion() }
        let total = refs.count
        let isDocument = session.kind == .document
        var manifest = Manifest(
            formatVersion: isCompressed ? compressedFormat : isDocument ? extendedJSONFormat : nil,
            kind: session.kind.rawValue, driver: session.driverDisplayName, createdAt: createdAt,
            database: refs.first?.database, server: server, hasChecksums: true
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
            let fileURL = bundleURL.appendingPathComponent(fileName)
            let writer = try CheckedFileWriter(fileURL, isCompressed: isCompressed)

            var definition: BerryDocument?
            var unreadable: [Missing] = []
            do {
                let found = try await session.live.sending(isWrite: false) { try await $0.definition(of: ref.name) }
                definition = found
                if let found {
                    let gaps = try await session.live.sending(isWrite: false) {
                        try await $0.gaps(of: ref.name, definition: found)
                    }
                    unreadable += gaps.map {
                        Missing(name: ref.name, part: .other, reason: $0.reason, detail: $0.name)
                    }
                }
            } catch DataSourceError.notAllowed(let reason), DataSourceError.queryFailed(let reason) {
                unreadable.append(Missing(name: ref.name, part: .structure, reason: reason))
            }
            var vectorSize: Int?
            var documents = 0
            var withoutFields = 0
            var hasInfinity = false
            do {
                // The documents of a view are those of other collections.
                if definition?["type"] != .string("view") {
                    try await forEachDocument(session: session, collection: ref.name) { doc in
                        if hasNoFields(doc, kind: session.kind) { return withoutFields += 1 }
                        if session.kind == .vector, vectorSize == nil { vectorSize = vectorLength(doc) }
                        documents += 1
                        if session.kind != .document, !hasInfinity { hasInfinity = holdsInfinity(doc) }
                        try writer.write(Data(line(doc, kind: session.kind).utf8))
                    }
                }
                entry.distance = session.kind == .vector ? try await distance(of: ref, on: session) : nil
            } catch DataSourceError.notAllowed(let reason) {
                try FileManager.default.removeItem(at: fileURL)
                missing.append(Missing(name: ref.name, reason: reason))
                continue
            }
            // The stream of a cancelled task ends early without an error.
            try Task.checkCancellation()
            if withoutFields > 0 {
                unreadable.append(Missing(name: ref.name, part: .documents, reason: NoFields().localizedDescription))
            }
            if hasInfinity {
                unreadable.append(Missing(
                    name: ref.name, part: .documents,
                    reason: L("Some documents have an infinite number. JSON has none, so it is kept as text.")
                ))
            }
            checksums += checksumLine(try writer.finish(), fileName)
            entry.vectorSize = vectorSize
            entry.documents = documents
            entry.definition = definition.map { ExtendedJSON.text($0) }
            entries.append(entry)
            missing += unreadable
        }
        if !missing.isEmpty { manifest.missing = missing }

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
        details.hasStructure = entries.contains { $0.definition != nil }
        details.missing = (manifest.missing ?? []).map(\.item)
        details.missingCount = details.missing.count
        details.roundsNumbers = manifest.kind != DataSourceKind.document.rawValue
        let isThere = entries.allSatisfy {
            FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent(manifest.file(of: $0)).path)
        }
        details.state = if !isThere { .cutOff } else if !details.missing.isEmpty { .incomplete } else {
            manifest.hasChecksums == true ? .complete : .unknown
        }
        return details
    }

    /// The collections of the bundle, for `session` to choose from, and what
    /// it lacks. Throws when it cannot be restored there.
    static func contents(of bundleURL: URL, for session: DataSourceSession) throws -> (entries: [Entry], missing: [Missing]) {
        let manifest = try Self.manifest(of: bundleURL)
        return (try entries(of: manifest, for: session), manifest.missing ?? [])
    }

    /// Why `entry` may not take the place of a collection: what would be
    /// dropped is on the server only and could not be made again. Nil when it
    /// may. A bundle of an earlier version has no definitions.
    static func replaceProblem(of entry: Entry, missing: [Missing]) -> String? {
        let lines = missing.filter { $0.name == entry.name }
        if let documents = lines.first(where: { $0.part == .documents }) { return documents.reason }
        guard entry.definition == nil || lines.contains(where: { $0.part == .structure }) else { return nil }
        return L("The backup does not hold its indexes and settings, so the ones here would be lost for good. Restore it where there is no collection of this name.")
    }

    /// Whether replacing a collection drops the old one before the new one is
    /// filled. MongoDB can fill the new one first and rename it, except a
    /// view and a time series
    /// (https://www.mongodb.com/docs/manual/reference/command/renameCollection/).
    static func dropsFirst(_ entry: Entry, kind: DataSourceKind) -> Bool {
        guard kind == .document else { return true }
        guard let definition = entry.definition.flatMap({ try? ExtendedJSON.parse($0) }) else { return false }
        return ![nil, .string("collection")].contains(definition["type"])
    }

    private static func entries(of manifest: Manifest, for session: DataSourceSession) throws -> [Entry] {
        guard let entries = manifest.entries else { throw BundleError.noCollectionList }
        // A kind stands for one engine. Its documents mean something else in
        // another one: points without a vector, an `_id` that is not allowed.
        guard manifest.kind == session.kind.rawValue else {
            throw BundleError.otherEngine(backup: manifest.driver, connection: session.driverDisplayName)
        }
        return entries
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
        guard isSealed(bundleURL, manifest) else { return .notRecorded }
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

    /// Whether the bundle has checksums. The manifest can be the damaged file,
    /// and the list the missing one, so either is enough.
    private static func isSealed(_ bundleURL: URL, _ manifest: Manifest) -> Bool {
        manifest.hasChecksums == true || FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent(checksumFile).path)
    }

    // MARK: - Restore

    /// Restores every collection of the bundle after one approval for the
    /// bundle as a whole: on a production connection its name is typed
    /// first, and nothing is asked per document. Throws
    /// `WriteNotApprovedError` when that is declined. A document or a setting
    /// the server refuses does not stop the restore; it is counted and listed
    /// in the result. A reason that holds for all that is left ends it, and is
    /// in the result once, since by then the server has changed. So does a
    /// connection that was lost with its SSH tunnel: once it is back, the rest
    /// would leave a gap in the middle.
    ///
    /// `choices` says by name what happens to a collection that is there. One
    /// it does not name gets the documents and keeps its own settings.
    @discardableResult
    static func restore(
        session: DataSourceSession,
        from bundleURL: URL,
        existing choices: [String: Existing] = [:],
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        progress: (@Sendable (_ done: Int, _ total: Int, _ label: String) -> Void)? = nil
    ) async throws -> RestoreResult {
        let manifest = try Self.manifest(of: bundleURL)
        let entries = try Self.entries(of: manifest, for: session)
        if isSealed(bundleURL, manifest), try await check(bundleURL) == .damaged { throw BundleError.damaged }

        let refs = try await session.live.sending(isWrite: false) { try await $0.listCollections() }
        let there = Set(refs.map(\.name))
        func choice(for entry: Entry) -> Existing? { there.contains(entry.name) ? choices[entry.name] ?? .add : nil }
        var result = RestoreResult(collections: 0, documents: 0)
        var restored: [(entry: Entry, file: URL)] = []
        for entry in entries {
            let file = bundleURL.appendingPathComponent(manifest.file(of: entry))
            let problem = replaceProblem(of: entry, missing: manifest.missing ?? [])
            if choice(for: entry) == .skip {
                result.skipped += 1
            } else if !FileManager.default.fileExists(atPath: file.path) {
                result.recordMissingFile(collection: entry.name)
            } else if choice(for: entry) == .replace, let problem {
                result.recordFailure(collection: entry.name, reason: kept(problem))
            } else {
                restored.append((entry, file))
            }
        }
        guard !restored.isEmpty else { return result }

        let counts = restored.compactMap(\.entry.documents)
        let replaced = restored.map(\.entry).filter { choice(for: $0) == .replace }
        guard let authorization = await DataSourceWriteGate.authorizeBundle(
            named: bundleURL.lastPathComponent, documents: counts.count == restored.count ? counts.reduce(0) { $0.addingWithinRange($1) } : nil,
            replacing: replaced.map(\.name), dropsFirst: replaced.contains { dropsFirst($0, kind: session.kind) },
            on: session, presenter: presenter
        ) else { throw WriteNotApprovedError() }
        defer { authorization.finish() }

        let target = Target(session: session, authorization: authorization, isExtendedJSON: manifest.isExtendedJSON)
        for (index, (entry, file)) in restored.enumerated() {
            progress?(index, restored.count, entry.name)
            let before = result
            do {
                try Task.checkCancellation()
                switch choice(for: entry) {
                case .replace where !dropsFirst(entry, kind: session.kind): try await swap(entry, from: file, in: target, &result)
                case .replace: try await replace(entry, from: file, in: target, &result)
                case nil: try await make(entry, from: file, in: target, &result)
                case .add, .skip: try await add(entry, from: file, in: target, &result)
                }
            } catch {
                result.stopped = ending(
                    error, at: entry, isReplaced: choice(for: entry) == .replace, before: before, after: result,
                    left: restored.count - index - 1
                )
                break
            }
        }
        return result
    }

    /// Why the restore ended at `entry`, what is there of it now, and how many
    /// collections it did not come to.
    private static func ending(
        _ error: any Error, at entry: Entry, isReplaced: Bool, before: RestoreResult, after: RestoreResult, left: Int
    ) -> String {
        let isStopped = error is CancellationError || Task.isCancelled
        var lines = [isStopped ? L("It was stopped.") : error.localizedDescription]
        var left = left
        if error is FateUnknown || after.lost.last == entry.name {
            // The error or the list of what was dropped says it.
        } else if isReplaced {
            lines.append(L("“\(entry.name)” was not replaced."))
        } else if after.collections > before.collections {
            lines.append(L("“\(entry.name)” is restored only in part, with \(after.documents - before.documents) document(s)."))
        } else if leavesDoubt(error) {
            lines.append(L("It is not known whether “\(entry.name)” was created."))
        } else {
            left += 1
        }
        if left > 0 { lines.append(L("Collections not started: \(left).")) }
        return lines.joined(separator: " ")
    }

    /// The approval of the restore does not cover its writes any more.
    private struct ApprovalEnded: LocalizedError {
        var errorDescription: String? { L("The protection of this connection was changed and no longer allows these writes.") }
    }

    private struct Target {
        let session: DataSourceSession
        let authorization: DataSourceWriteGate.BundleAuthorization
        let isExtendedJSON: Bool

        func change(
            _ change: (any DataSourceConnection) async throws -> [RefusedSetting]
        ) async throws -> [RefusedSetting] {
            try await DataSourceWriteGate.changeForBundle(on: session, authorization: authorization, change)
        }

        /// In a task of its own, so that it also runs when the restore was
        /// stopped. Stopping it on its way would leave open whether the server
        /// carries it out.
        func drop(_ collection: String, isReplaced: Bool) async throws {
            try await Task {
                try await DataSourceWriteGate.dropForBundle(collection, isReplaced: isReplaced, on: session, authorization: authorization)
            }.value
        }

        /// Says what stays when the server does not answer.
        func removeScratch(_ collection: String, _ result: inout RestoreResult) async {
            do { try await drop(collection, isReplaced: false) } catch {
                guard await has(collection) != false else { return }
                result.recordFailure(collection: collection, reason: L("This unfinished copy could not be removed."))
            }
        }

        /// Nil when the server does not say.
        func has(_ collection: String) async -> Bool? {
            let names = try? await Task {
                try await session.live.sending(isWrite: false) { try await $0.listCollections().map(\.name) }
            }.value
            return names?.contains(collection)
        }

        /// Nil when there is none or the server does not say.
        func definition(of collection: String) async -> BerryDocument? {
            try? await Task {
                try await session.live.sending(isWrite: false) { try await $0.definition(of: collection) }
            }.value
        }

        /// Throws when what is left would fail for the same reason. Ask it
        /// before `error` is recorded, so that the reason is said once.
        ///
        /// A role can be for single collections, so a user who may not write
        /// to one can still write to the next. `hadRights` is whether the
        /// server took something of this collection before it refused the user.
        func goOn(after error: any Error, hadRights: Bool = true) async throws {
            if error is WriteNotApprovedError { throw ApprovalEnded() }
            if error is ApprovalEnded { throw error }
            // The connection comes back by itself. What was not sent by then
            // would be missing in the middle.
            if error.endsWithConnection { throw error }
            switch error as? DataSourceError {
            case .connectionLost?, .connectionFailed?, .notConnected?: if await has("") == nil { throw error }
            case .notAllowed? where hadRights: throw error
            case .cancelled? where Task.isCancelled: throw error
            default: break
            }
        }
    }

    private static func kept(_ reason: String) -> String { L("The collection that is there was kept. \(reason)") }

    /// Whether the server can still carry out a request that ended this way.
    private static func leavesDoubt(_ error: any Error) -> Bool {
        if error.isLostConnection { return true }
        return switch error as? DataSourceError {
        case .connectionLost?, .cancelled?: true
        default: false
        }
    }

    /// The answer to a drop was lost. The collection is still there, and can
    /// go a moment later, or the server does not say whether it is.
    private struct FateUnknown: LocalizedError {
        let collection: String
        let reason: String
        var errorDescription: String? { L("It is not known whether “\(collection)” was dropped. \(reason)") }
    }

    /// A name that says what the collection is, should one stay behind.
    private static func scratchName(for name: String) -> String {
        var start = name
        while start.utf8.count > 80 { start.removeLast() }
        return "\(start)-berry-restore-\(UUID().uuidString.prefix(8).lowercased())"
    }

    /// Fills a new collection and then puts it in the place of the old one,
    /// which stays when anything of that fails.
    private static func swap(_ entry: Entry, from file: URL, in target: Target, _ result: inout RestoreResult) async throws {
        let definition = try entry.definition.map(ExtendedJSON.parse)
        let scratch = scratchName(for: entry.name)
        let documents = result.documents, failed = result.failed
        var isMade = false
        do {
            var refused = try await target.change { try await create(entry, as: scratch, from: definition, kind: .document, on: $0) }
            isMade = true
            try await fill(scratch, for: entry, from: file, in: target, &result)
            if let definition { refused += try await target.change { try await $0.complete(scratch, from: definition) } }
            if result.failed == failed {
                do {
                    try await DataSourceWriteGate.replaceForBundle(
                        entry.name, with: scratch, on: target.session, authorization: target.authorization
                    )
                } catch {
                    // The answer can be lost after the server did it, or
                    // before.
                    guard let isStillApart = await target.has(scratch), !(isStillApart && leavesDoubt(error)) else {
                        throw FateUnknown(collection: entry.name, reason: error.localizedDescription)
                    }
                    if isStillApart { throw error }
                }
                result.record(refused, of: entry.name)
                result.collections += 1
                return
            }
            result.recordFailure(collection: entry.name, reason: kept(L("Not every document of the backup was accepted.")))
        } catch {
            result.documents = documents
            await target.removeScratch(scratch, &result)
            if error is FateUnknown { throw error }
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            try await target.goOn(after: error, hadRights: isMade)
            return result.recordFailure(collection: entry.name, reason: kept(error.localizedDescription))
        }
        result.documents = documents
        await target.removeScratch(scratch, &result)
    }

    /// Drops a collection and makes it again, once an empty one with the same
    /// settings has shown that the server makes it.
    private static func replace(_ entry: Entry, from file: URL, in target: Target, _ result: inout RestoreResult) async throws {
        // Aliases can be with one collection only, which is still the old one.
        func isAlias(_ field: (String, BerryDocument)) -> Bool { field.0 == "aliases" }
        let fields = try entry.definition.map(ExtendedJSON.parse)?.fields ?? []
        let definition = entry.definition == nil ? nil : BerryDocument.object(fields.filter { !isAlias($0) })
        let scratch = scratchName(for: entry.name)
        do {
            _ = try await target.change { try await create(entry, as: scratch, from: definition, kind: target.session.kind, on: $0) }
        } catch {
            await target.removeScratch(scratch, &result)
            try Task.checkCancellation()
            try await target.goOn(after: error, hadRights: false)
            return result.recordFailure(collection: entry.name, reason: kept(error.localizedDescription))
        }
        let trial = await target.definition(of: scratch).map { found in
            BerryDocument.object(found.fields.filter { !isAlias($0) } + fields.filter(isAlias))
        }
        await target.removeScratch(scratch, &result)
        // A restore stopped by now has changed nothing of this collection.
        try Task.checkCancellation()
        do {
            try await target.drop(entry.name, isReplaced: true)
        } catch {
            // The answer can be lost after the server did it, or before.
            switch await target.has(entry.name) {
            case false?: break
            case true? where !leavesDoubt(error):
                try await target.goOn(after: error, hadRights: false)
                return result.recordFailure(collection: entry.name, reason: kept(error.localizedDescription))
            default: throw FateUnknown(collection: entry.name, reason: error.localizedDescription)
            }
        }
        let failed = result.failed
        result.lost.append(entry.name)
        try await make(entry, from: file, in: target, like: trial, &result)
        if result.failed == failed { result.lost.removeLast() }
    }

    /// What `found` lacks of `trial`, nil when it is another collection. A
    /// server that has answered nothing can have made it all the same, and a
    /// program that goes on writing makes Elasticsearch create an index of its
    /// own under the name that was just dropped.
    private static func lacking(_ found: BerryDocument, of trial: BerryDocument) -> [String]? {
        // Plain JSON keeps no order of the fields.
        func value(_ definition: BerryDocument, _ name: String) -> NSObject? { (definition[name] ?? .null).jsonObject as? NSObject }
        let names = Set((found.fields + trial.fields).map { $0.0 })
        let other = names.filter { value(found, $0) != value(trial, $0) }
        // Qdrant sets these once the collection is there.
        return other.isSubset(of: ["payload_schema", "aliases"]) ? other.sorted() : nil
    }

    /// `trial` is how the server describes a collection made from the same
    /// definition.
    private static func make(
        _ entry: Entry, from file: URL, in target: Target, like trial: BerryDocument? = nil, _ result: inout RestoreResult
    ) async throws {
        let definition = try entry.definition.map(ExtendedJSON.parse)
        do {
            let refused = try await target.change {
                try await create(entry, as: entry.name, from: definition, kind: target.session.kind, on: $0)
            }
            result.record(refused, of: entry.name)
        } catch {
            guard let trial, let found = await target.definition(of: entry.name), let missing = lacking(found, of: trial) else {
                // The next collection would be dropped and lost like this one.
                try await target.goOn(after: error, hadRights: result.lost.last == entry.name)
                return result.recordFailure(collection: entry.name, reason: error.localizedDescription)
            }
            result.record(missing.map { RefusedSetting(name: $0, reason: error.localizedDescription) }, of: entry.name)
        }
        result.collections += 1
        try await fill(entry.name, for: entry, from: file, in: target, &result)
        guard let definition else { return }
        do {
            result.record(try await target.change { try await $0.complete(entry.name, from: definition) }, of: entry.name)
        } catch {
            try await target.goOn(after: error, hadRights: false)
            result.recordFailure(collection: entry.name, reason: error.localizedDescription)
        }
    }

    /// Adds the documents to a collection that is there.
    private static func add(_ entry: Entry, from file: URL, in target: Target, _ result: inout RestoreResult) async throws {
        let before = result
        result.collections += 1
        do {
            try await fill(entry.name, for: entry, from: file, in: target, &result)
        } catch DataSourceError.notAllowed(let reason) {
            guard result.documents == before.documents else { throw DataSourceError.notAllowed(reason) }
            result.collections = before.collections
            result.recordFailure(collection: entry.name, reason: reason)
        }
    }

    /// Inserts the documents of `file`, one line at a time, so that a large
    /// collection is never in memory.
    private static func fill(
        _ collection: String, for entry: Entry, from file: URL, in target: Target, _ result: inout RestoreResult
    ) async throws {
        var lineNumber = 0
        let file = try ScriptFile(file)
        while let data = try file.nextLine() {
            lineNumber += 1
            try Task.checkCancellation()
            let line = String(decoding: data, as: UTF8.self)
            if line.allSatisfy(\.isWhitespace) { continue }
            do {
                let document = try Self.document(line, isExtendedJSON: target.isExtendedJSON)
                if hasNoFields(document, kind: target.session.kind) { throw NoFields() }
                try await DataSourceWriteGate.insertBundleDocument(
                    document, into: collection, on: target.session, authorization: target.authorization
                )
                result.documents += 1
            } catch {
                try await target.goOn(after: error)
                result.recordFailure(collection: entry.name, line: lineNumber, reason: error.localizedDescription)
            }
        }
    }

    private static func create(
        _ entry: Entry, as name: String, from definition: BerryDocument?, kind: DataSourceKind,
        on connection: any DataSourceConnection
    ) async throws -> [RefusedSetting] {
        if let definition { return try await connection.create(name, from: definition) }
        var options = BerryDocument.object([])
        if kind == .vector {
            guard let size = entry.vectorSize else { throw BundleError.noVectorSize }
            options = .object([("vectorSize", .int(Int64(size))), ("distance", .string(entry.distance ?? "Cosine"))])
        }
        try await connection.createCollection(CollectionRef(name: name), options: options)
        return []
    }

    /// What a restore did, in one line, and a line each for how much was not
    /// restored, not accepted or skipped.
    static func headline(of result: RestoreResult) -> String {
        let restored = String(
            localized: "Restored \(result.documents) document(s) across \(result.collections) collection(s).",
            bundle: berryModuleBundle
        )
        var lines = [restored]
        if result.failed > 0 {
            lines.append(String(localized: "\(result.failed) document(s) could not be restored.", bundle: berryModuleBundle))
        }
        if result.refusedCount > 0 {
            lines.append(L("The server did not accept \(result.refusedCount) setting(s) or index(es)."))
        }
        if !result.lost.isEmpty {
            lines.append(L("Dropped, and not or only in part there again: \(result.lost.joined(separator: ", "))"))
        }
        if let reason = result.stopped { lines.append(L("The restore ended early. \(reason)")) }
        if result.skipped > 0 { lines.append(L("Skipped \(result.skipped) collection(s) that were already there.")) }
        return lines.joined(separator: "\n")
    }

    /// The headline followed by the failures the result kept, one a line.
    static func summary(of result: RestoreResult) -> String {
        ([headline(of: result)] + result.failures + result.refused).joined(separator: "\n")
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
            for try await event in session.query(
                .mongoFind(collection: collection, filter: .object([]), projection: nil, limit: nil)
            ) {
                if case .items(let docs) = event { for doc in docs { try body(doc) } }
            }
        case .vector, .search:
            var token: String?
            repeat {
                let page: DataSourceQuery = session.kind == .vector
                    ? .qdrantScroll(collection: collection, filter: nil, pageToken: token)
                    : .esScroll(index: collection, query: .null, pageToken: token, withVectors: true)
                token = nil
                for try await event in session.query(page) {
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

    private struct NoFields: LocalizedError {
        var errorDescription: String? { L("The index does not keep the fields of its documents (_source is off).") }
    }

    private static func hasNoFields(_ doc: BerryDocument, kind: DataSourceKind) -> Bool {
        kind == .search && doc.fields.allSatisfy { ["_id", "_index", "_routing", "_score"].contains($0.0) }
    }

    /// Such as from `-1e999` in an answer, which `JSONSerialization` reads as
    /// minus infinity (observed on macOS 27.3).
    private static func holdsInfinity(_ doc: BerryDocument) -> Bool {
        switch doc {
        case .double(let number): number.isInfinite
        case .vector(let numbers): numbers.contains(where: \.isInfinite)
        case .array(let items): items.contains(where: holdsInfinity)
        case .object(let fields): fields.contains { holdsInfinity($0.1) }
        default: false
        }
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
        try await session.live.sending(isWrite: false) { connection in
            try await connection.introspector.inferredSchema(of: ref, sampleSize: 1)["_vector.distance"]
        }
    }

    private static func vectorLength(_ doc: BerryDocument) -> Int? {
        switch doc["vector"] {
        case .vector(let floats): return floats.count
        case .array(let items): return items.count
        default: return nil
        }
    }
}
