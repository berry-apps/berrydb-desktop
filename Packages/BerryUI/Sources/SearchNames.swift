import BerryDataSourceKit
import Foundation

/// The names of one search connection, kept for the completion of its
/// editors. An index can have several thousand fields, so each list is read
/// once and again only after `lifetime`.
@MainActor
final class SearchNames {
    private static let lifetime = Duration.seconds(300)

    private(set) var indexes: [SearchName] = []
    private var fieldsByIndex: [String: [SearchField]] = [:]
    /// By the name of the index, and "" for the list of indexes.
    private var readAt: [String: ContinuousClock.Instant] = [:]
    private var reads: [String: Task<Void, Never>] = [:]

    nonisolated init() {}

    /// The fields of all of `names` that were read, each name once.
    func fields(of names: [String]) -> [SearchField] {
        guard names.count > 1 else { return names.first.flatMap { fieldsByIndex[$0] } ?? [] }
        var seen: Set<String> = []
        return names.flatMap { fieldsByIndex[$0] ?? [] }.filter { seen.insert($0.name).inserted }
    }

    /// Reads what is missing. A name the server does not have is one the user
    /// has not finished typing, so only patterns are asked about unseen.
    func read(_ names: [String], on connection: any SearchNaming) async {
        await once("") { [weak self] in
            guard let found = try? await connection.searchNames() else { return }
            self?.indexes = found
        }
        let known = Set(indexes.map(\.name))
        for name in names where known.contains(name) || (name.contains("*") && !name.contains("/")) {
            await once(name) { [weak self] in
                guard let found = try? await connection.fields(of: name) else { return }
                self?.fieldsByIndex[name] = found
            }
        }
    }

    /// One read at a time for each key, which goes on when the caller is
    /// cancelled by the next character. A read that failed waits as long as
    /// one that did not, so that a user without the privilege for it does not
    /// send one after the other.
    private func once(_ key: String, _ body: @escaping @MainActor () async -> Void) async {
        if let running = reads[key] { return await running.value }
        if let last = readAt[key], last.duration(to: .now) < Self.lifetime { return }
        let read = Task { await body() }
        reads[key] = read
        await read.value
        reads[key] = nil
        readAt[key] = .now
    }
}
