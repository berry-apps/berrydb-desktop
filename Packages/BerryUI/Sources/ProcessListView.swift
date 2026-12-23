import BerryCore
import BerryDriverKit
import SwiftUI

/// The server's sessions, with an action that ends one. The list and the
/// statement that ends a session run on the session's monitor connection;
/// ending one asks first, and the app's own sessions cannot be ended here.
struct ProcessListView: View {
    @State private var model: ProcessListModel
    @State private var showsHelp = false
    private let onClose: () -> Void

    init(
        load: @escaping ProcessListModel.Load, terminate: @escaping ProcessListModel.Terminate,
        onClose: @escaping () -> Void
    ) {
        _model = State(initialValue: ProcessListModel(load: load, terminate: terminate))
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            if let error = model.terminationError {
                Divider()
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red)
                    .padding(8)
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { model.reload() }
    }

    private var header: some View {
        HStack {
            Image(systemName: "cpu")
            Text(L("Processes")).font(.headline)
            Button {
                showsHelp = true
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.borderless)
            .help(L("About this list"))
            .popover(isPresented: $showsHelp, arrowEdge: .bottom) {
                Text(L("BerryDB's own sessions are marked and cannot be ended here. Behind a connection pooler in transaction mode a session's process ID can change between statements, so one of BerryDB's own sessions may appear unmarked. Ending any session asks for confirmation first."))
                    .font(.callout)
                    .frame(width: 320, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
            }
            Spacer()
            if model.state == .loading {
                ProgressView().controlSize(.small)
            }
            Button {
                model.reloadOnRequest()
            } label: {
                Label(L("Reload"), systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.state == .loading)
        }
        .padding(10)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .failed(let message):
            ContentUnavailableView {
                Label(L("Could not load the server's sessions"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(L("Try Again")) { model.reloadOnRequest() }
            }
            .frame(maxHeight: .infinity)
        case .loading where model.sessions.isEmpty:
            ProgressView(L("Loading…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded where model.sessions.isEmpty:
            ContentUnavailableView(
                L("No other sessions"),
                systemImage: "cpu",
                description: Text(L("Sessions of other connections to this server appear here"))
            )
            .frame(maxHeight: .infinity)
        case .loading, .loaded:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    columnHeader
                    Divider()
                    // Keyed by position: SQL Server lists one row per
                    // request, and a session can run several at once, each
                    // with its own `request_id`
                    // (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-requests-transact-sql),
                    // so a session id can appear on more than one row.
                    ForEach(Array(model.sessions.enumerated()), id: \.offset) { _, session in
                        row(session)
                        Divider()
                    }
                }
                .padding(.horizontal, 10)
            }
        }
    }

    private var columnHeader: some View {
        HStack(spacing: 8) {
            cell(L("PID"), width: 70).fontWeight(.semibold)
            cell(L("User"), width: 90).fontWeight(.semibold)
            cell(L("DB"), width: 90).fontWeight(.semibold)
            cell(L("State"), width: 90).fontWeight(.semibold)
            Text(L("Query")).fontWeight(.semibold).frame(maxWidth: .infinity, alignment: .leading)
            cell(L("Sec"), width: 44).fontWeight(.semibold)
            Text(verbatim: "").frame(width: 52)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 5)
    }

    private func row(_ session: SessionSnapshot) -> some View {
        HStack(spacing: 8) {
            cell(session.id.text, width: 70).font(.system(.caption, design: .monospaced))
            cell(session.user, width: 90)
            cell(session.database, width: 90)
            cell(session.rawState, width: 90)
            VStack(alignment: .leading, spacing: 1) {
                if let role = session.ownRole {
                    Text(ProcessListText.label(for: role))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(ProcessListText.statement(of: session))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(ProcessListText.details(of: session).joined(separator: "\n"))
            cell(session.statementAge.map { String($0.components.seconds) } ?? "", width: 44)
                .font(.system(.caption, design: .monospaced))
            Button(role: .destructive) {
                Task { await model.end(session) }
            } label: {
                if model.terminating == session.id {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(L("Kill"))
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
            .frame(width: 52)
            .disabled(!ProcessListText.canEnd(session) || model.terminating != nil || model.state == .loading)
        }
        .font(.callout)
        .padding(.vertical, 3)
    }

    private func cell(_ text: String, width: CGFloat) -> some View {
        Text(text).lineLimit(1).frame(width: width, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            Text(L("\(model.sessions.count) processes")).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(L("Close")) { onClose() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(10)
    }
}

/// The words the Processes view and the confirmation that ends a session
/// use for one session.
enum ProcessListText {
    /// False for a session a connection of this process holds. A session
    /// known only by its application name can be ended: the name is sent by
    /// the client, and it may belong to a copy of the app on another
    /// machine.
    static func canEnd(_ session: SessionSnapshot) -> Bool {
        session.ownRole?.isHeldByThisProcess != true
    }

    static func label(for role: OwnSessionRole) -> String {
        switch role {
        case .main: L("BerryDB (main connection)")
        case .metadata: L("BerryDB (metadata)")
        case .monitor: L("BerryDB (monitor)")
        case .plan: L("BerryDB (query plans)")
        case .diagram: L("BerryDB (diagram)")
        case .aiReadOnly: L("BerryDB (AI, read-only)")
        case .privilegeCheck: L("BerryDB (privilege check)")
        case .mcpRelay: L("BerryDB (MCP)")
        case .mcpHelper: L("BerryDB MCP helper, by application name")
        }
    }

    /// One line per fact the server reported about `session`: who it is,
    /// where it connects from, and what it runs or ran last.
    static func details(of session: SessionSnapshot) -> [String] {
        var lines = [L("Session \(session.id.text): user “\(session.user)”, database “\(session.database)”")]
        if let role = session.ownRole { lines.append(label(for: role)) }
        if let client = session.clientAddress, !client.isEmpty { lines.append(L("Client: \(client)")) }
        if let application = session.application, !application.isEmpty {
            lines.append(L("Application: \(application)"))
        }
        if let age = session.transactionAge {
            lines.append(L("Transaction open for \(Int(age.components.seconds)) s"))
        }
        let statement = shortened(Self.statement(of: session))
        if session.state == .idle || session.state == .idleInTransaction {
            lines.append(statement.isEmpty ? L("Idle") : L("Idle. Last statement: \(statement)"))
        } else if !statement.isEmpty {
            if let age = session.statementAge {
                lines.append(L("Running for \(Int(age.components.seconds)) s: \(statement)"))
            } else {
                lines.append(L("Statement: \(statement)"))
            }
        }
        return lines
    }

    /// What `session` runs or ran last, as shown: a server lists a statement
    /// that set a password as it was typed.
    static func statement(of session: SessionSnapshot) -> String {
        SQLSecretRedactor.redact(session.query, driver: nil)
    }

    /// One line of at most 200 characters, like the statements of the
    /// confirmation dialog.
    private static func shortened(_ statement: String) -> String {
        let line = statement.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > 200 ? String(line.prefix(200)) + "…" : line
    }
}
