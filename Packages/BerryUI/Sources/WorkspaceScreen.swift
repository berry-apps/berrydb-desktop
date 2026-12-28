import BerryLicense
import SwiftUI

/// A screen that opens as a tab of a workspace, from the menu bar and the
/// Command Palette. A workspace has at most one tab of it.
public struct WorkspaceScreen: Identifiable {
    /// The menu that lists the screen.
    public enum Menu: Sendable { case database, intelligence }

    /// ASCII letters, digits, "-", "_" and "." only: it is part of the
    /// action the assistant is given in JSON.
    public let id: String
    public let title: String
    public let systemImage: String
    public let menu: Menu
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

    /// Names it in the menu and the Command Palette.
    private(set) var menuTitle: String
    /// Beside that in the Command Palette.
    private(set) var subtitle: String
    /// Names it for the assistant, apart from the actions of the app.
    private(set) var action: String
    /// Whether it has to stay in the main window, as the tools do.
    private(set) var staysInMainWindow = false

    public init(
        id: String, title: String, systemImage: String, menu: Menu,
        isEnabled: @escaping @MainActor (WorkspaceViewModel) -> Bool,
        onOpen: @escaping @MainActor (WorkspaceViewModel) -> Void,
        facts: @escaping @MainActor (WorkspaceViewModel) -> [String],
        content: @escaping @MainActor (WorkspaceViewModel, LicenseManager, _ close: @escaping () -> Void) -> AnyView
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.menu = menu
        self.isEnabled = isEnabled
        self.onOpen = onOpen
        self.facts = facts
        self.content = content
        menuTitle = title
        subtitle = switch menu {
        case .database: L("Database")
        case .intelligence: L("Intelligence")
        }
        action = "screen_\(id)"
    }
}

/// The screens every workspace offers.
@MainActor
public enum WorkspaceScreens {
    public static private(set) var all: [WorkspaceScreen] = [.schemaBaseline]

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
            id: schemaBaselineID, title: L("Schema Baseline"), systemImage: "pin", menu: .database,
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
}
