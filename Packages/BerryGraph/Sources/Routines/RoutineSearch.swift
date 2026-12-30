import BerryDriverKit
import BerryStore
import Foundation

/// Finds words in the texts of the routines of a connection, those that are
/// stored or those that a reading holds in memory. Both are masked, so a
/// password is not found. A routine whose text is not kept or could not be read
/// is not searched, which `RoutineCatalog` tells.
public struct RoutineSearch: Sendable {
    /// A routine with the words in its text.
    public struct Hit: Sendable, Identifiable {
        public let id: RoutineID
        /// Of the first place, from 1.
        public let line: Int
        /// That line, or the part of it around the words.
        public let excerpt: String
        /// How many places there are.
        public let count: Int

        public init(id: RoutineID, line: Int, excerpt: String, count: Int) {
            self.id = id
            self.line = line
            self.excerpt = excerpt
            self.count = count
        }
    }

    static let longestExcerpt = 160
    private static let textsInPart = 200

    /// In the order of the names, as they are found, without regard to case.
    /// The store is read as far as the caller asks for hits, so a caller that
    /// is cancelled or stops listening ends the search.
    public static func hits(for needle: String, in store: BerryStore, profileID: UUID) -> AsyncThrowingStream<Hit, any Error> {
        hits(for: needle, among: { try store.currentRoutines(profileID: profileID) }) { part in
            let texts = try store.routineTexts(ids: part.compactMap(\.id))
            return part.compactMap { record -> (id: RoutineID, text: String)? in
                guard let row = record.id, let text = texts[row], let id = RoutineStorage.id(record.key) else { return nil }
                return (id, text)
            }
        }
    }

    /// The same among the texts that `catalog` holds. One that was read from a
    /// store has none. Nothing of it is written anywhere.
    public static func hits(for needle: String, in catalog: RoutineCatalog) -> AsyncThrowingStream<Hit, any Error> {
        hits(for: needle, among: {
            catalog.routines.sorted { ($0.id.database ?? "", $0.id.name) < ($1.id.database ?? "", $1.id.name) }
        }) { part in
            part.compactMap { routine -> (id: RoutineID, text: String)? in
                guard let text = routine.text?.text else { return nil }
                return (routine.id, text)
            }
        }
    }

    /// Both closures run off the main actor, once somebody asks for a hit.
    private static func hits<Routine: Sendable>(
        for needle: String, among routines: @escaping @Sendable () throws -> [Routine],
        texts: @escaping @Sendable (ArraySlice<Routine>) throws -> [(id: RoutineID, text: String)]
    ) -> AsyncThrowingStream<Hit, any Error> {
        let cursor = Cursor(needle: needle, routines: routines, texts: texts)
        return AsyncThrowingStream { try await cursor.next() }
    }

    private actor Cursor<Routine: Sendable> {
        let needle: String
        let routines: @Sendable () throws -> [Routine]
        let texts: @Sendable (ArraySlice<Routine>) throws -> [(id: RoutineID, text: String)]
        /// Those that are still to be searched. Nil before the first answer.
        private var waiting: ArraySlice<Routine>?
        private var found: ArraySlice<Hit> = []

        init(
            needle: String, routines: @escaping @Sendable () throws -> [Routine],
            texts: @escaping @Sendable (ArraySlice<Routine>) throws -> [(id: RoutineID, text: String)]
        ) {
            self.needle = needle
            self.routines = routines
            self.texts = texts
        }

        func next() throws -> Hit? {
            guard !needle.isEmpty else { return nil }
            var rest = try waiting ?? routines()[...]
            while found.isEmpty, !rest.isEmpty {
                try Task.checkCancellation()
                let part = rest.prefix(RoutineSearch.textsInPart)
                rest = rest.dropFirst(part.count)
                found = try texts(part).compactMap { RoutineSearch.hit(of: needle, in: $0.text, id: $0.id) }[...]
            }
            waiting = rest
            return found.popFirst()
        }
    }

    static func hit(of needle: String, in text: String, id: RoutineID) -> Hit? {
        guard let first = text.range(of: needle, options: .caseInsensitive) else { return nil }
        var count = 1, end = first.upperBound
        while let next = text.range(of: needle, options: .caseInsensitive, range: end..<text.endIndex) {
            count += 1
            end = next.upperBound
        }
        return Hit(id: id, line: 1 + text[..<first.lowerBound].filter(\.isNewline).count, excerpt: excerpt(around: first, in: text), count: count)
    }

    private static func excerpt(around found: Range<String.Index>, in text: String) -> String {
        let start = text[..<found.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let end = text[found.lowerBound...].firstIndex(where: \.isNewline) ?? text.endIndex
        let line = text[start..<end].trimmingCharacters(in: .whitespaces)
        guard line.count > longestExcerpt else { return line }
        // A third of the room stands before the words.
        let from = text.index(found.lowerBound, offsetBy: -longestExcerpt / 3, limitedBy: start) ?? start
        let isCutBefore = from > start
        let room = longestExcerpt - (isCutBefore ? 2 : 1)
        let to = text.index(from, offsetBy: room, limitedBy: end) ?? end
        return (isCutBefore ? "…" : "") + text[from..<to] + (to < end ? "…" : "")
    }
}
