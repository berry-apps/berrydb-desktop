import BerryGraph
import BerryLicense
import SwiftUI

/// A screen that opens as a tab of a workspace, from the menu bar and the
/// Command Palette. A workspace has at most one tab of it.
public struct WorkspaceScreen: Identifiable {
    /// The menu that lists the screen.
    public enum Menu: Sendable { case database, intelligence }

    /// What was typed on the screen and is not saved.
    public struct UnsavedText: Sendable {
        /// What the question before the tab closes lists, one line each. An
        /// empty list says that nothing is unsaved.
        public let labels: [String]
        /// Saves all of it, and returns when that has ended. False when
        /// something could not be saved, which the screen has to say itself:
        /// then nothing closes.
        public let save: @MainActor () async -> Bool
        /// Forgets all of it, before the step that was asked about. Nothing of
        /// it may be saved after that, also not by a view that saves when it
        /// goes away or by a save that has begun.
        public let discard: @MainActor () -> Void

        public init(labels: [String], save: @escaping @MainActor () async -> Bool, discard: @escaping @MainActor () -> Void) {
            self.labels = labels
            self.save = save
            self.discard = discard
        }
    }

    /// ASCII letters, digits, "-", "_" and "." only: it is part of the
    /// action the assistant is given in JSON.
    public let id: String
    public let title: String
    public let systemImage: String
    public let menu: Menu
    /// The part of the Database menu that lists it. Without one it stands by
    /// itself below them.
    public let group: WorkspaceToolGroup?
    /// Whether the menu and the palette offer it now, in the Intelligence menu
    /// only while that feature is unlocked as well. Asked on every change of
    /// the window, so it has to be cheap.
    public let isEnabled: @MainActor (WorkspaceViewModel) -> Bool
    /// Runs before a new tab is shown, not when an open one comes to the front.
    public let onOpen: @MainActor (WorkspaceViewModel) -> Void
    /// What the assistant may be told about the tab. It is given as it is,
    /// without a check for values of rows or secrets.
    public let facts: @MainActor (WorkspaceViewModel) -> [String]
    public let content: @MainActor (WorkspaceViewModel, LicenseManager, _ close: @escaping () -> Void) -> AnyView
    /// Asked before its tab closes, also with the window, the connection or
    /// the app. A text that is still being saved is one of them. Nil for none.
    public let unsaved: @MainActor (WorkspaceViewModel) -> UnsavedText?

    /// Names it in the menu and the Command Palette.
    private(set) var menuTitle: String
    /// Beside that in the Command Palette.
    private(set) var subtitle: String
    /// Names it for the assistant, apart from the actions of the app.
    private(set) var action: String
    /// Whether it has to stay in the main window, as the tools do.
    private(set) var staysInMainWindow = false

    public init(
        id: String, title: String, systemImage: String, menu: Menu, group: WorkspaceToolGroup? = nil,
        isEnabled: @escaping @MainActor (WorkspaceViewModel) -> Bool,
        onOpen: @escaping @MainActor (WorkspaceViewModel) -> Void,
        facts: @escaping @MainActor (WorkspaceViewModel) -> [String],
        content: @escaping @MainActor (WorkspaceViewModel, LicenseManager, _ close: @escaping () -> Void) -> AnyView,
        unsaved: @escaping @MainActor (WorkspaceViewModel) -> UnsavedText? = { _ in nil }
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.menu = menu
        self.group = group
        self.isEnabled = isEnabled
        self.onOpen = onOpen
        self.facts = facts
        self.content = content
        self.unsaved = unsaved
        menuTitle = title
        subtitle = switch menu {
        case .database: L("Database")
        case .intelligence: L("Intelligence")
        }
        action = "screen_\(id)"
    }

    /// What its tab shows. A Close of its own asks about `unsaved` as well.
    ///
    /// - Parameter groupID: the pane, nil in a window of its own.
    @MainActor
    func view(in workspace: WorkspaceViewModel, _ license: LicenseManager, group groupID: String? = nil) -> AnyView {
        content(workspace, license) { [id] in workspace.confirmingClose(of: [.screen(id)], inGroup: groupID) }
    }
}

