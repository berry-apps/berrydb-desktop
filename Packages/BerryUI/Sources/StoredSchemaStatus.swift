import BerryGraph
import SwiftUI

/// How current the stored schema of the open connection is and, where there
/// is none, why. Graph Explorer, Schema History and Insights all read that
/// copy, so they say this in the same words.
public struct StoredSchemaStatus: Equatable, Sendable {
    /// What decides whether the schema of a connection is read at all.
    enum Connection: Equatable, Sendable {
        /// `hasSchemas` tells whether there are schemas to choose from.
        case saved(hasSchemas: Bool)
        case production, unsaved
        /// The window shows another database than the connection's own.
        case otherDatabase
        /// The app reads no schema of this kind of database.
        case notCovered
        case notOpen
    }

    /// What the copy is good for, or why there is none.
    public enum Situation: Equatable, Sendable {
        case neverRead, reading, current
        /// The last read did not complete; nil when the cause is not known.
        case stopped(HarvestErrorCode?)
        case tooManyTables, production, unsaved, otherDatabase, notCovered, notConnected
    }

    /// What a person can do about it. Never one that cannot succeed.
    enum Action: Hashable, Sendable {
        case read, chooseSchemas, deleteCopy
    }

    public let situation: Situation
    /// The last time a whole read confirmed the copy.
    let checkedAt: Date?
    /// Tables and views in the copy, also from a read that stopped half way.
    let objectCount: Int
    /// Moves with every change of the copy, so a view knows when to load it
    /// again.
    public let revision: Int?
    /// When constraints, key rules and view queries were read for the first
    /// time.
    let rulesFrom: Date?
    /// Since when changes of functions, procedures and triggers are known.
    let routinesFrom: Date?

    init(connection: Connection, state: GraphReader.State?, isReading: Bool = false) {
        checkedAt = state?.checkedAt
        objectCount = state?.objectCount ?? 0
        revision = state?.revision
        rulesFrom = state?.rulesFrom
        routinesFrom = state?.routinesFrom
        situation = switch connection {
        case .notOpen: .notConnected
        case .notCovered: .notCovered
        case .unsaved: .unsaved
        case .otherDatabase: .otherDatabase
        case .production: .production
        case .saved where isReading: .reading
        case .saved(let hasSchemas): Self.situation(of: state, hasSchemas: hasSchemas)
        }
    }

    private static func situation(of state: GraphReader.State?, hasSchemas: Bool) -> Situation {
        guard let state else { return .neverRead }
        if let code = state.lastErrorCode { return .stopped(HarvestErrorCode(rawValue: code)) }
        guard state.checkedAt != nil else { return .neverRead }
        return state.hint == "selectSchemas" && hasSchemas ? .tooManyTables : .current
    }

    var hasCopy: Bool { checkedAt != nil || objectCount > 0 }

    var actions: [Action] {
        switch situation {
        case .neverRead, .stopped: [.read]
        case .tooManyTables: [.chooseSchemas]
        case .production: hasCopy ? [.deleteCopy] : []
        case .reading, .current, .unsaved, .otherDatabase, .notCovered, .notConnected: []
        }
    }

    // MARK: - Words

    /// One line above what a screen shows from the copy.
    public var line: String {
        let age = checkedAt.map { L("Last read on \($0.formatted(date: .abbreviated, time: .shortened)).") }
        let said: String = switch situation {
        case .current: checkedAt.map { L("Last checked on \($0.formatted(date: .abbreviated, time: .shortened))") } ?? ""
        case .reading: L("Reading the schema…")
        case .stopped(let code) where checkedAt != nil: L("The last attempt failed: \(SchemaCheckNote.reason(.failed(code))).")
        case .stopped(let code) where objectCount > 0:
            L("The schema was read only in part: \(SchemaCheckNote.reason(.failed(code))).")
        case .neverRead, .stopped, .tooManyTables, .production, .unsaved, .otherDatabase, .notCovered, .notConnected: explanation
        }
        guard situation != .current, let age else { return said }
        return situation == .reading ? said + " " + age : age + " " + said
    }

    /// The heading of a screen that has nothing to show.
    public var title: String {
        switch situation {
        case .neverRead: L("The schema has not been read yet")
        case .reading: L("Reading the schema…")
        case .current: L("No tables")
        case .stopped: L("The schema could not be read")
        case .tooManyTables: L("Too many tables")
        case .production: L("Production connection")
        case .unsaved: L("This connection is not saved")
        case .otherDatabase: L("Only for the connection's own database")
        case .notCovered: L("Not available for this database")
        case .notConnected: L("No connection")
        }
    }

