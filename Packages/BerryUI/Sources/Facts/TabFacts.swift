import BerryDiagram
import BerryDriverKit
import Foundation

/// What a tab shows, in words for a reader that cannot see it: the assistant,
/// which reads a tab with a tool or is given it with a question. In English,
/// whatever language the app is in, so that the two are the same.
@MainActor
struct TabFacts {
    /// What entries are called when they are counted.
    struct Kind: Hashable {
        let one: String, many: String

        init(_ one: String, _ many: String? = nil) {
            self.one = one
            self.many = many ?? one + "s"
        }

        func count(_ number: Int) -> String { "\(number) \(number == 1 ? one : many)" }
    }

    /// One table of a diagram, one finding, one session.
    struct Entry {
        let kind: Kind
        /// What it is found by. Nil for one with no name, or with a name that
        /// some readers may not see: it is found by the text they are given,
        /// so that a search tells them nothing else.
        let name: String?
        /// Made only for the entries of the part that is read: a list can
        /// have thousands, and each statement in it is masked.
        let text: @MainActor () -> String

        init(_ kind: Kind, _ name: String?, _ text: @escaping @MainActor () -> String) {
            self.kind = kind
            self.name = name
            self.text = text
        }

        @MainActor func isFound(by wanted: String) -> Bool {
            if let name { return name.localizedCaseInsensitiveContains(wanted) }
            return text().localizedCaseInsensitiveContains(wanted)
        }
    }

    /// About the tab as a whole, at the top of every part.
    var summary: [String]
    /// What is selected comes first, then what is next to it.
    var entries: [Entry] = []
    /// How many of the first entries are what is selected and what belongs to
    /// it. Nil when nothing is selected, or when that is understood only with
    /// all the rest, as the step of a plan is.
    var near: Int?

    init(_ summary: [String], _ entries: [Entry] = []) {
        self.summary = summary
        self.entries = entries
    }

    /// Without what does not belong to the selected item, for a question about
    /// that. The same when nothing is selected.
    func aboutSelected() -> TabFacts {
        guard let near, near < entries.count else { return self }
        let note = "Only the selected one and what belongs to it are given here. \(entries.count - near) other entries of the screen are left out."
        return TabFacts(summary + [note], Array(entries.prefix(near)))
    }

    struct Part: Equatable {
        let text: String
        /// The first entry that is left out after this part.
        let next: Int?
        /// How many entries are listed, of how many.
        let listed: Int, total: Int
    }

    /// About 6,000 tokens, so that a few parts fit into one conversation.
    nonisolated static let limit = 24_000

    /// As much as fits into `limit` characters, and what it leaves out.
    /// - Parameters:
    ///   - first: The entry to begin at, counted from 1.
    ///   - find: Only entries with this in their name.
    func part(from first: Int = 1, find: String? = nil, limit: Int = TabFacts.limit) -> Part {
        let wanted = (find ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let found = wanted.isEmpty ? entries : entries.filter { $0.isFound(by: wanted) }
        let asked = max(first, 1), start = min(asked - 1, found.count)
        var texts: [String] = [], used = 0, end = start
        while end < found.count {
            let text = Self.cut(found[end].text(), to: limit)
            guard texts.isEmpty || used + text.count <= limit else { break }
            texts.append(text)
            used += text.count
            end += 1
        }
        let head = Self.cut(summary.joined(separator: "\n"), to: limit)
        let leftOut = notes(on: found, start..<end, askedFrom: asked, wanted: wanted)
        let next = end < found.count ? end + 1 : nil
        return Part(
            text: ([head] + leftOut + texts).filter { !$0.isEmpty }.joined(separator: "\n\n"), next: next,
            listed: end - start, total: entries.count
        )
    }

    /// "Listed here: 40 of 312 tables." Nothing when it is all.
    private func notes(on found: [Entry], _ range: Range<Int>, askedFrom first: Int, wanted: String) -> [String] {
        var notes: [String] = []
        if !wanted.isEmpty {
            notes.append(found.isEmpty
                ? "Nothing here has “\(wanted)” in its name. Without find: \(Self.counts(of: entries[...]))."
                : "Only what has “\(wanted)” in its name.")
        } else if range.count == found.count {
            return []
        }
        guard !found.isEmpty else { return notes }
        guard !range.isEmpty else { return notes + ["There is no entry \(first): the last one is \(found.count)."] }
        var all: [Kind: Int] = [:], listed: [Kind: Int] = [:], kinds: [Kind] = []
        for entry in found {
            if all[entry.kind] == nil { kinds.append(entry.kind) }
            all[entry.kind, default: 0] += 1
        }
        for entry in found[range] { listed[entry.kind, default: 0] += 1 }
        let parts = kinds.map { kind in "\(listed[kind] ?? 0) of \(kind.count(all[kind] ?? 0))" }
        notes.append("Listed here: \(parts.joined(separator: ", ")).")
        if range.count < found.count { notes.append("Entries \(range.lowerBound + 1) to \(range.upperBound) of \(found.count). The others are left out.") }
        return notes
    }

    private static func counts(of entries: ArraySlice<Entry>) -> String {
        var counts: [Kind: Int] = [:], kinds: [Kind] = []
        for entry in entries {
            if counts[entry.kind] == nil { kinds.append(entry.kind) }
            counts[entry.kind, default: 0] += 1
        }
        let words = kinds.map { $0.count(counts[$0] ?? 0) }
        return words.isEmpty ? "nothing" : words.joined(separator: ", ")
    }

    static func cut(_ text: String, to limit: Int) -> String {
        guard text.utf8.count > limit, text.count > limit else { return text }
        return text.prefix(limit) + "\n(cut after \(limit) of \(text.count) characters)"
    }
}

extension TabFacts {
    /// Names of the database read the same here as in the text of a diagram.
    nonisolated static func name(_ text: String) -> String { PlainTextWriter.name(text) }

    nonisolated static func name(_ schema: String?, _ table: String) -> String {
        PlainTextWriter.name(of: TableRef(database: schema.flatMap { $0.isEmpty ? nil : $0 }, name: table))
    }

    nonisolated static func names(_ names: [String]) -> String { names.map { name($0) }.joined(separator: ", ") }

    nonisolated static func typeName(_ text: String) -> String { PlainTextWriter.type(text) }

    /// In UTC, so that two times can be compared.
    nonisolated static func time(_ date: Date) -> String { date.formatted(.iso8601) }

    nonisolated static func seconds(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let digits = seconds < 10 ? 2 : 0
        return String(format: "%.\(digits)f s", locale: Locale(identifier: "en_US_POSIX"), seconds)
    }
}