/// The screens every workspace offers.
@MainActor
public enum WorkspaceScreens {
    public static private(set) var all: [WorkspaceScreen] = [.schemaBaseline, .routines, .accessCompare]

    /// Which names, descriptions and other entries of a database the added
    /// screens show, beside those that the workspace shows itself. An export
    /// asks before it writes one that has no screen. A window reads this when
    /// it opens, so it is set before the first one does.
    public static var annotations = SchemaAnnotation.Screens()

    /// Adds a screen. The menus do not watch the list, so this is called
    /// before the first window opens.
    ///
    /// - Returns: False when a screen or a tool has that id, or when it has
    ///   other characters than an id may have. Nothing is added then.
    @discardableResult
    public static func register(_ screen: WorkspaceScreen) -> Bool {
        let isValid = !screen.id.isEmpty && screen.id.allSatisfy {
            ($0.isASCII && ($0.isLetter || $0.isNumber)) || "-_.".contains($0)
        }
        // Their tabs share the ids that begin with "tool:".
        guard isValid, WorkspaceToolKind(rawValue: screen.id) == nil, self.screen(screen.id) == nil else { return false }
        all.append(screen)
        return true
    }

    static func screen(_ id: String) -> WorkspaceScreen? { all.first { $0.id == id } }

    static func listed(in menu: WorkspaceScreen.Menu) -> [WorkspaceScreen] { all.filter { $0.menu == menu } }
}

extension WorkspaceScreen {
    static let schemaBaselineID = "schemaBaseline"

    /// The schema the open connection should have, and what differs from it.
    @MainActor static var schemaBaseline: WorkspaceScreen {
        var screen = WorkspaceScreen(
            id: schemaBaselineID, title: L("Schema Baseline"), systemImage: "pin", menu: .database, group: .compare,
            isEnabled: { $0.session != nil },
            onOpen: { $0.openSchemaBaseline() },
            // The baseline can be the schema of a connection the assistant is
            // off for.
            facts: { _ in ["The baseline of the schema of this connection.", "Neither it nor what differs from it is given here."] },
            content: { viewModel, _, close in
                AnyView(Group {
                    if let model = viewModel.schemaBaselineScreen { SchemaBaselineView(model: model, onClose: close) }
                })
            }
        )
        screen.menuTitle = L("Schema Baseline…")
        screen.subtitle = L("What changed since the schema was pinned")
        screen.action = "schema_baseline"
        screen.staysInMainWindow = true
        return screen
    }
    /// The functions, procedures and triggers of the open connection.
    @MainActor static var routines: WorkspaceScreen {
        var screen = WorkspaceScreen(
            id: routinesID, title: L("Routines"), systemImage: "function", menu: .database, group: .search,
            isEnabled: { $0.session != nil && $0.intelligenceEntitled },
            onOpen: { _ in },
            facts: { $0.routinesModel.facts },
            content: { viewModel, _, close in AnyView(RoutinesScreen(workspace: viewModel, onClose: close)) }
        )
        screen.menuTitle = L("Routines…")
        screen.subtitle = L("Functions, procedures and triggers, and the tables they use")
        screen.action = "routines"
        screen.staysInMainWindow = true
        return screen
    }

    /// The accounts of two saved connections, none of which has to be open.
    @MainActor static var accessCompare: WorkspaceScreen {
        var screen = WorkspaceScreen(
            id: accessCompareID, title: L("Compare Users and Privileges"), systemImage: "person.line.dotted.person",
            menu: .database, group: .compare,
            isEnabled: { _ in true },
            onOpen: { $0.openAccessCompare() },
            // The assistant can be off for the connection on either side, and
            // it is given no name of an account.
            facts: { _ in
                ["The comparison of the users and privileges of two connections.", "Neither they nor what differs is given here."]
            },
            content: { viewModel, _, close in
                AnyView(Group {
                    if let model = viewModel.accessCompare { AccessCompareView(model: model, onClose: close) }
                })
            }
        )
        screen.menuTitle = L("Compare Users and Privileges…")
        screen.subtitle = L("What the accounts of two servers may do")
        screen.action = "compare_users"
        screen.staysInMainWindow = true
        return screen
    }
}
