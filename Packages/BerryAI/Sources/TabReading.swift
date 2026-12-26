import Foundation

/// Which tab `read_current_tab` is asked for, and which part of it.
public struct TabRequest: Sendable, Equatable {
    /// An id of `get_ui_state` or `get_open_tabs`. Nil for the focused tab.
    public var tabID: String?
    /// The first entry of the part, counted from 1.
    public var from: Int
    /// Only the entries with this text in their name.
    public var find: String?

    public init(tabID: String? = nil, from: Int = 1, find: String? = nil) {
        self.tabID = tabID
        self.from = from
        self.find = find
    }

    init(_ args: [String: String]) {
        func text(_ name: String) -> String? {
            let value = (args[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        self.init(tabID: text("tab_id"), from: text("from").flatMap(Int.init) ?? 1, find: text("find"))
    }
}

/// What the app holds of one open tab, handed from BerryUI like
/// `ActiveTabSnapshot`, and for the same reason declared here.
public struct TabAnswer: Sendable {
    public let tabID: String
    public let kind: String
    public let title: String
    /// The pane number the UI shows, nil for a tab in a window of its own.
    public let pane: Int?
    /// The text of a tab that holds a query.
    public let query: ActiveTabSnapshot?
    /// What the tab shows, in words.
    public let facts: String
    /// Where the next part begins. Nil when nothing is left out after this
    /// one.
    public let next: Int?

    public init(
        tabID: String, kind: String, title: String, pane: Int?, query: ActiveTabSnapshot? = nil, facts: String, next: Int? = nil
    ) {
        self.tabID = tabID
        self.kind = kind
        self.title = title
        self.pane = pane
        self.query = query
        self.facts = facts
        self.next = next
    }
}

/// `read_current_tab`, as the assistant is told of it. The service has the
/// description of its own for a cloud turn, so what a model has to know to go
/// on is in the results as well.
enum TabTool {
    static let description = "Read an open tab: the focused one, or the one with tab_id from get_ui_state or get_open_tabs. "
        + "Returns the text, cursor and selection of a query, and what any tab shows: the columns, filter and staged changes of a table, "
        + "results, errors, a query plan, the tables and relationships of a diagram, a table design, server activity, insights, schema "
        + "history, users, backups, saved queries, history. Call it when the user asks about what is on the screen, such as \"what does "
        + "this diagram show\". It never runs a query. A long tab comes in parts: go on with from, or get one entry by its name with find."

    static let parameters = #"{"type":"object","properties":{"tab_id":{"type":"string","description":"An id from get_ui_state or get_open_tabs. Without it, the focused tab."},"from":{"type":"integer","minimum":1,"description":"The entry to begin at, from next_from of the part before."},"find":{"type":"string","description":"Only entries with this text in their name, for example one table of a large diagram."}}}"#

    /// Tells a service with a description for every kind of tab from the
    /// builds that read query tabs only.
    static let handlerVersion = "1.1.0"

    static let spec = AIToolSpec(
        name: "read_current_tab", description: description, parametersJSON: parameters, handlerVersion: handlerVersion
    )

    /// Beside a list of tabs.
    static let hint = "read_current_tab reads any of these tabs, diagrams and tools included: pass its id as tab_id."

    static func answer(_ tab: TabAnswer) -> [String: Any] {
        var object: [String: Any] = ["tab_id": tab.tabID, "kind": tab.kind, "tab_title": tab.title, "facts": tab.facts]
        if let pane = tab.pane { object["pane"] = pane }
        if let query = tab.query {
            object["text"] = query.text
            object["cursor_location"] = query.cursorLocation
            object["selected_range"] = ["location": query.selectedRange.location, "length": query.selectedRange.length]
        }
        if let next = tab.next {
            object["next_from"] = next
            object["more"] = "This is a part. For the next one call read_current_tab with tab_id \(tab.tabID) and from \(next), "
                + "or with find and a name for one entry."
        }
        return object
    }
}
