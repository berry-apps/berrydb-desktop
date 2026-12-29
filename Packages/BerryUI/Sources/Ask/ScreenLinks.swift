import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Something on a screen that an answer can name.
enum ScreenItem: Hashable, Sendable {
    case finding(Finding.ID)
    /// What the plan of a recent query shows, by the `place` of the insight.
    case query(String)
    case table(SchemaObjectKey)
    /// What a recorded change did to a table or view.
    case change(Int64, SchemaObjectKey)
    /// By its place in the plan.
    case step(plan: UUID, Int)
    case session(ServerSessionKey)
}

/// Turns the names in an answer into links to the screen the question came
/// from. They are made here of what was sent, never by the assistant, and a
/// click only selects something.
@MainActor
final class ScreenLinks {
    /// The connection the screen belonged to.
    struct Origin: Equatable, Sendable {
        /// Nil for a connection that is not saved.
        let profileID: UUID?
        /// Another one after each reconnect.
        let sessionID: UUID?
        let name: String

        func isSame(as other: Origin) -> Bool {
            profileID == nil ? sessionID == other.sessionID : profileID == other.profileID
        }
    }

    struct Name {
        /// The schema, by which two tables of one name are told apart.
        var schema: String?
        let name: String
        let item: ScreenItem
        /// Two words such as “step 3”, in upper or lower case.
        var isPhrase = false
    }

    struct Link: Equatable {
        /// As it is named to the user.
        let name: String
        let item: ScreenItem
    }

    let origin: Origin
    private let links: [Link]
    /// Each way to write a name that stands for one item only.
    private let places: [String: Int]
    private let expression: NSRegularExpression?

    /// Of several items with one full name, such as two findings about one
    /// table, the first is the one a link goes to.
    init(_ names: [Name], origin: Origin) {
        self.origin = origin
        var links: [Link] = [], places: [String: Int] = [:]
        // The full name behind each way to write one.
        var owners: [String: String] = [:], ambiguous: Set<String> = [], phrases: Set<String> = []
        for name in names {
            let whole = name.isPhrase ? name.name.lowercased() : TabFacts.name(name.schema, name.name)
            guard owners[whole] != whole else { continue }
            var ways: Set<String> = [whole]
            if name.isPhrase {
                phrases.insert(whole)
            } else {
                ways.formUnion([name.name, TabFacts.name(name.name)])
                if let schema = name.schema, !schema.isEmpty { ways.insert("\(schema).\(name.name)") }
            }
            for way in ways {
                if let owner = owners[way], owner != whole { ambiguous.insert(way) } else {
                    owners[way] = whole
                    places[way] = links.count
                }
            }
            links.append(Link(name: name.isPhrase ? name.name : whole, item: name.item))
        }
        for way in ambiguous { places[way] = nil }
        self.links = links
        self.places = places

        // The longest first, so that `app.orders` is not taken for `orders`.
        let written = places.keys.filter { !phrases.contains($0) }.sorted { ($1.count, $1) < ($0.count, $0) }
        var patterns = written.map { NSRegularExpression.escapedPattern(for: $0) }
        if !phrases.isEmpty { patterns.insert("(?i:step|session|operation) [\\w:.-]*\\w", at: 0) }
        // Not inside a longer name, nor behind or before another part of one.
        let pattern = "(?<![\\w$.])(?:\(patterns.joined(separator: "|")))(?![\\w$]|\\.\\w)"
        if patterns.isEmpty { expression = nil } else { expression = try? NSRegularExpression(pattern: pattern) }
    }

    /// Nil when nothing in it can be named.
    var isEmpty: Bool { expression == nil }

    // MARK: In an answer

    nonisolated static let scheme = "berrydb-screen"

    private func url(of place: Int) -> URL? { URL(string: "\(Self.scheme)://item/\(place)") }

    func link(for url: URL) -> Link? {
        guard url.scheme == Self.scheme, let place = Int(url.lastPathComponent), links.indices.contains(place) else { return nil }
        return links[place]
    }

    /// `text` with a link on each name. A name that can also be an ordinary
    /// word, such as `orders`, needs to be written as code.
    func linked(_ text: AttributedString) -> AttributedString {
        guard let expression else { return text }
        let plain = String(text.characters)
        var linked = text
        for match in expression.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let words = Range(match.range, in: plain), let range = Range(match.range, in: text) else { continue }
            let name = String(plain[words])
            guard let place = places[name] ?? places[name.lowercased()] else { continue }
            let runs = text[range].runs
            // The assistant can write a link of its own.
            guard !runs.contains(where: { $0.link != nil }) else { continue }
            let isCode = runs.allSatisfy { $0.inlinePresentationIntent?.contains(.code) == true }
            guard isCode || !Self.canBeAWord(name) else { continue }
            linked[range].link = url(of: place)
        }
        return linked
    }

    private static func canBeAWord(_ name: String) -> Bool {
        !name.contains { "._\" ".contains($0) || $0.isNumber }
    }
}

extension RenderedChatBlock {
    /// A code block and a table stay as they are.
    @MainActor
    func linked(by links: ScreenLinks) -> RenderedChatBlock {
        switch self {
        case .heading(let level, let text): .heading(level: level, text: links.linked(text))
        case .paragraph(let text): .paragraph(links.linked(text))
        case .bulletList(let items): .bulletList(items.map { links.linked($0) })
        case .orderedList(let start, let items): .orderedList(startIndex: start, items: items.map { links.linked($0) })
        case .code, .mermaid, .table, .divider: self
        }
    }
}