    /// What the title leaves open: the cause, or what a person can do.
    public var explanation: String {
        switch situation {
        case .neverRead: L("This screen works from a copy of the schema that BerryDB keeps on this Mac.")
        case .reading: L("A large database can take a while.")
        case .current: L("The last check found no table or view that this account can see.")
        case .stopped(let code): L("The reason: \(SchemaCheckNote.reason(.failed(code))).")
        case .tooManyTables: L("This database has more than 20,000 tables and views. Choose which schemas to read.")
        case .production: L("BerryDB does not read or update the stored schema of a production connection.")
        case .unsaved: L("Save the connection to use this screen.")
        case .otherDatabase:
            L("BerryDB keeps a copy of the schema only for the database that is saved in the connection. To use this screen here, save a connection to this database.")
        case .notCovered: L("This screen does not support this kind of database.")
        case .notConnected: L("Open a connection to use this screen.")
        }
    }

    /// The explanation with the age of the copy, if there was a whole read.
    var detail: String { checkedAt == nil || situation == .current || situation == .reading ? explanation : line }

    /// The name of the system image beside the title or the line.
    public var symbol: String {
        switch situation {
        // Nothing to look at is no success.
        case .current: objectCount == 0 ? "tablecells" : "checkmark.circle"
        case .reading: "arrow.clockwise"
        case .neverRead: "tray"
        case .stopped, .tooManyTables: "exclamationmark.triangle"
        case .production: "lock"
        case .unsaved, .otherDatabase, .notCovered: "info.circle"
        case .notConnected: "bolt.slash"
        }
    }
}

/// The state of the stored schema with what a screen can do about it
/// (`WorkspaceViewModel.schemaPanel`).
public struct StoredSchemaPanel {
    var status: StoredSchemaStatus
    var perform: (StoredSchemaStatus.Action) -> Void = { _ in }
}

/// The frame of a screen that works from the stored schema: the state in a
/// line above `content`, or the explanation in its place when it is empty.
public struct StoredSchemaFrame<Content: View>: View {
    let panel: StoredSchemaPanel
    let isEmpty: Bool
    let content: Content

    private var status: StoredSchemaStatus { panel.status }

    /// - Parameter isEmpty: Whether the screen has loaded and has nothing to
    ///   show.
    public init(panel: StoredSchemaPanel, isEmpty: Bool, @ViewBuilder content: () -> Content) {
        self.panel = panel
        self.isEmpty = isEmpty
        self.content = content()
    }

    public var body: some View {
        Group {
            // With tables in the copy, only the screen itself can say why it
            // has nothing to show.
            if isEmpty, status.objectCount == 0 {
                explanation
            } else {
                VStack(spacing: 0) {
                    line
                    Divider()
                    content
                }
            }
        }
    }

    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.md) {
            Label(status.line, systemImage: status.symbol)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            buttons.controlSize(.small)
        }
        .font(.caption)
        .padding(.horizontal)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    private var explanation: some View {
        ContentUnavailableView {
            if status.situation == .reading {
                ProgressView().controlSize(.small)
                Text(status.title)
            } else {
                Label(status.title, systemImage: status.symbol)
            }
        } description: {
            Text(status.detail)
        } actions: {
            buttons
        }
        .scrollsWhereLow()
    }

    private var buttons: some View {
        ForEach(status.actions, id: \.self) { action in
            switch action {
            case .read: Button(status.situation == .neverRead ? L("Read the Schema") : L("Try Again")) { panel.perform(action) }
            case .chooseSchemas: Button(L("Schemas to Index…")) { panel.perform(action) }
            case .deleteCopy: DeleteCopyButton(panel: panel)
            }
        }
    }
}

/// Deletes the stored schema after a question that says what goes with it.
struct DeleteCopyButton: View {
    let panel: StoredSchemaPanel
    @State private var isAsking = false

    var body: some View {
        Button(L("Delete the Copy…")) { isAsking = true }
            .alert(L("Delete the stored schema of this connection?"), isPresented: $isAsking) {
                Button(L("Delete"), role: .destructive) { panel.perform(.deleteCopy) }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("The recorded schema changes are deleted with it. A pinned schema baseline stays, with the definitions of the differences accepted in it, until it is removed in its own tab. Named points stay too. Nothing changes in the database."))
            }
    }
}
